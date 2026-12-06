import AppKit
func draw(_ s: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(s), pixelsHigh: Int(s), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let pad = s * 0.08, r = NSRect(x: pad, y: pad, width: s - 2*pad, height: s - 2*pad)
    let bg = NSBezierPath(roundedRect: r, xRadius: s*0.22, yRadius: s*0.22)
    NSGradient(colors: [NSColor(red: 0.07, green: 0.12, blue: 0.24, alpha: 1), NSColor(red: 0.05, green: 0.38, blue: 0.45, alpha: 1)])!.draw(in: bg, angle: -60)
    // grid lines
    NSColor(white: 1, alpha: 0.08).setStroke()
    for i in 1...3 { let y = r.minY + r.height * CGFloat(i)/4; let p = NSBezierPath(); p.move(to: NSPoint(x: r.minX + s*0.08, y: y)); p.line(to: NSPoint(x: r.maxX - s*0.08, y: y)); p.lineWidth = s*0.006; p.stroke() }
    // trend line
    func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: r.minX + r.width*x, y: r.minY + r.height*y) }
    let pts = [pt(0.14,0.30), pt(0.30,0.46), pt(0.44,0.38), pt(0.60,0.60), pt(0.72,0.54)]
    let line = NSBezierPath(); line.move(to: pts[0]); pts.dropFirst().forEach { line.line(to: $0) }
    line.lineWidth = s*0.035; line.lineCapStyle = .round; line.lineJoinStyle = .round
    NSColor(white: 1, alpha: 0.92).setStroke(); line.stroke()
    for p in pts.dropLast() { NSColor.white.setFill(); NSBezierPath(ovalIn: NSRect(x: p.x - s*0.02, y: p.y - s*0.02, width: s*0.04, height: s*0.04)).fill() }
    // check badge
    let c = pt(0.74, 0.70), br = s*0.115
    NSColor(red: 0.20, green: 0.80, blue: 0.45, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: c.x-br, y: c.y-br, width: 2*br, height: 2*br)).fill()
    let ck = NSBezierPath(); ck.move(to: NSPoint(x: c.x-br*0.45, y: c.y-br*0.02)); ck.line(to: NSPoint(x: c.x-br*0.1, y: c.y-br*0.38)); ck.line(to: NSPoint(x: c.x+br*0.5, y: c.y+br*0.38))
    ck.lineWidth = s*0.032; ck.lineCapStyle = .round; ck.lineJoinStyle = .round
    NSColor.white.setStroke(); ck.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}
let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for (n, px) in [("16",16),("16@2x",32),("32",32),("32@2x",64),("128",128),("128@2x",256),("256",256),("256@2x",512),("512",512),("512@2x",1024)] {
    let d = draw(CGFloat(px)).representation(using: .png, properties: [:])!
    try! d.write(to: URL(fileURLWithPath: "\(out)/icon_\(n.replacingOccurrences(of: "@2x", with: "x2")).png"))
}
