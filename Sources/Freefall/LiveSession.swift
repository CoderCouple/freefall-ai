import AppKit
import FreefallCore

/// One push-to-talk loop: listen → look → ask → speak and point.
/// Every new press cancels whatever was in flight, so the user is always in charge.
@MainActor
final class LiveSession {
    private let companion: Companion
    private let listener = Listener()
    /// "Octo…": starts a request without a key.
    let wake = WakeWord()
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
    /// Hands-free listening (from the command bar): ends on its own after a pause.
    private var handsFree = false
    /// Live mode: a continuing conversation. After each answer finishes speaking, it listens again.
    private(set) var live = false
    /// While Freefall talks in Live mode, the recognizer keeps listening for the user cutting in.
    private var bargeWatch = false
    /// What Freefall has said this turn, so its own echo in the microphone isn't mistaken for the user.
    private var spokenThisTurn = ""
    private var lastSound = Date()
    private var heardSomething = false

    private var work: Task<Void, Never>?
    /// Screen read started the moment the key goes down, so it is ready when the question is.
    private var prefetch: (task: Task<ScreenContext, Error>, at: Date)?
    private var listening = false
    private var spokeThisTurn = false
    private var stepCount = 0

    init(companion: Companion) {
        self.companion = companion
        listener.onLevel = { [weak self] l in Task { @MainActor in
            guard let self else { return }
            self.companion.setLevel(l); self.activity.level = CGFloat(l)
            if l > 0.08 { self.lastSound = Date(); self.heardSomething = true }
            // Hands-free: 1.2 s of quiet after speech means the question is finished.
            if self.handsFree, self.listening, self.heardSomething, Date().timeIntervalSince(self.lastSound) > 1.2 {
                self.handsFree = false
                self.released(10)
            }
        } }
        listener.onPartial = { [weak self] t in Task { @MainActor in
            guard let self else { return }
            if self.bargeWatch {
                // Only new words count: anything Freefall itself is saying is its own echo.
                guard Self.isUserSpeech(t, over: self.spokenThisTurn) else { return }
                self.bargeIn()
                return
            }
            self.companion.setCaption(t); self.activity.set(.listening, t)
        } }
        // When a walkthrough finishes, the island goes back to idle.
        companion.onWalkthroughEnd = { [weak self] in
            self?.activity.settle(after: 0.5)
            AgentOrb.shared.endGuide()
        }
        // The floating agent is the hand: it flies to each step, and says it when it arrives.
        companion.handEnabled = { AgentOrb.shared.enabled }
        AgentOrb.shared.isSpeaking = { [weak self] in
            guard let self else { return false }
            return self.chain?.voice.isSpeaking ?? self.speaker.isSpeaking
        }
        companion.handPosition = { AgentOrb.shared.centerCG }
        companion.onStep = { [weak self] t, i, n in
            guard let self else { return }
            self.activity.set(.guiding(step: i + 1, of: n), t.label)
            if AgentOrb.shared.enabled {
                AgentOrb.shared.guide(toCG: t.point, box: t.box, text: t.label, step: i, of: n)
            }
            // Step 1 is covered by the spoken overview; later steps speak as the hand arrives.
            if i > 0, self.settings.speakReplies { self.voice.enqueue(t.label) }
        }
    }

    func start() {
        hotkey.onPress = { [weak self] in self?.pressed() }
        hotkey.onRelease = { [weak self] held in self?.released(held) }
        hotkey.onEscape = { [weak self] in self?.interrupt() }
        hotkey.start()
        startWakeWord()
    }

    // MARK: - Wake word

    private func startWakeWord() {
        wake.onHeard = { [weak self] after in
            guard let self else { return }
            self.companion.setMood(.listening, caption: after.isEmpty ? "Listening…" : after)
            self.activity.set(.listening, after)
        }
        wake.onCommand = { [weak self] text in
            guard let self else { return }
            self.startLooking()
            self.ask(text)
        }
        wake.onWake = { [weak self] in self?.listenHandsFree() }
        // Listen for "Octo" only while nothing else is using the microphone or the speaker,
        // so Octopod never wakes itself up by saying its own name.
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let speaking = self.chain?.voice.isSpeaking ?? self.speaker.isSpeaking
                let quiet = !self.listening && !self.live && !speaking
                    && (self.activity.state == .idle || self.wake.isRunning)
                self.wake.setActive(self.settings.wakeWord && quiet)
            }
        }
    }

    /// Tap of right ⌥: the command bar, same as ⌥Space.
    func openPrompt() { CommandBar.shared.show() }

    // MARK: - Live mode

    /// ⌃⌥V or "Talk it through": start (or end) a conversation.
    func toggleLive() { live ? endLive(saying: nil) : startLive() }

    func startLive() {
        live = true
        if settings.speakReplies { voice.enqueue("I'm listening.") }
        continueLive(after: 0.2)
    }

    func endLive(saying line: String?) {
        guard live else { return }
        live = false
        handsFree = false
        if listening { listener.cancel(); listening = false }
        if let line, settings.speakReplies { voice.enqueue(line) }
        activity.set(.idle, "")
    }

    /// After an answer, wait for Freefall to finish talking, then listen again.
    private func continueLive(after delay: Double = 0.35) {
        guard live else { return }
        Task { [weak self] in
            // Don't listen to ourselves, and don't cut a walkthrough short: wait until the voice is
            // quiet and any guided steps are finished (up to 3 minutes).
            for _ in 0..<1800 {
                guard let self, self.live else { return }
                let speaking = self.chain?.voice.isSpeaking ?? self.speaker.isSpeaking
                // While it talks, listen for the user cutting in.
                if speaking, !self.bargeWatch, !self.listening { self.startBargeWatch() }
                if self.listening { return }                       // the user barged in; already listening
                if !speaking, self.companion.mood != .pointing { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, self.live else { return }
            if self.bargeWatch { self.bargeWatch = false; self.listener.cancel() }
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard self.live, !self.listening else { return }
            self.listenHandsFree()
        }
    }

    private func startBargeWatch() {
        do { try listener.start(); bargeWatch = true } catch { bargeWatch = false }
    }

    /// The user started talking over Freefall: stop speaking and listen to them, keeping what
    /// the recognizer has already heard.
    private func bargeIn() {
        bargeWatch = false
        chain?.voice.stop()
        speaker.stop()
        listening = true
        handsFree = true
        heardSomething = true
        lastSound = Date()
        companion.setMood(.listening, caption: "Listening…")
        activity.set(.listening, "")
    }

    /// True when a partial transcript contains at least two words Freefall didn't just say,
    /// and most of its latest words are new: that's the user, not the speaker's echo.
    nonisolated static func isUserSpeech(_ heard: String, over spoken: String) -> Bool {
        func words(_ s: String) -> [String] {
            s.lowercased().components(separatedBy: CharacterSet.letters.union(.decimalDigits).inverted).filter { $0.count > 1 }
        }
        let said = Set(words(spoken))
        let recent = Array(words(heard).suffix(6))
        let new = recent.filter { !said.contains($0) }
        return new.count >= 2 && Double(new.count) / Double(max(1, recent.count)) >= 0.5
    }

    /// Removes Freefall's own echo from the start of what the user said after barging in.
    nonisolated static func stripEcho(_ heard: String, spoken: String) -> String {
        let said = Set(spoken.lowercased().components(separatedBy: CharacterSet.letters.union(.decimalDigits).inverted))
        var parts = heard.split(separator: " ").map(String.init)
        while let first = parts.first,
              said.contains(first.lowercased().trimmingCharacters(in: .punctuationCharacters)) { parts.removeFirst() }
        return parts.joined(separator: " ")
    }

    nonisolated static func isGoodbye(_ s: String) -> Bool {
        let t = s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return ["stop", "stop listening", "that's all", "thats all", "that's it", "goodbye", "bye", "thanks that's all",
                "thank you that's all", "end", "end conversation", "we're done", "never mind"].contains(t)
    }

    /// "Talk it through" in the command bar: listen without holding a key.
    func listenHandsFree() {
        let keepLive = live
        pressed()                      // stops anything in flight (which ends live), then starts listening
        live = keepLive
        guard listening else { return }
        handsFree = true
        heardSomething = false
        lastSound = Date()
        // Give up after 8 s of silence or 30 s overall.
        Task { [weak self] in
            for _ in 0..<300 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self, self.handsFree, self.listening else { return }
                if !self.heardSomething, Date().timeIntervalSince(self.lastSound) > 8 { break }
            }
            guard let self, self.handsFree, self.listening else { return }
            self.handsFree = false
            self.released(10)
        }
    }

    /// Kicks off the screenshot, the element read and the connection warm-up in parallel.
    func startLooking() {
        prefetch?.task.cancel()
        prefetch = (Task { try await ScreenReader.capture() }, Date())
        if settings.speakReplies { voice.warmUp() }
        if let m = currentModel() { Task.detached(priority: .userInitiated) { await m.warmUp() } }
    }

    /// Where answers come from: the model on this Mac, or Claude. Nil if Claude is chosen but has no key.
    private func currentModel() -> AssistantModel? {
        if settings.answerSource == .local { return OllamaAssistant(model: settings.localModel) }
        guard let key = settings.apiKey else { return nil }
        return ClaudeAssistant(apiKey: key, model: settings.model, effort: settings.effort)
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
        wake.setActive(false)               // one listener on the microphone at a time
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
            var text = await self.listener.finish()
            if Task.isCancelled { return }
            if self.live, !self.spokenThisTurn.isEmpty { text = Self.stripEcho(text, spoken: self.spokenThisTurn) }
            if text.isEmpty, self.live, self.listener.lastProblem == nil {
                self.endLive(saying: nil)            // nobody spoke: the conversation is over
                return
            }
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

    /// Speaks a line through the current voice (used by Agent mode for its result).
    func say(_ text: String) {
        guard settings.speakReplies else { return }
        voice.enqueue(text)
    }

    /// Stops listening, speaking and pointing. Also what the phone's Stop button does.
    func interrupt() {
        if AgentRunner.shared.running { AgentRunner.shared.stop(reason: "Stopped.") }
        live = false
        work?.cancel(); work = nil
        if listening { listener.cancel(); listening = false }
        speaker.stop()
        chain?.voice.stop()
        companion.clear()
        AgentOrb.shared.endGuide()
        activity.set(.idle, "")
    }

    // MARK: - Asking

    func ask(_ question: String) {
        spokenThisTurn = ""
        work?.cancel()
        if live, Self.isGoodbye(question) { endLive(saying: "Okay. Talk soon."); return }
        lastCommand = question
        if let m = MemoryCommand.match(question) { handleMemory(m, question); continueLive(); return }
        if let command = QuickCommand.match(question), run(command) { continueLive(); return }
        // "Every weekday at 8:30 open my calendar": the user's own words, so it's saved straight away.
        if let s = ScheduleParser.parse(question) {
            let job = ScheduledJob(task: s.task, rule: s.rule)
            Scheduler.shared.add(job)
            let msg = "Okay. \(job.rule.summary.prefix(1).uppercased() + job.rule.summary.dropFirst()), I'll \(job.task.prefix(1).lowercased() + job.task.dropFirst())."
            done(msg)
            if settings.speakReplies { voice.enqueue(msg) }
            continueLive(); return
        }
        // "Find the PDF about my lease": search files by what's in them.
        if let q = FileQuery.detect(question) { findFiles(q); continueLive(); return }
        // "Open Notes and write a shopping list" is a job, not a question: hand it to the agent.
        if Intent.classify(question) == .agent, settings.apiKey != nil || settings.answerSource == .local {
            companion.clear()
            AgentRunner.shared.start(question)
            return
        }
        guard let model = currentModel() else { show(AssistantError.noKey); SettingsWindow.show(); return }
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
                // A question about the past ("what did I ask about invoices last week?") searches history first.
                var related: [Exchange] = []
                if let past = HistoryQuery.detect(question) {
                    related = TranscriptStore.shared.search(question, since: past.since, limit: 5).map {
                        Exchange(question: $0.request, answer: String($0.outcome.prefix(300)) + " (" + RelativeDateTimeFormatter().localizedString(for: $0.at, relativeTo: Date()) + ")")
                    }
                }
                for try await event in model.stream(question, screen: screen, recent: related) {
                    if Task.isCancelled { return }
                    switch event {
                    case .pointer(let p):
                        // The cursor takes off on the first point, while the sentence is still streaming.
                        guard let target = self.resolve(p, on: screen) else { continue }
                        if !pointed { Log.timing("first point", since: t0) }
                        pointed = true
                        self.companion.append(target)
                        self.stepCount += 1
                    case .sentence(let s):
                        if self.settings.speakReplies {
                            if answer == nil, !self.spokeThisTurn { Log.timing("first sentence", since: t0) }
                            self.spokeThisTurn = true
                            self.voice.enqueue(s)
                            self.spokenThisTurn += " " + s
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
                // A live conversation remembers more of what was said.
                // One shared conversation across Guide, Live and Agent.
                Conversation.shared.add(self.live ? .live : .guide, request: question, outcome:
                    answer.pointers.isEmpty ? answer.speech : answer.speech + " (pointed at: " + answer.pointers.map(\.label).joined(separator: "; ") + ")")
                PhoneBridge.shared.send(.answer(speech: answer.speech))
                if !pointed {
                    self.companion.setMood(.idle, caption: answer.speech)
                    self.activity.set(.answering, answer.speech)
                    AgentOrb.shared.say(answer.speech, for: max(4, Double(answer.speech.count) * 0.07))
                    self.activity.settle(after: max(4, Double(answer.speech.count) * 0.07))
                    self.fadeCaption(after: max(4, Double(answer.speech.count) * 0.07))
                } else if !self.settings.speakReplies {
                    self.companion.setCaption(answer.speech)     // silent mode: the caption carries the answer
                }
                self.continueLive()
            } catch {
                self.spokeThisTurn = false
                self.stepCount = 0
                if !Task.isCancelled { self.show(error); self.endLive(saying: nil) }
            }
        }
    }

    /// Opens an app or a website locally. Returns false when the app can't be found,
    /// so the question falls through to the model.
    private var lastCommand = ""

    /// "Remember that…", "Forget…", "What do you remember?" — handled on the Mac, no model call.
    private func handleMemory(_ m: MemoryCommand, _ question: String) {
        let reply: String
        switch m {
        case .remember(let kind, let fact):
            do {
                let evicted = try Memory.shared.add(kind, fact)
                reply = evicted.isEmpty ? "Got it. I'll remember that." : "Got it. I made room by forgetting the oldest note."
            } catch { reply = error.localizedDescription }
        case .forget(let phrase):
            let removed = Memory.shared.forget(matching: phrase)
            reply = removed.isEmpty ? "I couldn't find that in my memory." : "Done. I forgot \(removed.count == 1 ? "it" : "\(removed.count) things")."
        case .forgetEverything:
            Memory.shared.forgetEverything()
            Conversation.shared.clear()
            reply = "Done. My memory is empty."
        case .recall:
            let all = Memory.shared.entries(.user) + Memory.shared.entries(.notes)
            reply = all.isEmpty ? "I don't remember anything yet. Say “remember that…” to teach me."
                : "I remember: " + all.prefix(6).joined(separator: ". ") + (all.count > 6 ? ", and \(all.count - 6) more in Settings." : ".")
        }
        companion.setMood(.idle, caption: reply)
        activity.set(.answering, reply)
        activity.settle(after: 4)
        AgentOrb.shared.say(reply, for: 4)
        if settings.speakReplies { voice.enqueue(reply) }
    }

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
        case .window(let p):
            let r = SystemControl.place(p)
            done(r.hasPrefix("error") ? String(r.dropFirst(7)) : AgentAction.window(p).summary)
            return true
        case .volume(let v):
            let r = SystemControl.volume(v)
            done(r.hasPrefix("error") ? String(r.dropFirst(7)) : r.prefix(1).uppercased() + r.dropFirst())
            return true
        }
    }

    private func findFiles(_ q: String) {
        companion.setMood(.thinking, caption: "Searching your files…")
        activity.set(.thinking, "Searching files for “\(q)”")
        Task { [weak self] in
            let hits = await Task.detached(priority: .userInitiated) { FileIndex.shared.search(q, limit: 30) }.value
            guard let self else { return }
            FileSearchWindow.show(query: q)
            let msg: String
            if let top = hits.first {
                msg = "Found \(top.name)\(top.loc.isEmpty ? "" : ", \(top.loc)")" + (hits.count > 1 ? ", and \(hits.count - 1) more." : ".")
            } else {
                msg = FileIndex.shared.status.indexing ? "Still indexing your files. Nothing yet for that." : "I couldn't find a file like that."
            }
            self.done(msg)
            if self.settings.speakReplies { self.voice.enqueue(msg) }
        }
    }

    private func done(_ message: String) {
        Conversation.shared.add(.command, request: lastCommand, outcome: message)
        companion.setMood(.idle, caption: message)
        activity.set(.answering, message)
        activity.settle(after: 1.5)
        fadeCaption(after: 1.5)
    }

    /// `--demo-states`: cycles the orb and island through every state, with real speech.
    func demoStates() {
        Task { @MainActor in
            func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }
            activity.set(.idle, ""); await wait(2)
            activity.set(.listening, "where is the share button")
            for i in 0..<25 { activity.level = CGFloat(abs(sin(Double(i) * 0.7))) * 0.8; await wait(0.1) }
            activity.level = 0
            activity.set(.thinking, "Looking…"); await wait(2.5)
            activity.set(.answering, "This is how I sound when I'm speaking.")
            voice.enqueue("This is how I sound when I'm speaking.")
            await wait(3.5)
            activity.set(.error, "Example: something needs your attention."); await wait(2.5)
            activity.set(.idle, "")
        }
    }

    /// `--demo-guide`: a three-step walkthrough over real buttons in the front app, showing
    /// each kind of annotation, with no model call. For seeing the hand without asking.
    func demoGuide() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let display = CGDisplayBounds(CGMainDisplayID())
        let (elements, _) = ScreenReader.readElements(pid: app.processIdentifier, within: display)
        let buttons = elements.filter { ["button", "menubaritem", "checkbox", "tab"].contains($0.role) && $0.frame.width > 16 }
        var picks: [ScreenElement] = []
        for e in buttons where !picks.contains(where: { abs($0.frame.midX - e.frame.midX) < 120 && abs($0.frame.midY - e.frame.midY) < 80 }) {
            picks.append(e)
            if picks.count == 3 { break }
        }
        guard picks.count == 3 else {
            show(ListenerError.message("Demo needs an app with a few buttons in front (try Finder or Safari)."))
            return
        }
        let marks: [Pointer.Mark] = [.ring, .arrow, .spotlight]
        let steps = zip(picks, marks).map { e, m in
            Companion.Target(point: CGPoint(x: e.frame.midX, y: e.frame.midY), frame: e.frame,
                             label: "This is \(e.label) (\(m.rawValue))", mark: m)
        }
        companion.walk(steps)
        if settings.speakReplies { voice.enqueue("Here's a three step tour. Click each one, or wait.") }
    }

    private func resolve(_ p: Pointer, on screen: ScreenContext) -> Companion.Target? {
        if let id = p.element, let e = screen.element(id) {
            return .init(point: CGPoint(x: e.frame.midX, y: e.frame.midY), frame: e.frame, label: p.label, mark: p.mark)
        }
        if let ip = p.imagePoint {
            return .init(point: screen.imageToScreen(ip), frame: nil, label: p.label, mark: p.mark)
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
