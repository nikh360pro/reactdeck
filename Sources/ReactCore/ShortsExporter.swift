import AVFoundation

/// Turns a moment into a finished vertical clip: face on top, the video underneath.
enum ShortsExporter {
    static let size = CGSize(width: 1080, height: 1920)

    static func export(_ folder: SessionFolder, manifest: SessionManifest, from start: Double, to end: Double, output: URL) async throws {
        guard let camera = manifest.camera, let screen = manifest.screen else { return }
        let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000), end: CMTime(seconds: end, preferredTimescale: 48_000))
        let composition = AVMutableComposition()

        func add(_ url: URL, _ type: AVMediaType) async throws -> AVMutableCompositionTrack? {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: type).first,
                  let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return nil }
            // A track does not keep its file open. Without this, inserting it fails with -12780.
            try withExtendedLifetime(asset) { try track.insertTimeRange(range, of: source, at: .zero) }
            return track
        }
        guard let cameraTrack = try await add(folder.camera, .video), let screenTrack = try await add(folder.screen, .video) else { return }
        if manifest.hasMic { _ = try await add(folder.mic, .audio) }
        if manifest.hasDesktop { _ = try await add(folder.desktop, .audio) }

        // The whole screen stays visible; the face fills everything above it.
        let screenHeight = min(size.height * 0.6, size.width * CGFloat(screen.height) / CGFloat(screen.width))
        let top = CGRect(x: 0, y: 0, width: size.width, height: size.height - screenHeight)
        let bottom = CGRect(x: 0, y: top.maxY, width: size.width, height: screenHeight)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: range.duration)
        instruction.layerInstructions = [
            layer(cameraTrack, source: camera, filling: top),
            layer(screenTrack, source: screen, filling: bottom),
        ]
        let video = AVMutableVideoComposition()
        video.renderSize = size
        video.frameDuration = CMTime(value: 1, timescale: CMTimeScale(manifest.fps))
        video.instructions = [instruction]

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw CocoaError(.featureUnsupported)
        }
        session.videoComposition = video
        // Without a mix, voice and video sound stay on separate tracks and most players play only one.
        let mix = AVMutableAudioMix()
        mix.inputParameters = composition.tracks(withMediaType: .audio).map { AVMutableAudioMixInputParameters(track: $0) }
        session.audioMix = mix
        session.outputURL = output
        session.outputFileType = .mp4
        await session.export()
        if let error = session.error { throw error }
    }

    private static func layer(_ track: AVCompositionTrack, source: VideoInfo, filling target: CGRect) -> AVVideoCompositionLayerInstruction {
        let width = CGFloat(source.width), height = CGFloat(source.height)
        let scale = max(target.width / width, target.height / height)
        let crop = CGRect(x: (width - target.width / scale) / 2, y: (height - target.height / scale) / 2,
                          width: target.width / scale, height: target.height / scale)
        let instruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        instruction.setCropRectangle(crop, at: .zero)
        instruction.setTransform(CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                                   tx: target.minX - crop.minX * scale, ty: target.minY - crop.minY * scale), at: .zero)
        return instruction
    }
}
