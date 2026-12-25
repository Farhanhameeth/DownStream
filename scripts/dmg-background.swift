// Draws the installer window's background: swift scripts/dmg-background.swift <out.png> <scale>
import AppKit
let scale = Int(CommandLine.arguments[2])!, w = 660, h = 400
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w * scale, pixelsHigh: h * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: w, height: h)
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let teal = NSColor(srgbRed: 0.04, green: 0.45, blue: 0.52, alpha: 1)
NSGradient(starting: .white, ending: NSColor(srgbRed: 0.86, green: 0.94, blue: 0.95, alpha: 1))!.draw(in: NSRect(x: 0, y: 0, width: w, height: h), angle: -90)
func text(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor, y: CGFloat) {
    let a = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
    a.draw(at: NSPoint(x: (CGFloat(w) - a.size().width) / 2, y: y))
}
text("Install Downstream", 24, .semibold, NSColor(white: 0.13, alpha: 1), y: 334)
text("Drag the app onto the Applications folder", 14, .regular, NSColor(white: 0.36, alpha: 1), y: 308)
// Icons sit at y = 200 from the top, so the arrow runs along the same line.
let p = NSBezierPath()
p.lineWidth = 6; p.lineCapStyle = .round; p.lineJoinStyle = .round
p.move(to: NSPoint(x: 282, y: 195)); p.line(to: NSPoint(x: 376, y: 195))
p.move(to: NSPoint(x: 354, y: 217)); p.line(to: NSPoint(x: 378, y: 195)); p.line(to: NSPoint(x: 354, y: 173))
teal.setStroke(); p.stroke()
try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
