// Draws the Tweak logo (green comment pin on the dark tile) into AppIcon.icns.
// Run: swift scripts/icon.swift   (from mac/)
import AppKit

func render(_ size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.translateBy(x: 0, y: s); ctx.scaleBy(x: 1, y: -1)        // SVG coordinates: y down
    let inset = s * 0.1, tile = s - inset * 2, k = tile / 64       // macOS icon grid: tile inside a margin
    ctx.translateBy(x: inset, y: inset); ctx.scaleBy(x: k, y: k)
    ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 64, height: 64), cornerWidth: 14, cornerHeight: 14, transform: nil))
    ctx.setFillColor(CGColor(srgbRed: 0x10/255, green: 0x14/255, blue: 0x1d/255, alpha: 1)); ctx.fillPath()
    // M32 15a17 17 0 0 1 0 34H19.5a4.5 4.5 0 0 1-4.5-4.5V32a17 17 0 0 1 17-17z
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 32, y: 15))
    p.addArc(center: CGPoint(x: 32, y: 32), radius: 17, startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
    p.addLine(to: CGPoint(x: 19.5, y: 49))
    p.addArc(center: CGPoint(x: 19.5, y: 44.5), radius: 4.5, startAngle: .pi / 2, endAngle: .pi, clockwise: false)
    p.addLine(to: CGPoint(x: 15, y: 32))
    p.addArc(center: CGPoint(x: 32, y: 32), radius: 17, startAngle: .pi, endAngle: 1.5 * .pi, clockwise: false)
    p.closeSubpath()
    ctx.addPath(p); ctx.setFillColor(CGColor(srgbRed: 0x3f/255, green: 0xb9/255, blue: 0x50/255, alpha: 1)); ctx.fillPath()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let set = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: set.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: set.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", "Resources/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")
