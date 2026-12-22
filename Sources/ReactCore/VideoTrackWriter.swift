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
    /// The picture on screen now, repeated until the next one is due.
    private var current: CVPixelBuffer?
    /// Pictures the encoder has not taken yet, each with the frame where it must first appear.
    private var waiting: [(slot: Int, picture: CVPixelBuffer)] = []
    private var scaler: VTPixelTransferSession?

    /// HEVC when the Mac has a chip for it. Without one it is far too slow to record live, so
    /// older Macs use H.264.
    public static let bestCodec: AVVideoCodecType = {
        var list: CFArray?
        VTCopyVideoEncoderList(nil, &list)
        let encoders = list as? [[CFString: Any]] ?? []
        let hasChip = encoders.contains {
            $0[kVTVideoEncoderList_CodecType] as? UInt32 == kCMVideoCodecType_HEVC
                && $0[kVTVideoEncoderList_IsHardwareAccelerated] as? Bool == true
        }
        return hasChip ? .hevc : .h264
    }()

    public init(url: URL, info: VideoInfo, fps: Int, bitrate: Int, codec: AVVideoCodecType = VideoTrackWriter.bestCodec) throws {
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
                // H.264 needs more data for the same quality.
                AVVideoAverageBitRateKey: codec == .h264 ? bitrate * 3 / 2 : bitrate,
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
        guard position > -0.5 else { current = picture; return }

        // Snap to the expected slot unless clearly off. Without this slack, a camera whose
        // timing sits between two slots would flip-flop and stutter.
        let next = waiting.last.map { $0.slot + 1 } ?? framesWritten
        let slot = abs(position - Double(next)) <= 0.75 ? next : Int(position.rounded())
        if slot >= next {
            // Holding many pictures would starve the capture system, so a busy encoder loses
            // in-between pictures. It never shows one early.
            if waiting.count == 4 { waiting.removeLast() }
            waiting.append((slot, picture))
        } else if waiting.isEmpty {
            current = picture
        } else {
            waiting[waiting.count - 1].picture = picture
        }
        drain(to: slot + 1)
    }

    /// Keeps the file growing while the source has nothing new to show.
    public func advance(to time: CMTime) {
        guard let start else { return }
        // The tolerance stops 69 frames being computed as 68.999 and rounded down.
        drain(to: Int(((time - start).seconds * Double(fps) + 1e-6).rounded(.down)))
    }

    /// Pads to exactly `frames` and closes the file.
    public func finish(frames: Int) async throws {
        limit = frames
        while framesWritten < frames, writer.status == .writing {
            let before = framesWritten
            drain(to: frames)
            if framesWritten == before { try await Task.sleep(for: .milliseconds(4)) }
        }
        if let failure { throw failure }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(fps)))
        await writer.finishWriting()
        if let failure { throw failure }
    }

    /// Writes frames up to `slot`, for as long as the encoder accepts them.
    private func drain(to slot: Int) {
        while framesWritten < min(slot, limit) {
            if let first = waiting.first, first.slot <= framesWritten {
                guard write(first.picture) else { return }
                current = first.picture
                waiting.removeFirst()
            } else {
                guard let picture = current ?? waiting.first?.picture ?? blackFrame(), write(picture) else { return }
                repeatedFrames += 1
            }
        }
    }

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
