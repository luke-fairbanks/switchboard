// Draws the app icon: three status dots on a dark rounded square.
// Usage: swift scripts/make-icon.swift Resources/AppIcon.icns
import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let inset = s * 0.1
    let tile = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    NSGradient(starting: NSColor(red: 0.16, green: 0.17, blue: 0.21, alpha: 1),
               ending: NSColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1))!.draw(in: path, angle: -90)
    // Edge strip, like the on-screen toolbar.
    let strip = NSRect(x: tile.midX - tile.width * 0.13, y: tile.minY + tile.height * 0.16,
                       width: tile.width * 0.26, height: tile.height * 0.68)
    NSColor(white: 1, alpha: 0.08).setFill()
    NSBezierPath(roundedRect: strip, xRadius: strip.width / 2, yRadius: strip.width / 2).fill()
    let colors = [NSColor(red: 0.27, green: 0.55, blue: 1.0, alpha: 1),
                  NSColor(red: 1.0, green: 0.70, blue: 0.16, alpha: 1),
                  NSColor(red: 0.22, green: 0.78, blue: 0.45, alpha: 1)]
    let d = strip.width * 0.56
    for (i, color) in colors.enumerated() {
        let cy = strip.maxY - strip.height * (0.2 + 0.3 * CGFloat(i))
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: strip.midX - d / 2, y: cy - d / 2, width: d, height: d)).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = CommandLine.arguments[1]
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try! render(size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try! render(size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote \(out)" : "iconutil failed")
