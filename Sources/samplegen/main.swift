// Makes a short fake session with the real recording engine, so timelines and Shorts can be
// checked in an editor without a camera. Not part of the app.
import AppKit
import AVFoundation
import ReactCore
import VideoToolbox

setvbuf(stdout, nil, _IONBF, 0)
let parent = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "sample")
let fps = 30, length = 90.0
let session = SessionFolder(url: parent.appendingPathComponent("Sample Reaction"))
try? FileManager.default.removeItem(at: session.url)
try FileManager.default.createDirectory(at: session.url, withIntermediateDirectories: true)

func voice(_ t: Double) -> Float {
    if (40...41.8).contains(t) || (81...83).contains(t) { return 0.7 }
    return (3...12).contains(t) || (30...50).contains(t) || (78...88).contains(t) ? 0.09 : 0.0006
}
func playing(_ t: Double) -> Bool { (12...34).contains(t) || (54...82).contains(t) }

let start = CMTime(seconds: 500, preferredTimescale: 1_000_000_000)
func at(_ t: Double) -> CMTime { start + CMTime(seconds: t, preferredTimescale: 1_000_000_000) }

func text(_ string: String, _ size: CGFloat, _ point: CGPoint, _ color: NSColor = .white) {
    string.draw(at: point, withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .bold), .foregroundColor: color])
}

final class Canvas {
    let size: VideoInfo
    private var transfer: VTPixelTransferSession!
    init(_ size: VideoInfo) {
        self.size = size
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
    }
    private func buffer(_ format: OSType) -> CVPixelBuffer {
        var buffer: CVPixelBuffer!
        CVPixelBufferCreate(nil, size.width, size.height, format, [
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ] as CFDictionary, &buffer)
        return buffer
    }
    func draw(_ body: () -> Void) -> CVPixelBuffer {
        let rgb = buffer(kCVPixelFormatType_32BGRA), yuv = buffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        CVPixelBufferLockBaseAddress(rgb, [])
        let context = CGContext(data: CVPixelBufferGetBaseAddress(rgb), width: size.width, height: size.height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(rgb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        body()
        CVPixelBufferUnlockBaseAddress(rgb, [])
        VTPixelTransferSessionTransferImage(transfer, from: rgb, to: yuv)
        return yuv
    }
}

func record(_ url: URL, _ info: VideoInfo, bitrate: Int, _ draw: @escaping (Double) -> Void) async throws {
    let writer = try VideoTrackWriter(url: url, info: info, fps: fps, bitrate: bitrate)
    writer.arm(start: start)
    let canvas = Canvas(info)
    for step in 0..<Int(length * 10) {
        let t = Double(step) / 10
        writer.append(canvas.draw { draw(t) }, at: at(t))
        while writer.framesWritten < step * fps / 10, writer.failure == nil {
            try await Task.sleep(for: .milliseconds(1))
            writer.advance(to: at(t))
        }
    }
    print(url.lastPathComponent, VideoTrackWriter.bestCodec.rawValue, "frames", writer.framesWritten, writer.failure.map { "failed: \($0)" } ?? "")
    try await writer.finish(frames: Int(length) * fps)
}

let camera = VideoInfo(width: 1920, height: 1080), screen = VideoInfo(width: 1512, height: 982)
try await record(session.camera, camera, bitrate: 8_000_000) { t in
    NSColor(calibratedRed: 0.16, green: 0.12, blue: 0.24, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: 1920, height: 1080).fill()
    let bounce = CGFloat(voice(t) > 0.05 ? abs(sin(t * 6)) * 30 : 0)
    NSColor(calibratedRed: 0.95, green: 0.76, blue: 0.6, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: 740, y: 300 + bounce, width: 440, height: 520)).fill()
    NSColor.black.setFill()
    for x in [860.0, 1020] { NSBezierPath(ovalIn: NSRect(x: x, y: 600 + bounce, width: 40, height: 50)).fill() }
    let mouth = voice(t) > 0.5 ? 140.0 : voice(t) > 0.05 ? 20 + abs(sin(t * 9)) * 50 : 10
    NSBezierPath(ovalIn: NSRect(x: 890, y: 460 + bounce - mouth / 2, width: 140, height: mouth)).fill()
    text(String(format: "CAMERA  %05.1f", t), 48, CGPoint(x: 60, y: 60))
}
try await record(session.screen, screen, bitrate: 12_000_000) { t in
    (playing(t) ? NSColor(calibratedRed: 0.05, green: 0.25, blue: 0.4, alpha: 1) : NSColor(calibratedWhite: 0.15, alpha: 1)).setFill()
    NSRect(x: 0, y: 0, width: 1512, height: 982).fill()
    NSColor.systemRed.setFill()
    NSRect(x: 50, y: 100, width: 1412 * t / length, height: 12).fill()
    text(playing(t) ? "VIDEO PLAYING" : "PAUSED", 100, CGPoint(x: 350, y: 500))
    text(String(format: "SCREEN  %05.1f", t), 55, CGPoint(x: 50, y: 150))
}

let mic = try AudioTrackWriter(url: session.mic, channels: 1, bits: 24)
let desktop = try AudioTrackWriter(url: session.desktop, channels: 2, bits: 16)
mic.arm(start: start)
desktop.arm(start: start)
for i in 0..<Int(length * 100) {
    let t = Double(i) / 100
    let speech = (0..<480).map { n -> Float in
        let x = t + Double(n) / 48_000
        let syllable = Float(0.6 + 0.4 * sin(x * 25))
        return voice(x) * syllable * Float(sin(x * 2 * .pi * 170) + 0.5 * sin(x * 2 * .pi * 510) + Double.random(in: -0.3...0.3)) / 1.6
    }
    let music = (0..<480).map { n -> Float in
        let x = t + Double(n) / 48_000
        return playing(x) ? Float(sin(x * 2 * .pi * 262) + sin(x * 2 * .pi * 330) + sin(x * 2 * .pi * 392)) * 0.06 : 0
    }
    mic.append([speech], at: at(t))
    desktop.append([music, music], at: at(t))
}
try mic.finish(frames: Int(length) * 48_000)
try desktop.finish(frames: Int(length) * 48_000)

var manifest = SessionManifest(fps: fps)
manifest.durationFrames = Int(length) * fps
manifest.state = .recorded
manifest.camera = camera
manifest.screen = screen
manifest.hasMic = true
manifest.hasDesktop = true
manifest.marks = [48]
try session.save(manifest)
let result = try await EditorPack.build(session, makeShorts: true) { print($0) }
print("Rough cut:", result.roughCutLength, "moments:", result.analysis.moments, "shorts:", result.shorts.count)
