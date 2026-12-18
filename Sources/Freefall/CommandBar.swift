import AppKit
import Carbon.HIToolbox
import FreefallCore
import SwiftUI

/// A system-wide hotkey through Carbon's RegisterEventHotKey. Unlike an event monitor it
/// consumes the keystroke, so ⌥Space doesn't also type a non-breaking space in the front app.
/// Registration fails when another app already owns the combination, which is how clashes
/// are detected.
final class GlobalHotkey {
    private var ref: EventHotKeyRef?
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false
    private let id: UInt32

    private init(id: UInt32) { self.id = id }

    /// Returns nil if the combination is taken.
    static func register(keyCode: Int, modifiers: Int, id: UInt32, _ action: @escaping () -> Void) -> GlobalHotkey? {
        installHandlerOnce()
        let hk = GlobalHotkey(id: id)
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers),
                                         EventHotKeyID(signature: OSType(0x4646_4C4C), id: id),   // 'FFLL'
                                         GetApplicationEventTarget(), 0, &hk.ref)
        guard status == noErr, hk.ref != nil else { return nil }
        handlers[id] = action
        return hk
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        Self.handlers[id] = nil
    }

    private static func installHandlerOnce() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            DispatchQueue.main.async { GlobalHotkey.handlers[hk.id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}

/// The front door: a 640 pt bar at the upper centre of the screen under the mouse.
/// Enter asks (Guide), ⌘2 starts talking, Esc or clicking away closes it.
@MainActor
final class CommandBar: NSObject, NSWindowDelegate {
    static let shared = CommandBar()

    final class Model: ObservableObject {
        @Published var text = ""
        @Published var shortcut = "⌥ Space"
        @Published var appName = ""
    }

    let model = Model()
    var onAsk: ((String) -> Void)?
    var onTalk: (() -> Void)?
    var onAgent: ((String) -> Void)?
    var onOpen: (() -> Void)?
    private var panel: KeyablePanel!
    private var previousApp: NSRunningApplication?
    private var hotkey: GlobalHotkey?
    private(set) var shortcutLabel = "⌥ Space"

    /// ⌥Space if free, otherwise ⌃Space. Returns the label actually in use.
    @discardableResult
    func installHotkey() -> String? {
        let space = kVK_Space
        if let h = GlobalHotkey.register(keyCode: space, modifiers: optionKey, id: 1, { [weak self] in self?.toggle() }) {
            hotkey = h; shortcutLabel = "⌥ Space"
        } else if let h = GlobalHotkey.register(keyCode: space, modifiers: controlKey, id: 1, { [weak self] in self?.toggle() }) {
            hotkey = h; shortcutLabel = "⌃ Space"
            Log.voiceInfo("⌥Space is taken by another app; the command bar uses ⌃Space")
        } else {
            return nil
        }
        model.shortcut = shortcutLabel
        return shortcutLabel
    }

    func toggle() { panel?.isVisible == true ? close() : show() }

    func show() {
        if panel == nil { build() }
        previousApp = NSWorkspace.shared.frontmostApplication
        model.appName = previousApp?.localizedName ?? ""
        model.text = ""
        onOpen?()
        // Upper centre of the screen the mouse is on.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: screen.frame.midX - size.width / 2, y: screen.visibleFrame.maxY - size.height - screen.visibleFrame.height * 0.18))
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.makeKey()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.16; panel.animator().alphaValue = 1 }
    }

    func close(returnFocus: Bool = true) {
        guard panel?.isVisible == true else { return }
        panel.orderOut(nil)
        if returnFocus { previousApp?.activate() }
    }

    func windowDidResignKey(_ notification: Notification) { close(returnFocus: false) }

    private func submit() {
        let q = model.text.trimmingCharacters(in: .whitespacesAndNewlines)
        close()
        guard !q.isEmpty else { return }
        // Let the previous app come back to the front first, so the screenshot shows it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self.onAsk?(q) }
    }

    private func agent() {
        let q = model.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self.onAgent?(q) }
    }

    private func talk() {
        close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self.onTalk?() }
    }

    private func build() {
        panel = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 268),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .modalPanel
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: CommandBarView(model: model, submit: { [weak self] in self?.submit() },
                                                                  talk: { [weak self] in self?.talk() },
                                                                  agent: { [weak self] in self?.agent() },
                                                                  dismiss: { [weak self] in self?.close() }))
    }
}

struct CommandBarView: View {
    @ObservedObject var model: CommandBar.Model
    let submit: () -> Void
    let talk: () -> Void
    let agent: () -> Void
    let dismiss: () -> Void
    @FocusState private var focused: Bool

    private let graphite = Color(NSColor(hex: 0x1C1F26))
    private let elevated = Color(NSColor(hex: 0x272A33))
    private let border = Color(NSColor(hex: 0x30343E))
    private let muted = Color(NSColor(hex: 0x9CA3AF))

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                ChevronShape().fill(Color(Brand.periwinkle)).frame(width: 20, height: 15)
                TextField("Ask Freefall anything…", text: $model.text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17))
                    .foregroundColor(Color(Brand.frost))
                    .focused($focused)
                    .onSubmit(submit)
                Text("esc").font(.system(size: 11, design: .monospaced)).foregroundColor(muted)
                    .padding(.horizontal, 8).frame(height: 24).background(RoundedRectangle(cornerRadius: 6).fill(elevated))
            }
            .padding(.horizontal, 20).frame(height: 64)
            Rectangle().fill(border).frame(height: 1)

            VStack(spacing: 2) {
                row(icon: "cursorarrow.rays", title: "Guide me", subtitle: "Point at each step on screen", key: "↵", active: true, action: submit)
                row(icon: "waveform", title: "Talk it through", subtitle: "A live conversation: it answers, then listens again", key: "⌘ 2", active: false, action: talk)
                    .keyboardShortcut("2", modifiers: .command)
                row(icon: "cpu", title: "Do it for me", subtitle: "Agent: Freefall does the clicking, asks before anything risky", key: "⌘ 3", active: false, action: agent)
                    .keyboardShortcut("3", modifiers: .command)
            }
            .padding(8)

            Rectangle().fill(border).frame(height: 1)
            HStack(spacing: 8) {
                Image(systemName: "display").font(.system(size: 12)).foregroundColor(Color(Brand.glacier))
                Text("Sees: \(model.appName.isEmpty ? "the screen under your mouse" : model.appName)")
                    .font(.system(size: 12)).foregroundColor(muted)
                Spacer()
                Text(Settings.shared.model).font(.system(size: 11, design: .monospaced)).foregroundColor(Color(Brand.slate))
            }
            .padding(.horizontal, 16).frame(height: 40)
        }
        .frame(width: 640)
        .background(RoundedRectangle(cornerRadius: 16).fill(graphite))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(NSColor(hex: 0x454B62)), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .onAppear { focused = true }
        .onExitCommand(perform: dismiss)
    }

    private func row(icon: String, title: String, subtitle: String, key: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 14)).foregroundColor(Color(Brand.periwinkle))
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 8).fill(active ? Color(Brand.periwinkle).opacity(0.16) : elevated))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .medium)).foregroundColor(Color(Brand.frost))
                    Text(subtitle).font(.system(size: 12)).foregroundColor(muted)
                }
                Spacer()
                Text(key).font(.system(size: 11, design: .monospaced)).foregroundColor(active ? muted : Color(Brand.slate))
            }
            .padding(.horizontal, 12).frame(height: 44)
            .background(RoundedRectangle(cornerRadius: 10).fill(active ? elevated : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
