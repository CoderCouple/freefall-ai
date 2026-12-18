import AppKit

/// Octopod AI's palette: monochrome, like Octonote. Black surfaces, white marks.
/// `periwinkle` and `glacier` keep their names as the accent slots, now white and light grey.
enum Brand {
    static let obsidian = NSColor(hex: 0x0B0D10)
    static let periwinkle = NSColor(hex: 0xFFFFFF)
    static let glacier = NSColor(hex: 0xD1D5DB)
    static let frost = NSColor(hex: 0xE5E7EB)
    static let slate = NSColor(hex: 0x6B7280)

    static func font(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let name = weight == .bold ? "Inter-Bold" : weight == .semibold ? "Inter-SemiBold" : weight == .medium ? "Inter-Medium" : "Inter-Regular"
        return NSFont(name: name, size: size) ?? .systemFont(ofSize: size, weight: weight)
    }

    /// One chevron of the mark, pointing down, tip at (w/2, h). Thickness is relative to width.
    static func chevron(width w: CGFloat, thickness t: CGFloat? = nil) -> CGPath {
        let t = t ?? w * 0.24
        let h = w * 0.5 + t
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: w / 2, y: w / 2))
        p.addLine(to: CGPoint(x: w, y: 0))
        p.addLine(to: CGPoint(x: w, y: t))
        p.addLine(to: CGPoint(x: w / 2, y: h))
        p.addLine(to: CGPoint(x: 0, y: t))
        p.closeSubpath()
        return p
    }

    /// The triple-descent mark in a 100 × 115 box: three chevrons with one slope, each narrower,
    /// separated by an even 8-unit gap so they never touch. Same geometry as the design canvas.
    static let mark: CGPath = {
        let p = CGMutablePath()
        let chevrons: [[(CGFloat, CGFloat)]] = [[(0, 0), (50, 45), (100, 0), (100, 22), (50, 67), (0, 22)],
                    [(15, 43.5), (50, 75), (85, 43.5), (85, 61.5), (50, 93), (15, 61.5)],
                    [(30, 83), (50, 101), (70, 83), (70, 97), (50, 115), (30, 97)]]
        for pts in chevrons {
            p.addLines(between: pts.map { CGPoint(x: $0.0, y: $0.1) })
            p.closeSubpath()
        }
        return p
    }()

    /// The mark drawn to fit `size`, centred, in `color`. Template images ignore the colour.
    static func markImage(size: CGFloat, color: NSColor = .black, template: Bool = true) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let scale = size / 115
            ctx.translateBy(x: (size - 100 * scale) / 2, y: 0)
            ctx.scaleBy(x: scale, y: scale)
            ctx.addPath(mark)
            ctx.setFillColor(color.cgColor)
            ctx.fillPath()
            return true
        }
        img.isTemplate = template
        return img
    }

    /// Menu bar icon: a template, so macOS tints it for light and dark menu bars.
    static func menuBarIcon() -> NSImage { markImage(size: 16) }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

extension NSWindow {
    /// Brings a menu bar app's window to the front. `activate(ignoringOtherApps:)` is ignored on
    /// macOS 14+, so the window would otherwise open behind whatever app the user is in.
    func showInFront() {
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        center()
        orderFrontRegardless()
        makeKeyAndOrderFront(nil)
        // Float for a moment so it lands above the frontmost app, then behave like a normal window.
        level = .floating
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.level = .normal }
    }
}
