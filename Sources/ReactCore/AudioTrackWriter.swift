import CoreMedia
import Foundation

/// Writes one audio source as a WAV that stays locked to the shared host clock.
///
/// A microphone's own clock runs a few parts per million fast or slow, which adds up to audible
/// drift over an hour. Every chunk is compared with where the host clock says it belongs, and
/// nudged by a sample or two. Real gaps (an unplugged mic) become silence, so sync survives.
/// Call everything on one serial queue.
public final class AudioTrackWriter {
    public static let sampleRate = 48_000

    public private(set) var framesWritten = 0
    public private(set) var gaps = 0
    public private(set) var failure: Error?

    private let handle: FileHandle
    private let channels: Int
    private let bits: Int
    private var start: CMTime?
    private var limit = Int.max
    private var framesAtLastHeader = 0

    public init(url: URL, channels: Int, bits: Int) throws {
        self.channels = channels
        self.bits = bits
        try WAV.header(channels: channels, bits: bits, dataBytes: 0).write(to: url)
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    public func arm(start: CMTime) { self.start = start }

    public func setLimit(frames: Int) { limit = frames }

    /// `samples` holds one array per channel, all the same length.
    public func append(_ samples: [[Float]], at time: CMTime) {
        guard let start, samples.count == channels, let count = samples.first?.count, count > 0 else { return }
        let expected = (time - start).seconds * Double(Self.sampleRate)
        let error = expected - Double(framesWritten)
        let gapLimit = Double(Self.sampleRate) * 0.05

        if error > gapLimit || (framesWritten == 0 && error > 0) {
            if framesWritten > 0 { gaps += 1 }
            writeSilence(Int(error.rounded()))
            write(samples)
        } else if error < -gapLimit || (framesWritten == 0 && error < 0) {
            // Older than what is already on disk (or from before the start): keep only the new part.
            let skip = Int((-error).rounded())
            if skip < count { write(samples.map { Array($0[skip...]) }) }
        } else if abs(error) > Double(Self.sampleRate) / 1000 {
            let most = max(1, count / 500)
            let nudge = max(-most, min(most, Int((error * 0.1).rounded(.awayFromZero))))
            write(samples.map { Self.stretch($0, to: count + nudge) })
        } else {
            write(samples)
        }
    }

    /// Pads or trims to exactly `frames` and closes the file.
    public func finish(frames: Int) throws {
        limit = frames
        if framesWritten > frames {
            framesWritten = frames
            try handle.truncate(atOffset: UInt64(WAV.headerSize + frames * channels * bits / 8))
        }
        writeSilence(frames - framesWritten)
        updateHeader()
        try handle.close()
        if let failure { throw failure }
    }

    private func writeSilence(_ frames: Int) {
        var left = min(frames, limit - framesWritten)
        while left > 0 {
            let chunk = min(left, Self.sampleRate)
            put(Data(count: chunk * channels * bits / 8), frames: chunk)
            left -= chunk
        }
    }

    private func write(_ samples: [[Float]]) {
        let frames = min(samples[0].count, limit - framesWritten)
        guard frames > 0 else { return }
        var data = Data(capacity: frames * channels * bits / 8)
        let scale = Float(bits == 24 ? 8_388_607 : 32_767)
        for i in 0..<frames {
            for channel in samples {
                let value = Int32(max(-1, min(1, channel[i])) * scale)
                data.append(UInt8(truncatingIfNeeded: value))
                data.append(UInt8(truncatingIfNeeded: value >> 8))
                if bits == 24 { data.append(UInt8(truncatingIfNeeded: value >> 16)) }
            }
        }
        put(data, frames: frames)
    }

    private func put(_ data: Data, frames: Int) {
        do {
            try handle.write(contentsOf: data)
            framesWritten += frames
            if framesWritten - framesAtLastHeader > Self.sampleRate * 5 { updateHeader() }
        } catch {
            failure = failure ?? error
        }
    }

    private func updateHeader() {
        framesAtLastHeader = framesWritten
        do {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: WAV.header(channels: channels, bits: bits, dataBytes: framesWritten * channels * bits / 8))
            try handle.seekToEnd()
        } catch {
            failure = failure ?? error
        }
    }

    /// Catmull-Rom resample. Only ever changes a chunk by about 0.2%, which nobody can hear.
    static func stretch(_ input: [Float], to count: Int) -> [Float] {
        guard count > 0, count != input.count else { return input }
        let step = Double(input.count) / Double(count)
        let last = input.count - 1
        return (0..<count).map { i in
            let x = Double(i) * step
            let base = Int(x)
            let t = Float(x - Double(base))
            let a = input[max(0, base - 1)], b = input[min(last, base)]
            let c = input[min(last, base + 1)], d = input[min(last, base + 2)]
            return b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)))
        }
    }
}

public enum WAV {
    static let headerSize = 44

    static func header(channels: Int, bits: Int, dataBytes: Int) -> Data {
        let rate = AudioTrackWriter.sampleRate
        let size = UInt32(clamping: dataBytes)
        var data = Data()
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func put16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); put32(size &+ 36)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); put32(16)
        put16(1); put16(channels)
        put32(UInt32(rate)); put32(UInt32(rate * channels * bits / 8))
        put16(channels * bits / 8); put16(bits)
        data.append(contentsOf: Array("data".utf8)); put32(size)
        return data
    }

    struct Format {
        var channels: Int
        var bits: Int
        var frames: Int
        var bytesPerFrame: Int { channels * bits / 8 }
    }

    /// Reads the format of a file this app wrote. Length comes from the file size, so it is
    /// right even when a crash left the header stale.
    static func format(of url: URL) throws -> Format {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let head = try handle.read(upToCount: headerSize), head.count == headerSize else { throw CocoaError(.fileReadCorruptFile) }
        let size = Int(try handle.seekToEnd())
        var format = Format(channels: Int(head[22]), bits: Int(head[34]), frames: 0)
        guard format.bytesPerFrame > 0 else { throw CocoaError(.fileReadCorruptFile) }
        format.frames = (size - headerSize) / format.bytesPerFrame
        return format
    }

    /// Repairs a header left behind by a crash.
    static func repair(_ url: URL) throws {
        let format = try format(of: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: header(channels: format.channels, bits: format.bits, dataBytes: format.frames * format.bytesPerFrame))
    }

    /// Loudness in dBFS for every `window` seconds.
    public static func envelope(of url: URL, window: Double) throws -> [Float] {
        let format = try format(of: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(headerSize))
        let windowBytes = Int(Double(AudioTrackWriter.sampleRate) * window) * format.bytesPerFrame
        let sampleBytes = format.bits / 8
        let scale = 1 / Double(1 << (format.bits - 1))
        var result: [Float] = []
        while true {
            let more = try autoreleasepool { () -> Bool in
                guard let data = try handle.read(upToCount: windowBytes * max(1, Int(5 / window))), !data.isEmpty else { return false }
                data.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        let end = min(offset + windowBytes, raw.count)
                        var sum = 0.0
                        var count = 0
                        var i = offset
                        while i + sampleBytes <= end {
                            // Shifting up and back down again restores the sign.
                            var value = Int32(raw[i]) | (Int32(raw[i + 1]) << 8)
                            if sampleBytes == 3 {
                                value = ((value | (Int32(raw[i + 2]) << 16)) << 8) >> 8
                            } else {
                                value = (value << 16) >> 16
                            }
                            let sample = Double(value) * scale
                            sum += sample * sample
                            count += 1
                            i += sampleBytes
                        }
                        result.append(count == 0 || sum == 0 ? -120 : max(-120, Float(10 * log10(sum / Double(count)))))
                        offset += windowBytes
                    }
                }
                return true
            }
            if !more { return result }
        }
    }
}
