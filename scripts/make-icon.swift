// Renders the app icon: the white Octonote octopus on an obsidian rounded square, in
// Apple's macOS icon grid (824 pt body on a 1024 canvas, ~185 pt corner radius).
// Built together with the octopus geometry, so it always matches the floating agent:
//   swiftc -parse-as-library scripts/make-icon.swift Sources/Freefall/Octopus.swift -o .build/make-icon
//   .build/make-icon Resources/AppIcon.iconset && iconutil -c icns Resources/AppIcon.iconset
import AppKit

@main
enum MakeIcon {
    static let obsidian = CGColor(srgbRed: 0x0B / 255, green: 0x0D / 255, blue: 0x10 / 255, alpha: 1)

    static func render(_ px: Int) -> Data {
        let s = CGFloat(px) / 1024
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x: s, y: s)
        // Body with a soft drop shadow, as macOS icons have.
        let body = CGRect(x: 100, y: 100, width: 824, height: 824)
        let tile = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.35))
        ctx.addPath(tile)
        ctx.setFillColor(obsidian)
        ctx.fillPath()
        ctx.restoreGState()
        // A faint white glow from the top, so the dark tile isn't flat.
        ctx.saveGState()
        ctx.addPath(tile)
        ctx.clip()
        let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [
            CGColor(gray: 1, alpha: 0.14), CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0, 1])!
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 900), startRadius: 0,
                               endCenter: CGPoint(x: 512, y: 900), endRadius: 700, options: [])
        ctx.restoreGState()
        // The octopus, ~58% of the body width. Its geometry is y-down in a 512 box; flip it.
        let size: CGFloat = 480, k = size / 512
        ctx.translateBy(x: 512 - size / 2, y: 512 + size / 2 - 10)
        ctx.scaleBy(x: k, y: -k)
        ctx.addPath(Octopus.body)
        ctx.setFillColor(.white)
        ctx.fillPath()
        // Happy face cut out in obsidian.
        ctx.setFillColor(obsidian)
        ctx.setStrokeColor(obsidian)
        ctx.setLineCap(.round)
        for part in Octopus.faces[.happy] ?? [] {
            switch part {
            case .rect(let r, let rad):
                ctx.addPath(CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil))
                ctx.fillPath()
            case .dot(let c, let r, _):
                ctx.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            case .stroke(let p, let w):
                ctx.setLineWidth(w)
                ctx.addPath(p)
                ctx.strokePath()
            }
        }
        return NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
    }

    static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Resources/AppIcon.iconset")
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            try render(base).write(to: dir.appendingPathComponent("icon_\(base)x\(base).png"))
            try render(base * 2).write(to: dir.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
        }
        print("Wrote \(dir.path)")
    }
}
