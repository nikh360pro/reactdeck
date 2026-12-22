// Draws the app icon: swift scripts/make_icon.swift <output.iconset>
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func icon(_ pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let s = CGFloat(pixels) / 1024
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: x * s, y: y * s, width: w * s, height: h * s), xRadius: r * s, yRadius: r * s).fill()
    }
    box(100, 100, 824, 824, 186, NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 1))
    // Face and screen side by side, joined by the record light.
    box(210, 340, 292, 344, 44, NSColor(srgbRed: 0.98, green: 0.74, blue: 0.28, alpha: 1))
    box(522, 340, 292, 344, 44, NSColor(srgbRed: 0.32, green: 0.62, blue: 1.0, alpha: 1))
    box(402, 402, 220, 220, 110, NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 1))
    box(432, 432, 160, 160, 80, NSColor(srgbRed: 1.0, green: 0.27, blue: 0.30, alpha: 1))
    return bitmap.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try icon(size).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
    try icon(size * 2).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
