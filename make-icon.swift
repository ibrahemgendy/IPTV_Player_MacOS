import AppKit
let out = CommandLine.arguments[1]
for (pt, scale) in [(16,1),(16,2),(32,1),(32,2),(128,1),(128,2),(256,1),(256,2),(512,1),(512,2)] {
    let px = CGFloat(pt * scale)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(px), pixelsHigh: Int(px), bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = NSRect(x: px*0.1, y: px*0.1, width: px*0.8, height: px*0.8)
    let body = NSBezierPath(roundedRect: r, xRadius: px*0.18, yRadius: px*0.18)
    NSGradient(starting: NSColor(red: 0.10, green: 0.13, blue: 0.22, alpha: 1), ending: NSColor(red: 0.16, green: 0.36, blue: 0.62, alpha: 1))!.draw(in: body, angle: 70)
    NSColor.white.withAlphaComponent(0.95).setStroke()
    let screen = NSBezierPath(roundedRect: NSRect(x: px*0.24, y: px*0.33, width: px*0.52, height: px*0.36), xRadius: px*0.05, yRadius: px*0.05)
    screen.lineWidth = px*0.035; screen.stroke()
    let stand = NSBezierPath(); stand.move(to: NSPoint(x: px*0.38, y: px*0.25)); stand.line(to: NSPoint(x: px*0.62, y: px*0.25))
    stand.lineWidth = px*0.035; stand.lineCapStyle = .round; stand.stroke()
    NSColor(red: 1, green: 0.72, blue: 0.27, alpha: 1).setFill()
    let play = NSBezierPath(); play.move(to: NSPoint(x: px*0.45, y: px*0.42)); play.line(to: NSPoint(x: px*0.45, y: px*0.60)); play.line(to: NSPoint(x: px*0.60, y: px*0.51)); play.close(); play.fill()
    let name = "icon_\(pt)x\(pt)" + (scale == 2 ? "@2x" : "") + ".png"
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
}
