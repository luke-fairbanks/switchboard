// Draws the app icon: three status dots on a dark rounded square.
// Usage: swift scripts/make-icon.swift Resources/AppIcon.icns
//        swift scripts/make-icon.swift --ios Phone/App/Assets.xcassets/AppIcon.appiconset/AppIcon.png
//        (the iPhone version fills the square edge to edge; iOS rounds the corners itself)
import AppKit

func render(_ px: Int, fullBleed: Bool = false) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: fullBleed ? 3 : 4, hasAlpha: !fullBleed, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let inset = fullBleed ? 0 : s * 0.1
    let tile = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = fullBleed ? 0 : tile.width * 0.225
    let path = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)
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

if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "--ios" {
    try! render(1024, fullBleed: true).write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
    print("Wrote \(CommandLine.arguments[2])")
    exit(0)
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
