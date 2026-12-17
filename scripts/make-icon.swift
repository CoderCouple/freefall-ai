// Renders Resources/AppIcon.icns: the triple-chevron mark on an Obsidian rounded square,
// in Apple's macOS icon grid (824 pt body on a 1024 canvas, ~185 pt corner radius).
// Run: swift scripts/make-icon.swift && iconutil -c icns Resources/AppIcon.iconset
import AppKit

let periwinkle = CGColor(srgbRed: 0x8B / 255, green: 0x9A / 255, blue: 0xFF / 255, alpha: 1)
let chevrons: [[(CGFloat, CGFloat)]] = [   // same geometry as Brand.mark (100 × 115 box)
    [(0, 0), (50, 45), (100, 0), (100, 22), (50, 67), (0, 22)],
    [(15, 43.5), (50, 75), (85, 43.5), (85, 61.5), (50, 93), (15, 61.5)],
    [(30, 83), (50, 101), (70, 83), (70, 97), (50, 115), (30, 97)],
]

func render(_ px: Int) -> Data {
    let s = CGFloat(px) / 1024
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s, y: s)
    // Body with a soft drop shadow, as macOS icons have.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.35))
    ctx.addPath(CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil))
    ctx.setFillColor(CGColor(srgbRed: 0x0B / 255, green: 0x0D / 255, blue: 0x10 / 255, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
    // A faint periwinkle glow from the top, so the dark tile isn't flat.
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil))
    ctx.clip()
    let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [
        CGColor(srgbRed: 0.33, green: 0.38, blue: 0.75, alpha: 0.45), CGColor(srgbRed: 0.04, green: 0.05, blue: 0.06, alpha: 0)] as CFArray,
        locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 900), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 900), endRadius: 700, options: [])
    ctx.restoreGState()
    // The mark, centred, ~52% of the body width. Mark coordinates are y-down; flip them.
    let markW: CGFloat = 430, scale = markW / 100, markH = 115 * scale
    let ox = 512 - markW / 2, oy = 512 + markH / 2
    ctx.setFillColor(periwinkle)
    for pts in chevrons {
        ctx.addLines(between: pts.map { CGPoint(x: ox + $0.0 * scale, y: oy - $0.1 * scale) })
        ctx.closePath()
    }
    ctx.fillPath()
    return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
}

let dir = URL(fileURLWithPath: "Resources/AppIcon.iconset")
try? FileManager.default.removeItem(at: dir)
try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: dir.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(base * 2).write(to: dir.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
print("Wrote \(dir.path)")
