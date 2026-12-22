import AVFoundation
import ReactCore
import ScreenCaptureKit

/// The latest facts about one source, written on its capture queue and read by the interface.
final class Monitor: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSeen = 0.0
    private var level: Float = -120
    private var peak: Float = -120
    private var size: VideoInfo?
    private var stopped = false

    func sawPicture(_ info: VideoInfo) { lock.withLock { lastSeen = CACurrentMediaTime(); size = info; stopped = false } }

    func heard(_ samples: [[Float]]) {
        var sum: Float = 0, top: Float = 0, count = 0
        for channel in samples {
            for value in channel { sum += value * value; top = max(top, abs(value)) }
            count += channel.count
        }
        let rms = count == 0 || sum == 0 ? -120 : max(-120, 10 * log10(sum / Float(count)))
        lock.withLock {
            lastSeen = CACurrentMediaTime()
            stopped = false
            // Fast up, slow down, like a studio meter.
            level = max(rms, level - 1.5)
            peak = max(top == 0 ? -120 : 20 * log10(top), peak - 1.5)
        }
    }

    func markStopped() { lock.withLock { stopped = true } }
    func reset() { lock.withLock { lastSeen = 0; level = -120; peak = -120; size = nil; stopped = false } }

    var snapshot: (idle: Double, level: Float, peak: Float, size: VideoInfo?, stopped: Bool) {
        lock.withLock { (CACurrentMediaTime() - lastSeen, level, peak, size, stopped) }
    }
}

private func hostTime(_ sample: CMSampleBuffer, from clock: CMClock?) -> CMTime {
    let time = CMSampleBufferGetPresentationTimeStamp(sample)
    guard let clock else { return time }
    return CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock())
}

private func floatChannels(_ sample: CMSampleBuffer) -> [[Float]]? {
    guard let format = CMSampleBufferGetFormatDescription(sample),
          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
          asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32
    else { return nil }
    let frames = CMSampleBufferGetNumSamples(sample)
    return try? sample.withAudioBufferList { list, _ in
        var channels: [[Float]] = []
        for buffer in list {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let count = Int(buffer.mNumberChannels)
            for channel in 0..<count { channels.append((0..<frames).map { data[$0 * count + channel] }) }
        }
        return channels
    }
}

final class CameraSource: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let monitor = Monitor()
    private let queue = DispatchQueue(label: "camera", qos: .userInteractive)
    private var writer: VideoTrackWriter?

    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera], mediaType: .video, position: .unspecified).devices
    }

    func start(deviceID: String?) {
        queue.async { [self] in
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            let device = deviceID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .video)
            if let device, let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
                session.sessionPreset = .high
                session.addInput(input)
                if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
            }
            if session.outputs.isEmpty {
                let output = AVCaptureVideoDataOutput()
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                output.setSampleBufferDelegate(self, queue: queue)
                if session.canAddOutput(output) { session.addOutput(output) }
            }
            session.commitConfiguration()
            if !session.inputs.isEmpty, !session.isRunning { session.startRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let picture = CMSampleBufferGetImageBuffer(sample) else { return }
        monitor.sawPicture(VideoInfo(width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture)))
        writer?.append(picture, at: hostTime(sample, from: session.synchronizationClock))
    }

    func setWriter(_ new: VideoTrackWriter?) { queue.sync { writer = new } }
    func setLimit(frames: Int) { queue.sync { writer?.setLimit(frames: frames) } }
    func advance() { queue.async { self.writer?.advance(to: HostClock.now - CMTime(value: 1, timescale: 2)) } }
}

final class MicSource: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let monitor = Monitor()
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "mic", qos: .userInteractive)
    private var writer: AudioTrackWriter?
    private var energy: [Float] = []
    private var channel = 0

    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    func start(deviceID: String?) {
        queue.async { [self] in
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            energy = []
            let device = deviceID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio)
            if let device, let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) { session.addInput(input) }
            if session.outputs.isEmpty {
                let output = AVCaptureAudioDataOutput()
                output.audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioTrackWriter.sampleRate,
                    AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
                ]
                output.setSampleBufferDelegate(self, queue: queue)
                if session.canAddOutput(output) { session.addOutput(output) }
            }
            session.commitConfiguration()
            if !session.inputs.isEmpty, !session.isRunning { session.startRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let channels = floatChannels(sample), !channels.isEmpty else { return }
        // Audio interfaces show up with several inputs; follow the one the mic is plugged into,
        // and stop switching once the recording runs.
        if energy.count != channels.count { energy = Array(repeating: 0, count: channels.count); channel = 0 }
        for (i, samples) in channels.enumerated() { energy[i] = energy[i] * 0.99 + samples.reduce(0) { $0 + $1 * $1 } }
        if writer == nil, let loudest = energy.indices.max(by: { energy[$0] < energy[$1] }), energy[loudest] > energy[channel] * 4 { channel = loudest }
        let voice = [channels[min(channel, channels.count - 1)]]
        monitor.heard(voice)
        writer?.append(voice, at: hostTime(sample, from: session.synchronizationClock))
    }

    func setWriter(_ new: AudioTrackWriter?) { queue.sync { writer = new } }
    func setLimit(frames: Int) { queue.sync { writer?.setLimit(frames: frames) } }
}

/// Something that can be recorded: a whole screen or one window.
struct ScreenTarget: Identifiable, Hashable {
    enum Kind: Hashable { case display(CGDirectDisplayID), window(CGWindowID) }
    var kind: Kind
    var title: String
    var id: Kind { kind }
}

enum ScreenKit {
    static func content() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    }

    static func targets() async -> [ScreenTarget] {
        guard let content = try? await content() else { return [] }
        let displays = content.displays.enumerated().map { index, display in
            ScreenTarget(kind: .display(display.displayID), title: content.displays.count == 1 ? "Entire screen" : "Screen \(index + 1)")
        }
        let windows = content.windows.filter {
            $0.windowLayer == 0 && $0.frame.width > 200 && $0.frame.height > 150 && !($0.title ?? "").isEmpty
                && $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier
        }.map { ScreenTarget(kind: .window($0.windowID), title: "\($0.owningApplication?.applicationName ?? "") – \($0.title ?? "")") }
        return displays + windows
    }

    /// This app and notification banners stay out of the recording.
    static func hidden(_ content: SCShareableContent, showSelf: Bool) -> [SCRunningApplication] {
        content.applications.filter {
            $0.bundleIdentifier == "com.apple.notificationcenterui"
                || (!showSelf && $0.processID == ProcessInfo.processInfo.processIdentifier)
        }
    }
}

final class ScreenSource: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let monitor = Monitor()
    let preview = AVSampleBufferDisplayLayer()
    private let queue = DispatchQueue(label: "screen", qos: .userInteractive)
    @MainActor private var stream: SCStream?
    @MainActor private var starting: Task<Void, Error>?
    private var writer: VideoTrackWriter?
    private var latest: CVPixelBuffer?
    private var lastPreview = 0.0

    /// Starts run one after another. Two at once would leave a second capture feeding the same file.
    @MainActor func start(target: ScreenTarget.Kind?, fps: Int, showsCursor: Bool, showSelf: Bool = false) async throws {
        let previous = starting
        let task = Task {
            _ = await previous?.result
            try await open(target: target, fps: fps, showsCursor: showsCursor, showSelf: showSelf)
        }
        starting = task
        try await task.value
    }

    @MainActor private func open(target: ScreenTarget.Kind?, fps: Int, showsCursor: Bool, showSelf: Bool) async throws {
        if let old = stream { stream = nil; try? await old.stopCapture() }
        let content = try await ScreenKit.content()
        let filter: SCContentFilter
        if case .window(let id)? = target, let window = content.windows.first(where: { $0.windowID == id }) {
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            var display = content.displays.first { $0.displayID == CGMainDisplayID() } ?? content.displays.first
            if case .display(let id)? = target, let chosen = content.displays.first(where: { $0.displayID == id }) { display = chosen }
            guard let display else { throw CocoaError(.featureUnsupported) }
            filter = SCContentFilter(display: display, excludingApplications: ScreenKit.hidden(content, showSelf: showSelf), exceptingWindows: [])
        }
        let config = SCStreamConfiguration()
        let width = filter.contentRect.width * CGFloat(filter.pointPixelScale), height = filter.contentRect.height * CGFloat(filter.pointPixelScale)
        let shrink = min(1, 3840 / max(width, height))
        config.width = Int(width * shrink) / 2 * 2
        config.height = Int(height * shrink) / 2 * 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.showsCursor = showsCursor
        config.queueDepth = 8
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let picture = CMSampleBufferGetImageBuffer(sample),
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue
        else { return }
        monitor.sawPicture(VideoInfo(width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture)))
        latest = picture
        writer?.append(picture, at: hostTime(sample, from: stream.synchronizationClock))

        let now = CACurrentMediaTime()
        if now - lastPreview > 0.1 {
            lastPreview = now
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as NSArray?
            (attachments?.firstObject as? NSMutableDictionary)?[kCMSampleAttachmentKey_DisplayImmediately] = true
            if preview.status == .failed { preview.flush() }
            preview.enqueue(sample)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { monitor.markStopped() }

    /// A still screen sends nothing, so the file starts with the picture already showing instead of black.
    func setWriter(_ new: VideoTrackWriter?) {
        queue.sync {
            writer = new
            if let latest { new?.append(latest, at: HostClock.now) }
        }
    }
    func setLimit(frames: Int) { queue.sync { writer?.setLimit(frames: frames) } }
    /// Screen pictures arrive within a few hundredths of a second, so waiting a quarter second is safe,
    /// and it leaves few enough frames to write that a paused video resumes without a stutter.
    func advance() { queue.async { self.writer?.advance(to: HostClock.now - CMTime(value: 1, timescale: 4)) } }
}

/// Everything the Mac plays. Runs apart from the picture, so closing a recorded window or
/// restarting one stream never touches the other.
final class DesktopAudioSource: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let monitor = Monitor()
    private let queue = DispatchQueue(label: "desktop-audio", qos: .userInteractive)
    @MainActor private var stream: SCStream?
    @MainActor private var starting: Task<Void, Error>?
    private var writer: AudioTrackWriter?

    @MainActor func start(includeSelf: Bool = false) async throws {
        let previous = starting
        let task = Task {
            _ = await previous?.result
            try await open(includeSelf: includeSelf)
        }
        starting = task
        try await task.value
    }

    @MainActor private func open(includeSelf: Bool) async throws {
        if let old = stream { stream = nil; try? await old.stopCapture() }
        let content = try await ScreenKit.content()
        guard let display = content.displays.first else { throw CocoaError(.featureUnsupported) }
        let config = SCStreamConfiguration()
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.capturesAudio = true
        config.sampleRate = AudioTrackWriter.sampleRate
        config.channelCount = 2
        config.excludesCurrentProcessAudio = !includeSelf
        let filter = SCContentFilter(display: display, excludingApplications: ScreenKit.hidden(content, showSelf: true), exceptingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, let channels = floatChannels(sample), let first = channels.first else { return }
        let stereo = [first, channels.count > 1 ? channels[1] : first]
        monitor.heard(stereo)
        writer?.append(stereo, at: hostTime(sample, from: stream.synchronizationClock))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { monitor.markStopped() }

    func setWriter(_ new: AudioTrackWriter?) { queue.sync { writer = new } }
    func setLimit(frames: Int) { queue.sync { writer?.setLimit(frames: frames) } }
}
