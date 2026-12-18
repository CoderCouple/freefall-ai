import AppKit

/// Hold-to-talk on the right Option key. A modifier on its own never types anything into the
/// app in front, so Freefall doesn't need to swallow keystrokes.
/// A quick tap (under 0.25 s) opens the text box instead of listening.
public final class Hotkey {
    public var onPress: (() -> Void)?
    public var onRelease: ((_ heldFor: TimeInterval) -> Void)?
    /// Esc while Freefall is busy: stop talking and clear the pointer.
    public var onEscape: (() -> Void)?

    static let rightOption: UInt16 = 61
    private var monitors: [Any] = []
    private var downAt: Date?

    public init() {}

    public func start() {
        let flags: (NSEvent) -> Void = { [weak self] e in self?.handleFlags(e) }
        let keys: (NSEvent) -> Void = { [weak self] e in
            if e.keyCode == 53 { self?.onEscape?() }
            // Another key while Option is down means the user is typing ⌥-something, not talking to us.
            if self?.downAt != nil { self?.downAt = nil; self?.onRelease?(-1) }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keys) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
    }

    public func stop() { monitors.forEach(NSEvent.removeMonitor); monitors = [] }

    private func handleFlags(_ e: NSEvent) {
        guard e.keyCode == Self.rightOption else { return }
        let down = e.modifierFlags.contains(.option)
        if down, downAt == nil {
            // Only Option alone: ⇧⌥ or ⌘⌥ are someone else's shortcuts.
            guard e.modifierFlags.intersection([.command, .control, .shift]).isEmpty else { return }
            downAt = Date()
            onPress?()
        } else if !down, let t = downAt {
            downAt = nil
            onRelease?(Date().timeIntervalSince(t))
        }
    }
}
