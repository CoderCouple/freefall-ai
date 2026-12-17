import AppKit
import FreefallCore

/// One push-to-talk loop: listen → look → ask → speak and point.
/// Every new press cancels whatever was in flight, so the user is always in charge.
@MainActor
final class LiveSession {
    private let companion: Companion
    private let listener = Listener()
    private let speaker = Speaker()
    private let hotkey = Hotkey()
    private let settings = Settings.shared
    private lazy var prompt = PromptPanel { [weak self] text in self?.ask(text) }

    private var work: Task<Void, Never>?
    private var listening = false
    private var recent: [Exchange] = []

    init(companion: Companion) {
        self.companion = companion
        listener.onLevel = { [weak self] l in Task { @MainActor in self?.companion.setLevel(l) } }
        listener.onPartial = { [weak self] t in Task { @MainActor in self?.companion.setCaption(t) } }
    }

    func start() {
        hotkey.onPress = { [weak self] in self?.pressed() }
        hotkey.onRelease = { [weak self] held in self?.released(held) }
        hotkey.onEscape = { [weak self] in self?.interrupt() }
        hotkey.start()
    }

    func openPrompt() { prompt.show(near: ScreenReader.mouseLocation()) }

    // MARK: - Hotkey

    private func pressed() {
        interrupt()
        do {
            try listener.start()
            listening = true
            companion.setMood(.listening, caption: "Listening…")
        } catch {
            show(error)
        }
    }

    private func released(_ held: TimeInterval) {
        guard listening else { return }
        listening = false
        if held < 0 {                       // ⌥ was part of another shortcut
            listener.cancel(); companion.setMood(.idle, caption: ""); return
        }
        if held < 0.25 {                    // a tap: type instead of talk
            listener.cancel(); companion.setMood(.idle, caption: ""); openPrompt(); return
        }
        work = Task { [weak self] in
            guard let self else { return }
            let text = await self.listener.finish()
            if Task.isCancelled { return }
            if text.isEmpty {
                self.companion.setMood(.idle, caption: "I didn't catch that.")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled, self.companion.mood == .idle { self.companion.setCaption("") }
                return
            }
            self.ask(text)
        }
    }

    private func interrupt() {
        work?.cancel(); work = nil
        if listening { listener.cancel(); listening = false }
        speaker.stop()
        companion.clear()
    }

    // MARK: - Asking

    func ask(_ question: String) {
        work?.cancel()
        guard let key = settings.apiKey else { show(AssistantError.noKey); SettingsWindow.show(); return }
        let model = ClaudeAssistant(apiKey: key, model: settings.model, effort: settings.effort)
        companion.setMood(.thinking, caption: question)
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let screen = try await ScreenReader.capture()
                let answer = try await model.answer(question, screen: screen, recent: self.recent)
                if Task.isCancelled { return }
                self.recent = Array((self.recent + [Exchange(question: question, answer: answer.speech)]).suffix(4))
                if self.settings.speakReplies { self.speaker.say(answer.speech, voice: self.settings.voiceIdentifier) }
                let targets = answer.pointers.compactMap { self.resolve($0, on: screen) }
                if targets.isEmpty {
                    self.companion.setMood(.idle, caption: answer.speech)
                    self.fadeCaption(after: max(4, Double(answer.speech.count) * 0.07))
                } else {
                    // Say the answer in the first caption, then let each step speak for itself.
                    var steps = targets
                    if targets.count == 1 || !self.settings.speakReplies {
                        steps[0] = .init(point: targets[0].point, frame: targets[0].frame, label: answer.speech)
                    }
                    self.companion.walk(steps)
                }
            } catch {
                if !Task.isCancelled { self.show(error) }
            }
        }
    }

    private func resolve(_ p: Pointer, on screen: ScreenContext) -> Companion.Target? {
        if let id = p.element, let e = screen.element(id) {
            return .init(point: CGPoint(x: e.frame.midX, y: e.frame.midY), frame: e.frame, label: p.label)
        }
        if let ip = p.imagePoint {
            return .init(point: screen.imageToScreen(ip), frame: nil, label: p.label)
        }
        return nil
    }

    private func show(_ error: Error) {
        companion.setMood(.idle, caption: error.localizedDescription)
        fadeCaption(after: 6)
    }

    private func fadeCaption(after seconds: Double) {
        let current = work
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, self.work == current || current == nil, self.companion.mood == .idle else { return }
            self.companion.setCaption("")
        }
    }
}

/// A small text box near the cursor for when talking isn't an option.
@MainActor
final class PromptPanel: NSObject, NSTextFieldDelegate {
    private let panel: KeyablePanel
    private let field = NSTextField()
    private var previousApp: NSRunningApplication?
    private let onSubmit: (String) -> Void

    init(onSubmit: @escaping (String) -> Void) {
        self.onSubmit = onSubmit
        panel = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 44),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let bg = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
        bg.wantsLayer = true
        bg.layer?.backgroundColor = Brand.obsidian.cgColor
        bg.layer?.cornerRadius = 12
        bg.layer?.borderWidth = 1
        bg.layer?.borderColor = Brand.periwinkle.withAlphaComponent(0.45).cgColor

        field.frame = NSRect(x: 14, y: 11, width: 352, height: 22)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Brand.font(14)
        field.textColor = Brand.frost
        field.placeholderAttributedString = NSAttributedString(string: "Ask about anything on screen…",
                                                               attributes: [.foregroundColor: Brand.slate, .font: Brand.font(14)])
        field.delegate = self
        bg.addSubview(field)
        panel.contentView = bg
    }

    /// `p` is in global top-left coordinates.
    func show(near p: CGPoint) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        var origin = NSPoint(x: p.x + 24, y: primaryHeight - p.y - 70)
        if let s = NSScreen.screens.first(where: { NSMouseInRect(NSPoint(x: p.x, y: primaryHeight - p.y), $0.frame, false) }) {
            origin.x = min(origin.x, s.visibleFrame.maxX - panel.frame.width - 8)
            origin.y = max(origin.y, s.visibleFrame.minY + 8)
        }
        panel.setFrameOrigin(origin)
        field.stringValue = ""
        previousApp = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            close()
            if !text.isEmpty { onSubmit(text) }
            return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            close(); return true
        }
        return false
    }

    /// Hand focus back to the app the user was in (not NSApp.hide, which would hide the companion too).
    private func close() {
        panel.orderOut(nil)
        previousApp?.activate()
    }
}

/// Borderless panels refuse keyboard focus unless told otherwise.
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
