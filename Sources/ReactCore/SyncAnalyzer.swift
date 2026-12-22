import AVFoundation

/// Finds flashes and beeps in recorded files, to measure how well they line up.
public enum SyncAnalyzer {
    /// Times where the sound jumps from quiet to loud.
    public static func beeps(in url: URL) throws -> [Double] {
        let window = 0.001
        let levels = try WAV.envelope(of: url, window: window)
        guard let peak = levels.max(), peak > -55 else { return [] }
        var result: [Double] = []
        for (i, level) in levels.enumerated() where level > peak - 12 {
            let time = Double(i) * window
            if result.last.map({ time - $0 > 0.5 }) ?? true { result.append(time) }
        }
        return result
    }

    /// Times where the middle of the picture jumps from dark to bright.
    public static func flashes(in url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        reader.add(output)
        reader.startReading()
        var result: [Double] = []
        var wasBright = true
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let bright = centreBrightness(buffer) > 150
            if bright, !wasBright { result.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
            wasBright = bright
        }
        return result
    }

    private static func centreBrightness(_ buffer: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let x = CVPixelBufferGetWidth(buffer) / 2, y = CVPixelBufferGetHeight(buffer) / 2
        var sum = 0
        for dy in -8..<8 { for dx in -8..<8 { sum += Int(base[(y + dy) * row + x + dx]) } }
        return sum / 256
    }
}
