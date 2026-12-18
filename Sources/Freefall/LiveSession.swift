import AppKit
import FreefallCore

/// One push-to-talk loop: listen → look → ask → speak and point.
/// Every new press cancels whatever was in flight, so the user is always in charge.
@MainActor
final class LiveSession {
    private let companion: Companion
    private let listener = Listener()
    private let speaker = Speaker()
    private var chain: (key: String?, voice: VoiceChain)?

    /// Kokoro on this Mac first, then ElevenLabs if a key is set, then the system voice.
    /// Rebuilt only when the ElevenLabs key changes.
    private var voice: VoiceChain {
        let key = settings.elevenLabsKey
        if let c = chain, c.key == key { return c.voice }
        chain?.voice.stop()
        var providers: [VoiceProvider] = [KokoroVoice(voice: settings.kokoroVoice)]
        if let key { providers.append(ElevenLabsVoice(apiKey: key, voiceID: settings.elevenLabsVoiceID)) }
        let v = VoiceChain(providers: providers, fallback: speaker)
        chain = (key, v)
        return v
    }
    private let hotkey = Hotkey()
    private let settings = Settings.shared
    private let activity = Activity.shared
    private lazy var prompt = PromptPanel { [weak self] text in self?.ask(text) }

    private var work: Task<Void, Never>?
    /// Screen read started the moment the key goes down, so it is ready when the question is.
    private var prefetch: (task: Task<ScreenContext, Error>, at: Date)?
    private var listening = false
    private var recent: [Exchange] = []
    private var spokeThisTurn = false
    private var stepCount = 0

    init(companion: Companion) {
        self.companion = companion
        listener.onLevel = { [weak self] l in Task { @MainActor in self?.companion.setLevel(l); self?.activity.level = CGFloat(l) } }
        listener.onPartial = { [weak self] t in Task { @MainActor in self?.companion.setCaption(t); self?.activity.set(.listening, t) } }
        // When a walkthrough finishes, the island goes back to idle.
        companion.onWalkthroughEnd = { [weak self] in self?.activity.settle(after: 0.5) }
    }

    func start() {
        hotkey.onPress = { [weak self] in self?.pressed() }
        hotkey.onRelease = { [weak self] held in self?.released(held) }
        hotkey.onEscape = { [weak self] in self?.interrupt() }
        hotkey.start()
    }

    func openPrompt() {
        startLooking()
        prompt.show(near: ScreenReader.mouseLocation())
    }

    /// Kicks off the screenshot, the element read and the connection warm-up in parallel.
    private func startLooking() {
        prefetch?.task.cancel()
        prefetch = (Task { try await ScreenReader.capture() }, Date())
        if settings.speakReplies { voice.warmUp() }
        if let key = settings.apiKey {
            let m = ClaudeAssistant(apiKey: key, model: settings.model, effort: settings.effort)
            Task.detached(priority: .userInitiated) { await m.warmUp() }
        }
    }

    /// The prefetched screen if it is recent, otherwise a fresh one.
    private func takeScreen() async throws -> ScreenContext {
        if let p = prefetch, Date().timeIntervalSince(p.at) < 20 {
            prefetch = nil
            return try await p.task.value
        }
        return try await ScreenReader.capture()
    }

    // MARK: - Hotkey

    private func pressed() {
        interrupt()
        if let problem = Listener.permissionProblem {
            show(ListenerError.message(problem))
            Onboarding.show()
            return
        }
        startLooking()
        do {
            try listener.start()
            listening = true
            companion.setMood(.listening, caption: "Listening…")
            activity.set(.listening, "")
        } catch {
            show(error)
        }
    }

    private func released(_ held: TimeInterval) {
        guard listening else { return }
        listening = false
        if held < 0 {                       // ⌥ was part of another shortcut
            listener.cancel(); companion.setMood(.idle, caption: ""); activity.set(.idle, ""); return
        }
        if held < 0.25 {                    // a tap: type instead of talk
            listener.cancel(); companion.setMood(.idle, caption: ""); activity.set(.idle, ""); openPrompt(); return
        }
        work = Task { [weak self] in
            guard let self else { return }
            let text = await self.listener.finish()
            if Task.isCancelled { return }
            if text.isEmpty {
                let why = self.listener.lastProblem ?? "I didn’t catch that. Hold right ⌥ while you talk."
                self.companion.setMood(.idle, caption: why)
                self.activity.set(.error, why); self.activity.settle(after: 4)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled, self.companion.mood == .idle { self.companion.setCaption("") }
                return
            }
            self.ask(text)
        }
    }

    /// Stops listening, speaking and pointing. Also what the phone's Stop button does.
    func interrupt() {
        work?.cancel(); work = nil
        if listening { listener.cancel(); listening = false }
        speaker.stop()
        chain?.voice.stop()
        companion.clear()
        activity.set(.idle, "")
    }

    // MARK: - Asking

    func ask(_ question: String) {
        work?.cancel()
        if let command = QuickCommand.match(question), run(command) { return }
        guard let key = settings.apiKey else { show(AssistantError.noKey); SettingsWindow.show(); return }
        let model = ClaudeAssistant(apiKey: key, model: settings.model, effort: settings.effort)
        companion.setMood(.thinking, caption: question)
        activity.set(.thinking, question)
        work = Task { [weak self] in
            guard let self else { return }
            var t0 = Date()
            do {
                let screen = try await self.takeScreen()
                t0 = Date()
                var pointed = false
                var answer: Answer?
                for try await event in model.stream(question, screen: screen, recent: self.recent) {
                    if Task.isCancelled { return }
                    switch event {
                    case .pointer(let p):
                        // The cursor takes off on the first point, while the sentence is still streaming.
                        guard let target = self.resolve(p, on: screen) else { continue }
                        if !pointed { Log.timing("first point", since: t0) }
                        pointed = true
                        self.companion.append(target)
                        self.stepCount += 1
                        self.activity.set(.guiding(step: 1, of: 1), target.label)
                    case .sentence(let s):
                        if self.settings.speakReplies {
                            if answer == nil, !self.spokeThisTurn { Log.timing("first sentence", since: t0) }
                            self.spokeThisTurn = true
                            self.voice.enqueue(s)
                            if !pointed { self.activity.set(.answering, s) }
                        }
                    case .done(let a):
                        answer = a
                    }
                }
                self.spokeThisTurn = false
                self.stepCount = 0
                guard let answer, !Task.isCancelled else { return }
                Log.timing("answer complete", since: t0)
                self.recent = Array((self.recent + [Exchange(question: question, answer: answer.speech)]).suffix(4))
                PhoneBridge.shared.send(.answer(speech: answer.speech))
                if !pointed {
                    self.companion.setMood(.idle, caption: answer.speech)
                    self.activity.set(.answering, answer.speech)
                    self.activity.settle(after: max(4, Double(answer.speech.count) * 0.07))
                    self.fadeCaption(after: max(4, Double(answer.speech.count) * 0.07))
                } else if !self.settings.speakReplies {
                    self.companion.setCaption(answer.speech)     // silent mode: the caption carries the answer
                }
            } catch {
                self.spokeThisTurn = false
                self.stepCount = 0
                if !Task.isCancelled { self.show(error) }
            }
        }
    }

    /// Opens an app or a website locally. Returns false when the app can't be found,
    /// so the question falls through to the model.
    private func run(_ command: QuickCommand) -> Bool {
        prefetch?.task.cancel(); prefetch = nil
        switch command {
        case .openURL(let url):
            NSWorkspace.shared.open(url)
            done("Opening \(url.host ?? url.absoluteString)")
            return true
        case .openApp(let name):
            guard let app = AppFinder.find(name) else { return false }
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            done("Opening \(app.deletingPathExtension().lastPathComponent)")
            return true
        }
    }

    private func done(_ message: String) {
        companion.setMood(.idle, caption: message)
        activity.set(.answering, message)
        activity.settle(after: 1.5)
        fadeCaption(after: 1.5)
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
        activity.set(.error, error.localizedDescription)
        activity.settle(after: 6)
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
        if #available(macOS 14.0, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
        panel.orderFrontRegardless()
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

/// Finds an installed app by spoken name: exact match first, then the closest prefix.
enum AppFinder {
    static func find(_ spoken: String) -> URL? {
        let want = normalize(spoken)
        let fm = FileManager.default
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                    "/Applications/Utilities", NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        var apps: [URL] = []
        for d in dirs {
            for name in (try? fm.contentsOfDirectory(atPath: d)) ?? [] where name.hasSuffix(".app") {
                apps.append(URL(fileURLWithPath: d).appendingPathComponent(name))
            }
        }
        let named = apps.map { ($0, normalize($0.deletingPathExtension().lastPathComponent)) }
        if let exact = named.first(where: { $0.1 == want }) { return exact.0 }
        // "chrome" → Google Chrome, "vs code" → Visual Studio Code is too far; keep it to prefix/word matches.
        return named.filter { $0.1.hasPrefix(want) || $0.1.split(separator: " ").contains(where: { $0 == want }) }
            .min { $0.1.count < $1.1.count }?.0
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .replacingOccurrences(of: "[^a-z0-9 ]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
