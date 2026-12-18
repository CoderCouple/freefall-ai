import AppKit
import QuartzCore
import FreefallCore

/// The periwinkle chevron that rides next to the user's cursor, flies to things it wants to
/// show, and carries a caption. One click-through window per screen; the chevron is drawn on
/// whichever screen it is currently over.
final class Companion {
    enum Mood { case idle, listening, thinking, pointing }

    /// A resolved place to point at, in global top-left coordinates.
    struct Target {
        let point: CGPoint; let frame: CGRect?; let label: String
        var mark: Pointer.Mark = .ring
        /// The area to annotate: the element, or a small square around a bare point.
        var box: CGRect { frame ?? CGRect(x: point.x - 14, y: point.y - 14, width: 28, height: 28) }
    }

    /// When the floating agent is on, it is the pointer: the overlay only draws annotations,
    /// and the orb flies to each step. `hand` reports its centre (top-left coordinates).
    var handEnabled: () -> Bool = { false }
    var handPosition: () -> CGPoint? = { nil }
    /// A step began: (target, index, count).
    var onStep: ((Target, Int, Int) -> Void)?

    private var windows: [CompanionWindow] = []
    private var timer: Timer?

    // Motion state, global top-left coordinates.
    private var position = CGPoint.zero
    private var heading: CGFloat = 0          // radians; 0 = tip pointing down
    private var flight: (from: CGPoint, to: CGPoint, start: CFTimeInterval, duration: CFTimeInterval)?
    private var targets: [Target] = []
    private var targetIndex = 0
    private var stepStarted: CFTimeInterval = 0
    private var mouseAtPoint = CGPoint.zero

    private(set) var mood: Mood = .idle
    private var caption = ""
    private var level: CGFloat = 0
    var onWalkthroughEnd: (() -> Void)?
    private var clickMonitor: Any?
    private var advanceAt: CFTimeInterval?

    func start() {
        // Guided steps move on when the user clicks the thing being pointed at.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
            guard let self, self.mood == .pointing, !self.targets.isEmpty else { return }
            let m = self.mouse()
            if self.targets[self.targetIndex].box.insetBy(dx: -16, dy: -16).contains(m) {
                self.advanceAt = CACurrentMediaTime() + 0.35
            }
        }
        rebuildWindows()
        position = mouse()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.rebuildWindows()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func setMood(_ m: Mood, caption: String? = nil) {
        mood = m
        if let caption { self.caption = caption }
        if m != .pointing { targets = []; flight = nil }
    }

    func setCaption(_ s: String) { caption = s }
    func setLevel(_ l: Float) { level = level * 0.6 + CGFloat(l) * 0.4 }

    /// Fly to each target in turn. Each step holds until the user has had time to look.
    func walk(_ ts: [Target]) {
        guard !ts.isEmpty else { return }
        targets = ts
        targetIndex = 0
        mood = .pointing
        beginStep()
    }

    /// Adds a step to the current walkthrough, or starts one. Lets points arrive one by one.
    func append(_ t: Target) {
        if mood == .pointing, !targets.isEmpty { targets.append(t) } else { walk([t]) }
    }

    func clear() {
        targets = []; flight = nil; caption = ""
        mood = .idle
    }

    // MARK: - Motion

    private func beginStep() {
        let t = targets[targetIndex]
        caption = t.label
        advanceAt = nil
        onStep?(t, targetIndex, targets.count)
        // Land just above the target so the chevron's tip touches it.
        let landing = CGPoint(x: t.point.x, y: (t.frame?.minY ?? t.point.y - 10) - 6 - CompanionView.size.height / 2)
        // 200–500 ms depending on distance (spec), so short hops feel snappy and long ones readable.
        let distance = hypot(landing.x - position.x, landing.y - position.y)
        flight = (position, landing, CACurrentMediaTime(), min(0.5, max(0.2, Double(distance) / 1600)))
        stepStarted = CACurrentMediaTime()
        mouseAtPoint = mouse()
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let m = mouse()
        var focus = m

        if mood == .pointing, !targets.isEmpty {
            let t = targets[targetIndex]
            focus = t.point
            if let f = flight {
                let k = min(1, (now - f.start) / f.duration)
                let e = 1 - pow(1 - k, 3)
                // A gentle arc, like something dropping in rather than sliding.
                let mid = CGPoint(x: (f.from.x + f.to.x) / 2, y: min(f.from.y, f.to.y) - 60)
                position = quad(f.from, mid, f.to, CGFloat(e))
                if k >= 1 {
                    flight = nil
                    // Landed: one ripple around the target, the "here it is" moment.
                    let r = t.frame ?? CGRect(x: t.point.x - 14, y: t.point.y - 14, width: 28, height: 28)
                    for w in windows { w.view.ripple(around: r, screenFrame: w.globalFrame) }
                }
            }
            let hand = handEnabled()
            // With the hand, each step waits for the user to click it (or 25 s); without it,
            // steps hold just long enough to read.
            let hold = hand ? 25 : max(2.8, Double(t.label.count) * 0.09)
            let movedAway = !hand && hypot(m.x - mouseAtPoint.x, m.y - mouseAtPoint.y) > 240
            let clicked = advanceAt.map { now >= $0 } ?? false
            if clicked, targetIndex == targets.count - 1 {
                targets = []; mood = .idle; caption = ""; advanceAt = nil
                onWalkthroughEnd?()
            } else if clicked || now - stepStarted > hold || (targetIndex == targets.count - 1 && movedAway) {
                if targetIndex + 1 < targets.count {
                    targetIndex += 1
                    beginStep()
                } else if now - stepStarted > (hand ? 25 : 9) || movedAway {
                    targets = []; mood = .idle; caption = ""
                    onWalkthroughEnd?()
                }
            }
        } else {
            // Trail the cursor, down and to the right, easing in so it feels alive rather than glued on.
            let home = CGPoint(x: m.x + 26, y: m.y + 28)
            position.x += (home.x - position.x) * 0.22
            position.y += (home.y - position.y) * 0.22
        }

        // Turn the tip toward whatever it's attending to.
        let want = mood == .pointing ? 0 : atan2(-(focus.x - position.x), focus.y - position.y)
        heading += angleDelta(heading, want) * 0.2

        let target = mood == .pointing && !targets.isEmpty ? targets[targetIndex] : nil
        let hand = handEnabled()
        // Annotations wait until the pointer (orb or chevron) has arrived.
        let arrived = hand ? (handPosition().map { p in target.map { hypot(p.x - $0.box.midX, p.y - $0.box.midY) < 200 } ?? false } ?? true) : flight == nil
        let steps: [CompanionView.StepMark] = targets.count > 1 ? targets.enumerated().map { i, t in
            .init(box: t.box, number: i + 1, status: i < targetIndex ? .done : i == targetIndex ? .current : .upcoming)
        } : []
        let state = CompanionView.State(position: position, heading: heading, mood: mood, caption: caption,
                                        level: level, ring: arrived ? target?.box : nil,
                                        time: now, showPointer: !hand, mark: target?.mark ?? .ring,
                                        arrowFrom: hand && arrived && target?.mark == .arrow ? handPosition() : nil,
                                        steps: steps)
        for w in windows { w.view.render(state, screenFrame: w.globalFrame) }
    }

    private func rebuildWindows() {
        windows.forEach { $0.orderOut(nil) }
        windows = NSScreen.screens.map { CompanionWindow(screen: $0) }
        windows.forEach { $0.orderFrontRegardless() }
    }

    private func mouse() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func quad(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ t: CGFloat) -> CGPoint {
        let u = 1 - t
        return CGPoint(x: u * u * a.x + 2 * u * t * b.x + t * t * c.x, y: u * u * a.y + 2 * u * t * b.y + t * t * c.y)
    }

    private func angleDelta(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        var d = b - a
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        return d
    }
}

/// Transparent, click-through, on every Space, above everything except the menu bar's own menus.
final class CompanionWindow: NSWindow {
    let view: CompanionView
    /// This screen's frame in global top-left coordinates.
    let globalFrame: CGRect

    init(screen: NSScreen) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        globalFrame = CGRect(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
                             width: screen.frame.width, height: screen.frame.height)
        view = CompanionView(frame: CGRect(origin: .zero, size: screen.frame.size))
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        contentView = view
        setFrame(screen.frame, display: false)
    }
}

final class CompanionView: NSView {
    struct State {
        let position: CGPoint, heading: CGFloat, mood: Companion.Mood, caption: String
        let level: CGFloat, ring: CGRect?, time: CFTimeInterval
        /// False when the floating agent is the pointer: draw annotations only.
        var showPointer = true
        var mark: Pointer.Mark = .ring
        var arrowFrom: CGPoint?
        var steps: [StepMark] = []
    }

    struct StepMark {
        enum Status { case done, current, upcoming }
        let box: CGRect, number: Int, status: Status
    }

    private let spotlight = CAShapeLayer()
    private let arrow = CAShapeLayer()
    private var markers: [CALayer] = []
    static let size = CGSize(width: 20, height: 15)

    private let chevron = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let bubble = CALayer()
    private let text = CATextLayer()
    private let nameTag = CALayer()
    private let tagText = CATextLayer()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        chevron.path = Brand.chevron(width: Self.size.width, thickness: 5)
        chevron.bounds = CGRect(origin: .zero, size: Self.size)
        chevron.fillColor = Brand.periwinkle.cgColor
        // White outline so it reads on light pages, dark pages and photos alike.
        chevron.strokeColor = NSColor.white.cgColor
        chevron.lineWidth = 1.5
        chevron.lineJoin = .round
        chevron.shadowColor = Brand.periwinkle.cgColor
        chevron.shadowOpacity = 0.7
        chevron.shadowRadius = 6
        chevron.shadowOffset = .zero

        ring.fillColor = Brand.periwinkle.withAlphaComponent(0.08).cgColor
        ring.strokeColor = Brand.periwinkle.cgColor
        ring.lineWidth = 2.5
        // White marks need a dark edge to show on white pages.
        ring.shadowColor = NSColor.black.cgColor
        ring.shadowOpacity = 0.75
        ring.shadowRadius = 2.5
        ring.shadowOffset = .zero

        bubble.backgroundColor = Brand.obsidian.withAlphaComponent(0.94).cgColor
        bubble.borderColor = Brand.periwinkle.withAlphaComponent(0.35).cgColor
        bubble.borderWidth = 1
        bubble.cornerRadius = 10
        text.font = Brand.font(13, weight: .medium)
        text.fontSize = 13
        text.foregroundColor = Brand.frost.cgColor
        text.isWrapped = true
        text.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        bubble.addSublayer(text)

        // The "freefall" name tag that rides beside the chevron while idle.
        nameTag.backgroundColor = Brand.periwinkle.cgColor
        nameTag.cornerRadius = 6
        tagText.string = "octopod"
        tagText.font = Brand.font(11, weight: .medium)
        tagText.fontSize = 11
        tagText.foregroundColor = Brand.obsidian.cgColor
        tagText.alignmentMode = .center
        tagText.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        nameTag.addSublayer(tagText)

        spotlight.fillColor = NSColor.black.withAlphaComponent(0.45).cgColor
        spotlight.fillRule = .evenOdd
        arrow.strokeColor = Brand.periwinkle.cgColor
        arrow.fillColor = nil
        arrow.lineWidth = 3
        arrow.lineCap = .round
        arrow.lineJoin = .round
        arrow.shadowColor = NSColor.black.cgColor
        arrow.shadowOpacity = 0.75
        arrow.shadowRadius = 3
        arrow.shadowOffset = .zero

        [spotlight, ring, arrow, bubble, nameTag, chevron].forEach { layer?.addSublayer($0) }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Spotlight, arrow and numbered step markers. Ring is drawn in render().
    private func renderAnnotations(_ s: State, screenFrame: CGRect) {
        func local(_ r: CGRect) -> CGRect { r.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY) }

        // Spotlight: dim everything except the target.
        if s.mark == .spotlight, let r = s.ring, screenFrame.intersects(r) {
            let hole = local(r).insetBy(dx: -10, dy: -10)
            let p = CGMutablePath()
            p.addRect(bounds)
            p.addPath(CGPath(roundedRect: hole, cornerWidth: 12, cornerHeight: 12, transform: nil))
            spotlight.path = p
            spotlight.isHidden = false
        } else {
            spotlight.isHidden = true
        }

        // Arrow: a gentle curve from the orb to the target's nearest edge, with a head.
        if let from = s.arrowFrom, let r = s.ring, screenFrame.intersects(r) {
            let a = CGPoint(x: from.x - screenFrame.minX, y: from.y - screenFrame.minY)
            let box = local(r).insetBy(dx: -8, dy: -8)
            let b = CGPoint(x: min(max(a.x, box.minX), box.maxX), y: min(max(a.y, box.minY), box.maxY))
            let dx = b.x - a.x, dy = b.y - a.y, len = max(1, hypot(dx, dy))
            let start = CGPoint(x: a.x + dx / len * 40, y: a.y + dy / len * 40)    // leave the orb's edge
            let ctrl = CGPoint(x: (start.x + b.x) / 2 - dy / len * 30, y: (start.y + b.y) / 2 + dx / len * 30)
            let p = CGMutablePath()
            p.move(to: start)
            p.addQuadCurve(to: b, control: ctrl)
            let ang = atan2(b.y - ctrl.y, b.x - ctrl.x)
            for side in [-1.0, 1.0] {
                p.move(to: b)
                p.addLine(to: CGPoint(x: b.x - 14 * cos(ang + side * 0.5), y: b.y - 14 * sin(ang + side * 0.5)))
            }
            arrow.path = p
            arrow.isHidden = false
        } else {
            arrow.isHidden = true
        }

        // Numbered markers on every step, so the whole path is visible at once.
        while markers.count < s.steps.count {
            let m = CALayer()
            m.cornerRadius = 11
            m.borderWidth = 2
            let t = CATextLayer()
            t.fontSize = 12
            t.font = Brand.font(12, weight: .bold)
            t.alignmentMode = .center
            t.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            m.addSublayer(t)
            layer?.insertSublayer(m, below: bubble)
            markers.append(m)
        }
        for (i, m) in markers.enumerated() {
            guard i < s.steps.count, screenFrame.intersects(s.steps[i].box) else { m.isHidden = true; continue }
            let step = s.steps[i]
            let box = local(step.box)
            m.isHidden = false
            m.frame = CGRect(x: box.minX - 12, y: box.minY - 12, width: 22, height: 22)
            let text = m.sublayers?.first as? CATextLayer
            text?.frame = CGRect(x: 0, y: 3, width: 22, height: 18)
            switch step.status {
            case .current:
                m.backgroundColor = Brand.periwinkle.cgColor; m.borderColor = Brand.periwinkle.cgColor
                text?.string = "\(step.number)"; text?.foregroundColor = Brand.obsidian.cgColor; m.opacity = 1
            case .done:
                m.backgroundColor = Brand.obsidian.cgColor; m.borderColor = Brand.periwinkle.cgColor
                text?.string = "✓"; text?.foregroundColor = Brand.periwinkle.cgColor; m.opacity = 0.7
            case .upcoming:
                m.backgroundColor = Brand.obsidian.withAlphaComponent(0.85).cgColor; m.borderColor = Brand.slate.cgColor
                text?.string = "\(step.number)"; text?.foregroundColor = Brand.frost.cgColor; m.opacity = 0.9
            }
        }
    }

    /// An expanding ring that fades out around a target, once.
    func ripple(around rect: CGRect, screenFrame: CGRect) {
        guard screenFrame.intersects(rect), !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let lr = rect.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY).insetBy(dx: -5, dy: -5)
        let r = CAShapeLayer()
        r.frame = lr
        r.path = CGPath(roundedRect: CGRect(origin: .zero, size: lr.size), cornerWidth: min(10, lr.height / 2),
                        cornerHeight: min(10, lr.height / 2), transform: nil)
        r.fillColor = nil
        r.strokeColor = Brand.periwinkle.cgColor
        r.lineWidth = 2
        r.shadowColor = NSColor.black.cgColor
        r.shadowOpacity = 0.7
        r.shadowRadius = 2.5
        r.shadowOffset = .zero
        layer?.insertSublayer(r, below: ring)
        let grow = CABasicAnimation(keyPath: "transform.scale"); grow.fromValue = 1; grow.toValue = 1.35
        let fade = CABasicAnimation(keyPath: "opacity"); fade.fromValue = 0.9; fade.toValue = 0
        let g = CAAnimationGroup(); g.animations = [grow, fade]; g.duration = 0.5
        g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        r.opacity = 0
        CATransaction.begin()
        CATransaction.setCompletionBlock { r.removeFromSuperlayer() }
        r.add(g, forKey: "ripple")
        CATransaction.commit()
    }

    func render(_ s: State, screenFrame: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let local = CGPoint(x: s.position.x - screenFrame.minX, y: s.position.y - screenFrame.minY)
        let here = bounds.insetBy(dx: -40, dy: -40).contains(local)
        chevron.isHidden = !here || !s.showPointer
        renderAnnotations(s, screenFrame: screenFrame)

        // Breathing while idle, pulsing with the voice while listening, a quick bob while thinking.
        var scale: CGFloat = 1
        var opacity: Float = 0.92
        switch s.mood {
        case .idle: scale = 1 + 0.04 * sin(s.time * 2); opacity = 0.75
        case .listening: scale = 1.1 + s.level * 0.5
        case .thinking: scale = 1 + 0.12 * abs(sin(s.time * 5))
        case .pointing: scale = 1.15
        }
        chevron.position = local
        chevron.opacity = opacity
        chevron.setAffineTransform(CGAffineTransform(rotationAngle: s.heading).scaledBy(x: scale, y: scale))

        if let r = s.ring, screenFrame.intersects(r) {
            let lr = r.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY).insetBy(dx: -5, dy: -5)
            ring.path = CGPath(roundedRect: lr, cornerWidth: min(10, lr.height / 2), cornerHeight: min(10, lr.height / 2), transform: nil)
            ring.opacity = Float(0.55 + 0.45 * abs(sin(s.time * 3)))
            ring.isHidden = false
        } else {
            ring.isHidden = true
        }

        let showTag = false   // the floating agent is Freefall's visible presence now
        nameTag.isHidden = !showTag
        if showTag {
            let w: CGFloat = 56, h: CGFloat = 18
            nameTag.frame = CGRect(x: local.x + 14, y: local.y + 8, width: w, height: h)
            nameTag.opacity = 0.9
            tagText.frame = CGRect(x: 0, y: 2, width: w, height: h - 2)
        }

        let showBubble = here && !s.caption.isEmpty && s.showPointer
        bubble.isHidden = !showBubble
        if showBubble {
            let maxW: CGFloat = 300
            let attr = NSAttributedString(string: s.caption, attributes: [.font: Brand.font(13, weight: .medium)])
            let fit = attr.boundingRect(with: CGSize(width: maxW, height: 400), options: [.usesLineFragmentOrigin])
            let size = CGSize(width: ceil(fit.width) + 22, height: ceil(fit.height) + 14)
            var origin = CGPoint(x: local.x + 18, y: local.y + 10)
            // Keep the bubble on screen.
            if origin.x + size.width > bounds.maxX - 8 { origin.x = local.x - 18 - size.width }
            if origin.y + size.height > bounds.maxY - 8 { origin.y = local.y - 10 - size.height }
            bubble.frame = CGRect(origin: origin, size: size)
            text.frame = CGRect(x: 11, y: 7, width: size.width - 22, height: size.height - 14)
            text.string = s.caption
        }
        CATransaction.commit()
    }
}
