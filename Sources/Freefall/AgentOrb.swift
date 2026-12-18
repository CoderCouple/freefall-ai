import AppKit
import Combine
import SwiftUI

/// Freefall's floating agent: a small orb that lives on the desktop, wanders along the screen
/// edges on its own, comes to the cursor while listening, and opens the command bar on click.
/// It never runs from the mouse: hovering stops it so it is always easy to click.
@MainActor
final class AgentOrb: NSObject {
    static let shared = AgentOrb()
    static let size: CGFloat = 64
    /// Room around the orb so its glow fades out instead of being clipped into a square.
    static let pad: CGFloat = 40

    final class Model: ObservableObject {
        @Published var hovered = false
        @Published var facing: CGFloat = 0          // radians the mark tilts toward the cursor
        @Published var dragging = false
        @Published var guiding = false
        /// Caption beside the orb: the step instruction, or a short answer.
        @Published var caption = ""
        @Published var step = ""          // "2/3", empty for single answers
        @Published var captionOnLeft = false
    }

    let model = Model()
    var onClick: (() -> Void)?

    private var panel: NSPanel!
    private var timer: Timer?
    private var watch: AnyCancellable?

    // Motion, in Cocoa screen coordinates (bottom-left origin) of the orb's centre.
    private var position = CGPoint.zero
    private var target = CGPoint.zero
    private var nextWander = Date()
    private var restUntil = Date.distantPast       // after a drag, stay where the user put it
    private var visible = false
    private var captionPanel: NSPanel!
    /// While guiding: the target to face, in Cocoa coordinates.
    private var guideFocus: CGPoint?
    private var captionUntil: Date?

    private var settings: UserDefaults { .standard }
    var wanders: Bool {
        get { settings.object(forKey: "orbWanders") as? Bool ?? true }
        set { settings.set(newValue, forKey: "orbWanders") }
    }
    var enabled: Bool {
        get { settings.object(forKey: "orbEnabled") as? Bool ?? true }
        set { settings.set(newValue, forKey: "orbEnabled"); newValue ? show() : hide() }
    }

    func start() {
        let p = OrbPanel(contentRect: NSRect(x: 0, y: 0, width: Self.size + Self.pad, height: Self.size + Self.pad),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isMovable = false
        let host = OrbHostView(orb: self)
        let art = NSHostingView(rootView: OrbView(model: model, activity: Activity.shared))
        art.frame = host.bounds
        art.autoresizingMask = [.width, .height]
        host.addSubview(art)
        p.contentView = host
        panel = p

        // The caption floats beside the orb, never takes the mouse.
        let c = OrbPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 90), styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        c.isOpaque = false
        c.backgroundColor = .clear
        c.hasShadow = false
        c.ignoresMouseEvents = true
        c.level = .floating
        c.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        c.contentView = NSHostingView(rootView: OrbCaption(model: model))
        captionPanel = c

        let saved = settings.string(forKey: "orbPosition").map(NSPointFromString)
        position = saved ?? defaultSpot()
        target = position
        if enabled { show() }

        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer!, forMode: .common)

        // When Freefall starts listening, come over to the cursor; when it's done, drift off again.
        watch = Activity.shared.$state.removeDuplicates().sink { [weak self] s in
            guard let self, !self.model.guiding else { return }
            if s == .listening || s == .thinking { self.target = self.nearCursor() }
            else if s == .idle { self.nextWander = Date().addingTimeInterval(3) }
        }
    }

    // MARK: Guiding — the orb is the AI's hand

    /// Fly beside a target (top-left coordinates), face it, and show the step's instruction.
    func guide(toCG point: CGPoint, box: CGRect, text: String, step: Int, of count: Int) {
        guard visible else { return }
        let h = Self.primaryHeight
        let r = CGRect(x: box.minX, y: h - box.maxY, width: box.width, height: box.height)   // → Cocoa
        let v = visibleRect(at: CGPoint(x: r.midX, y: r.midY))
        // Sit up and to the right of the target; flip left if there's no room.
        var spot = CGPoint(x: r.maxX + 46, y: r.maxY + 30)
        model.captionOnLeft = false
        if spot.x + 50 + 320 > v.maxX { spot.x = r.minX - 46; model.captionOnLeft = true }
        spot.x = min(max(spot.x, v.minX + 40), v.maxX - 40)
        spot.y = min(max(spot.y, v.minY + 40), v.maxY - 40)
        target = spot
        guideFocus = CGPoint(x: r.midX, y: r.midY)
        model.guiding = true
        model.caption = text
        model.step = count > 1 ? "\(step + 1)/\(count)" : ""
        captionUntil = nil
    }

    func endGuide() {
        model.guiding = false
        guideFocus = nil
        model.caption = ""
        restUntil = .distantPast
        nextWander = Date().addingTimeInterval(4)
    }

    /// A short answer with nothing to point at: show it beside the orb for a while.
    func say(_ text: String, for seconds: Double) {
        guard visible, !model.guiding else { return }
        model.step = ""
        model.caption = text
        captionUntil = Date().addingTimeInterval(seconds)
    }

    /// The orb's centre in top-left coordinates, for drawing an arrow from it.
    var centerCG: CGPoint? { visible ? CGPoint(x: position.x, y: Self.primaryHeight - position.y) : nil }
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    func show() { visible = true; panel?.orderFrontRegardless() }
    func hide() { visible = false; panel?.orderOut(nil); captionPanel?.orderOut(nil); model.guiding = false }

    // MARK: Motion

    private func tick() {
        guard visible, let panel else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let now = Date()
        let mouse = NSEvent.mouseLocation

        if !model.dragging {
            if model.guiding {
                // target set by guide(); just fly there
            } else if Activity.shared.state == .listening || Activity.shared.state == .thinking {
                target = nearCursor()                    // keep up with the user while it's working for them
            } else if wanders, !reduceMotion, !model.hovered, now > restUntil, now > nextWander {
                target = wanderSpot(avoiding: mouse)
                nextWander = now.addingTimeInterval(Double.random(in: 8...18))
            }
            // Spring-ish glide: fast to start, soft to land. Hovering freezes it in place.
            let k: CGFloat = model.hovered && !model.guiding ? 0 : (reduceMotion ? 1 : (model.guiding ? 0.16 : 0.045))
            position.x += (target.x - position.x) * k
            position.y += (target.y - position.y) * k
        }

        // Guiding: point the mark straight at the target. Otherwise glance toward the cursor.
        let want: CGFloat
        if let f = guideFocus {
            // The mark points down by default; in SwiftUI's y-down space that is (0, 1).
            want = atan2(-(f.x - position.x), -(f.y - position.y))
        } else {
            let dx = mouse.x - position.x, dy = mouse.y - position.y
            want = max(-0.35, min(0.35, atan2(dx, max(80, abs(dy))) * 0.6))
        }
        var d = want - model.facing
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        model.facing += d * 0.15

        if let until = captionUntil, now > until { model.caption = ""; captionUntil = nil }

        let bob = (reduceMotion || model.dragging) ? 0 : sin(now.timeIntervalSinceReferenceDate * 1.6) * 3
        let f = panel.frame
        panel.setFrameOrigin(NSPoint(x: position.x - f.width / 2, y: position.y - f.height / 2 + bob))

        // Caption beside the orb (right, or left near the screen edge).
        if model.caption.isEmpty {
            if captionPanel.isVisible { captionPanel.orderOut(nil) }
        } else {
            let cw = captionPanel.frame.width, ch = captionPanel.frame.height
            let x = model.captionOnLeft ? position.x - Self.size / 2 - 10 - cw : position.x + Self.size / 2 + 10
            captionPanel.setFrameOrigin(NSPoint(x: x, y: position.y - ch / 2 + bob))
            if !captionPanel.isVisible { captionPanel.orderFrontRegardless() }
        }
    }

    private func visibleRect(at p: CGPoint) -> CGRect {
        (NSScreen.screens.first { NSMouseInRect(p, $0.frame, false) } ?? NSScreen.main!).visibleFrame
    }

    private func defaultSpot() -> CGPoint {
        let v = NSScreen.main!.visibleFrame
        return CGPoint(x: v.maxX - 70, y: v.minY + 110)
    }

    /// Somewhere along the edges of the screen it's on, away from the cursor and the centre
    /// where people work.
    private func wanderSpot(avoiding mouse: CGPoint) -> CGPoint {
        let v = visibleRect(at: position).insetBy(dx: 56, dy: 56)
        var best = position
        var bestScore = -CGFloat.infinity
        for _ in 0..<12 {
            let edge = Int.random(in: 0..<4)
            let p: CGPoint
            switch edge {
            case 0: p = CGPoint(x: .random(in: v.minX...v.maxX), y: v.minY + .random(in: 0...60))    // bottom
            case 1: p = CGPoint(x: v.maxX - .random(in: 0...60), y: .random(in: v.minY...v.maxY))    // right
            case 2: p = CGPoint(x: v.minX + .random(in: 0...60), y: .random(in: v.minY...v.maxY))    // left
            default: p = CGPoint(x: .random(in: v.minX...v.maxX), y: v.maxY - .random(in: 0...40))   // top
            }
            // Far from the mouse, not too far from where it is now (so it strolls, not teleports).
            let score = hypot(p.x - mouse.x, p.y - mouse.y) - 0.6 * hypot(p.x - position.x, p.y - position.y)
            if score > bestScore { bestScore = score; best = p }
        }
        return best
    }

    private func nearCursor() -> CGPoint {
        let m = NSEvent.mouseLocation
        let v = visibleRect(at: m).insetBy(dx: 50, dy: 50)
        // Up and to the right of the cursor, clamped on screen, so it never covers what you're pointing at.
        return CGPoint(x: min(max(m.x + 90, v.minX), v.maxX), y: min(max(m.y + 70, v.minY), v.maxY))
    }

    // MARK: Mouse (called by OrbHostView)

    private var dragOffset = CGPoint.zero
    private var dragMoved = false

    func mouseDown(at screenPoint: CGPoint) {
        dragOffset = CGPoint(x: position.x - screenPoint.x, y: position.y - screenPoint.y)
        dragMoved = false
    }

    func mouseDragged(to screenPoint: CGPoint) {
        model.dragging = true
        dragMoved = true
        position = CGPoint(x: screenPoint.x + dragOffset.x, y: screenPoint.y + dragOffset.y)
        target = position
    }

    func mouseUp() {
        if dragMoved {
            model.dragging = false
            restUntil = Date().addingTimeInterval(120)   // you put it there; stay a while
            settings.set(NSStringFromPoint(position), forKey: "orbPosition")
        } else {
            onClick?()
        }
    }

    func menu() -> NSMenu {
        let m = NSMenu()
        let wander = NSMenuItem(title: "Wander on its own", action: #selector(toggleWander), keyEquivalent: "")
        wander.state = wanders ? .on : .off
        wander.target = self
        m.addItem(wander)
        let hideItem = NSMenuItem(title: "Hide floating agent", action: #selector(hideOrb), keyEquivalent: "")
        hideItem.target = self
        m.addItem(hideItem)
        return m
    }

    @objc private func toggleWander() { wanders.toggle(); if !wanders { target = position } }
    @objc private func hideOrb() { enabled = false }
}

/// Panels that never take focus, so clicking the orb doesn't pull focus from your app.
final class OrbPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Receives the mouse for the orb: click, drag, hover, right-click.
final class OrbHostView: NSView {
    private weak var orb: AgentOrb?
    init(orb: AgentOrb) { self.orb = orb; super.init(frame: NSRect(x: 0, y: 0, width: AgentOrb.size + AgentOrb.pad, height: AgentOrb.size + AgentOrb.pad)) }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds.insetBy(dx: AgentOrb.pad / 2, dy: AgentOrb.pad / 2), options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { MainActor.assumeIsolated { orb?.model.hovered = true } }
    override func mouseExited(with e: NSEvent) { MainActor.assumeIsolated { orb?.model.hovered = false } }
    override func mouseDown(with e: NSEvent) { MainActor.assumeIsolated { orb?.mouseDown(at: NSEvent.mouseLocation) } }
    override func mouseDragged(with e: NSEvent) { MainActor.assumeIsolated { orb?.mouseDragged(to: NSEvent.mouseLocation) } }
    override func mouseUp(with e: NSEvent) { MainActor.assumeIsolated { orb?.mouseUp() } }
    override func rightMouseDown(with e: NSEvent) {
        MainActor.assumeIsolated {
            guard let menu = orb?.menu() else { return }
            NSMenu.popUpContextMenu(menu, with: e, for: self)
        }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// The SwiftUI drawing sits on top; all mouse handling stays here.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        return bounds.insetBy(dx: AgentOrb.pad / 2, dy: AgentOrb.pad / 2).contains(p) ? self : nil
    }
}

struct OrbView: View {
    @ObservedObject var model: AgentOrb.Model
    @ObservedObject var activity: Activity

    var body: some View {
        TimelineView(.animation) { t in
            let time = t.date.timeIntervalSinceReferenceDate
            let state = activity.state
            let glow: Color = state == .error ? Color(NSColor(hex: 0xFBBF24)) : Color(Brand.periwinkle)
            let active = state != .idle
            let breathe = 1 + 0.03 * sin(time * 2)
            let pulse = state == .listening ? 1 + 0.08 * max(0.2, activity.level) : 1

            ZStack {
                // Soft halo: faint while idle, bright while it's doing something.
                // The window leaves pad/2 on each side, so this blur fades to nothing before the edge.
                Circle().fill(glow.opacity(active || model.guiding ? 0.35 : 0.12)).blur(radius: 8)
                    .frame(width: AgentOrb.size, height: AgentOrb.size)
                Circle()
                    .fill(RadialGradient(colors: [Color(NSColor(hex: 0x1D2340)), Color(Brand.obsidian)],
                                         center: .init(x: 0.5, y: 0.3), startRadius: 2, endRadius: AgentOrb.size * 0.7))
                    .overlay(Circle().stroke(active ? glow : Color(NSColor(hex: 0x30343E)), lineWidth: active ? 1.5 : 1))
                    .frame(width: AgentOrb.size, height: AgentOrb.size)
                    .shadow(color: .black.opacity(0.4), radius: 6, y: 3)
                Group {
                    if state == .thinking {
                        MarkSteps(lit: Int(time * 6) % 3)
                    } else {
                        MarkShape().fill(Color(Brand.periwinkle))
                    }
                }
                .frame(width: 26, height: 30)
                .rotationEffect(.radians(Double(model.facing)))
                if state == .listening {
                    Circle().fill(Color(NSColor(hex: 0xF87171))).frame(width: 9, height: 9)
                        .overlay(Circle().stroke(Color(Brand.obsidian), lineWidth: 2))
                        .offset(x: AgentOrb.size * 0.33, y: -AgentOrb.size * 0.33)
                }
            }
            .scaleEffect((model.hovered ? 1.08 : breathe) * pulse)
            .animation(.easeOut(duration: 0.15), value: model.hovered)
            .frame(width: AgentOrb.size + AgentOrb.pad, height: AgentOrb.size + AgentOrb.pad)
            .help(model.hovered ? "Freefall — click to ask, drag to move, right-click for options" : "")
        }
    }
}


/// The step instruction beside the orb: "2/3 · Choose Copy Link".
struct OrbCaption: View {
    @ObservedObject var model: AgentOrb.Model

    var body: some View {
        HStack {
            if model.captionOnLeft { Spacer(minLength: 0) }
            HStack(alignment: .top, spacing: 8) {
                if !model.step.isEmpty {
                    Text(model.step)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(Brand.obsidian))
                        .padding(.horizontal, 6).frame(height: 18)
                        .background(Capsule().fill(Color(Brand.periwinkle)))
                }
                Text(model.caption)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Color(Brand.frost))
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(4)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(Brand.obsidian).opacity(0.95)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(Brand.periwinkle).opacity(0.4)))
            .frame(maxWidth: 300, alignment: model.captionOnLeft ? .trailing : .leading)
            if !model.captionOnLeft { Spacer(minLength: 0) }
        }
        .frame(width: 320, height: 90)
        .animation(.easeOut(duration: 0.15), value: model.caption)
    }
}
