// Draws the app icon: swift scripts/icon.swift <out.png>
import AppKit
let side = 1024.0
let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
NSGradient(starting: NSColor(red: 0.16, green: 0.20, blue: 0.26, alpha: 1),
           ending: NSColor(red: 0.07, green: 0.09, blue: 0.12, alpha: 1))!.draw(in: tile, angle: -90)
let body = NSBezierPath(roundedRect: NSRect(x: 352, y: 212, width: 320, height: 600), xRadius: 62, yRadius: 62)
NSColor(white: 0.96, alpha: 1).setFill(); body.fill()
let glass = NSBezierPath(roundedRect: NSRect(x: 374, y: 234, width: 276, height: 556), xRadius: 42, yRadius: 42)
NSGradient(starting: NSColor(red: 0.42, green: 0.86, blue: 0.66, alpha: 1),
           ending: NSColor(red: 0.10, green: 0.55, blue: 0.52, alpha: 1))!.draw(in: glass, angle: -70)
NSColor(white: 0.08, alpha: 1).setFill()
NSBezierPath(ovalIn: NSRect(x: 499, y: 740, width: 26, height: 26)).fill()
// The Mac's pointer, on the phone's glass.
let p = NSBezierPath()
let pts: [(Double, Double)] = [(0, 0), (0, -250), (57, -196), (96, -286), (143, -266), (104, -178), (182, -178)]
p.move(to: NSPoint(x: 520 + pts[0].0, y: 560 + pts[0].1))
pts.dropFirst().forEach { p.line(to: NSPoint(x: 520 + $0.0, y: 560 + $0.1)) }
p.close(); p.lineJoinStyle = .round; p.lineWidth = 34
NSColor.white.setStroke(); p.stroke(); NSColor(white: 0.08, alpha: 1).setFill(); p.fill()
try! image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
