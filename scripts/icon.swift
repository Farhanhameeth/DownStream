// Draws the app and extension icons: swift scripts/icon.swift <output folder>
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments[1])
func png(_ px: Int, inset: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px), r = NSRect(x: 0, y: 0, width: s, height: s).insetBy(dx: s * inset, dy: s * inset), w = r.width
    NSGradient(starting: NSColor(srgbRed: 0.10, green: 0.62, blue: 0.67, alpha: 1), ending: NSColor(srgbRed: 0.03, green: 0.33, blue: 0.42, alpha: 1))!
        .draw(in: NSBezierPath(roundedRect: r, xRadius: w * 0.225, yRadius: w * 0.225), angle: -90)
    NSColor.white.set()
    func at(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: r.minX + w * x, y: r.minY + w * y) }
    // Three streams flowing into one tray.
    let p = NSBezierPath()
    p.lineWidth = w * 0.085; p.lineCapStyle = .round; p.lineJoinStyle = .round
    p.move(to: at(0.5, 0.80)); p.line(to: at(0.5, 0.40))
    p.move(to: at(0.33, 0.54)); p.line(to: at(0.5, 0.37)); p.line(to: at(0.67, 0.54))
    p.move(to: at(0.24, 0.22)); p.line(to: at(0.76, 0.22))
    p.move(to: at(0.29, 0.78)); p.line(to: at(0.29, 0.70))
    p.move(to: at(0.71, 0.78)); p.line(to: at(0.71, 0.70))
    p.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
let set = out.appendingPathComponent("AppIcon.iconset"), ext = out.appendingPathComponent("extension")
for d in [set, ext] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
for n in [16, 32, 128, 256, 512] {
    try png(n, inset: 0.1).write(to: set.appendingPathComponent("icon_\(n)x\(n).png"))
    try png(n * 2, inset: 0.1).write(to: set.appendingPathComponent("icon_\(n)x\(n)@2x.png"))
}
for n in [16, 48, 128] { try png(n, inset: 0).write(to: ext.appendingPathComponent("\(n).png")) }
