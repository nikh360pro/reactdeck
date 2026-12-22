import AVFoundation
import VideoToolbox

/// Writes one video source as a constant-frame-rate .mov on the shared host clock.
/// Call everything on one serial queue.
public final class VideoTrackWriter {
    public let info: VideoInfo
    public private(set) var framesWritten = 0
    /// Slots filled by repeating the previous picture (normal for a still screen).
    public private(set) var repeatedFrames = 0
    public var failure: Error? { writer.status == .failed ? (writer.error ?? CocoaError(.fileWriteUnknown)) : nil }

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let fps: Int
    private var start: CMTime?
    private var limit = Int.max
    private var lastBuffer: CVPixelBuffer?
    private var scaler: VTPixelTransferSession?

    public init(url: URL, info: VideoInfo, fps: Int, bitrate: Int, codec: AVVideoCodecType = .hevc) throws {
        self.info = info
        self.fps = fps
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Written in self-contained pieces, so a crash loses seconds instead of the whole take.
        writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: info.width,
            AVVideoHeightKey: info.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                // One keyframe a second keeps scrubbing fast in the editor.
                AVVideoMaxKeyFrameIntervalKey: fps,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: info.width,
            kCVPixelBufferHeightKey as String: info.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
    }

    /// Frame 0 is the picture showing at `start`.
    public func arm(start: CMTime) { self.start = start }

    public func setLimit(frames: Int) { limit = frames }

    public func append(_ buffer: CVPixelBuffer, at time: CMTime) {
        guard let start, let picture = fitted(buffer) else { return }
        let position = (time - start).seconds * Double(fps)
        defer { lastBuffer = picture }
        guard position > -0.5 else { return }

        // Snap to the expected slot unless clearly off. Without this slack, a camera whose
        // timing sits between two slots would flip-flop and stutter.
        let slot: Int
        if abs(position - Double(framesWritten)) <= 0.75 {
            slot = framesWritten
        } else {
            slot = Int(position.rounded())
        }
        guard slot >= framesWritten else { return }
        repeatLast(until: slot, fallback: picture)
        if framesWritten == slot { write(picture) }
    }

    /// Keeps the file growing while the source has nothing new to show.
    public func advance(to time: CMTime) {
        guard let start else { return }
        repeatLast(until: Int(((time - start).seconds * Double(fps)).rounded(.down)), fallback: nil)
    }

    /// Pads to exactly `frames` and closes the file.
    public func finish(frames: Int) async throws {
        limit = frames
        while framesWritten < frames, writer.status == .writing {
            let before = framesWritten
            repeatLast(until: frames, fallback: nil)
            if framesWritten == before { try await Task.sleep(for: .milliseconds(4)) }
        }
        if let failure { throw failure }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
        if let failure { throw failure }
    }

    private func repeatLast(until slot: Int, fallback: CVPixelBuffer?) {
        guard framesWritten < min(slot, limit), let picture = lastBuffer ?? fallback ?? blackFrame() else { return }
        while framesWritten < min(slot, limit) {
            guard write(picture) else { return }
            repeatedFrames += 1
        }
    }

    @discardableResult
    private func write(_ buffer: CVPixelBuffer) -> Bool {
        guard framesWritten < limit, writer.status == .writing, input.isReadyForMoreMediaData else { return false }
        let time = CMTime(value: CMTimeValue(framesWritten), timescale: CMTimeScale(fps))
        guard adaptor.append(buffer, withPresentationTime: time) else { return false }
        framesWritten += 1
        return true
    }

    /// Sources can change size mid-recording (a resized window, a different webcam); the file cannot.
    private func fitted(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetWidth(buffer) == info.width, CVPixelBufferGetHeight(buffer) == info.height { return buffer }
        if scaler == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scaler)
            if let scaler {
                VTSessionSetProperty(scaler, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
            }
        }
        guard let scaler, let target = pooledBuffer() else { return nil }
        return VTPixelTransferSessionTransferImage(scaler, from: buffer, to: target) == noErr ? target : nil
    }

    private func pooledBuffer() -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }

    private func blackFrame() -> CVPixelBuffer? {
        guard let buffer = pooledBuffer() else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for (plane, value) in [(0, Int32(16)), (1, Int32(128))] {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
            memset(base, value, CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
        }
        return buffer
    }
}
