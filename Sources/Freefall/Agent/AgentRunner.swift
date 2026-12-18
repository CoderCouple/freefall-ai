import AppKit
import FFBridge
import FreefallCore
import SwiftUI

/// Agent mode: look → ask Claude for one action → policy review → approval if needed →
/// the octopus moves to the target → act → check what changed → repeat. Stops on Esc,
/// on the user touching the mouse or keyboard, on Stop in the panel, island or phone,
/// or after 30 steps.
@MainActor
final class AgentRunner: ObservableObject {
    static let shared = AgentRunner()

    struct Step: Identifiable {
        enum Status { case running, done, failed, denied, waiting }
        let id = UUID()
        var note: String
        var status: Status
    }

    struct Approval: Identifiable {
        let id = UUID().uuidString
        let summary: String
        let detail: String
        let expires: Date
        /// Whether "Always allow" is offered. Never for running commands or spending money.
        let canAlways: Bool
    }

    /// How long a yes lasts (ARCHITECTURE §6): this once, the rest of this task, or always for
    /// this exact action (kept in Settings, where it can be revoked).
    enum Scope { case once, task, always }

    /// Approvals granted for the current task, keyed by the exact action description.
    private var taskGrants: Set<String> = []
    nonisolated static let alwaysKey = "agentAlwaysAllow"
    nonisolated static var alwaysGrants: [String] {
        get { UserDefaults.standard.stringArray(forKey: alwaysKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: alwaysKey) }
    }
    private var pendingKey: String?

    /// Every action that ran, newest last, with the app it ran in (ARCHITECTURE §9 undo journal).
    struct JournalEntry {
        let bundleID: String
        let app: String
        let action: AgentAction
        /// Whether the app's own Undo can reverse it: typing and edits yes; opening apps or pages no.
        var undoable: Bool {
            switch action {
            case .type, .click, .doubleClick: return true
            case .key(let k): return !["escape", "esc", "tab", "up", "down", "left", "right", "pageup", "pagedown", "home", "end"].contains(k)
            default: return false
            }
        }
    }
    @Published private(set) var journal: [JournalEntry] = []
    @Published private(set) var undoing = false

    @Published private(set) var task = ""
    @Published private(set) var steps: [Step] = []
    @Published private(set) var running = false
    @Published private(set) var approval: Approval?
    @Published private(set) var result: String?

    var speak: ((String) -> Void)?
    private var work: Task<Void, Never>?
    private var approvalWaiter: CheckedContinuation<Bool, Never>?
    private var overrideMonitors: [Any] = []
    /// Live action (Skydive-style): while it works, Octopod keeps listening. "Stop" stops,
    /// "yes"/"no" answers an approval, anything else changes the plan at the next step.
    private let ears = WakeWord(requiresWakeWord: false)
    private var steering: [String] = []
    static let maxSteps = 30

    // MARK: Control

    func start(_ task: String) {
        stop(reason: nil)
        // Same brain as Guide: the model on this Mac, or Claude.
        let brain: AgentBrain
        if Settings.shared.answerSource == .local {
            brain = LocalAgentClient(model: Settings.shared.localModel)
        } else if let key = Settings.shared.apiKey {
            brain = AgentClient(apiKey: key, model: Settings.shared.model)
        } else {
            Activity.shared.set(.error, "Agent mode needs your Anthropic key, or choose “On this Mac” in Settings.")
            Activity.shared.settle(after: 5)
            return
        }
        self.task = task
        taskGrants = []
        journal = []
        steps = []
        result = nil
        running = true
        AgentPanel.show()
        steering = []
        startListening()
        work = Task { await run(task, client: brain) }
    }

    func stop(reason: String?) {
        guard running || work != nil else { return }
        work?.cancel(); work = nil
        ears.setActive(false)
        resolveApproval(false)
        removeOverrideMonitors()
        if running, let reason {
            result = reason
            if let i = steps.lastIndex(where: { $0.status == .running }) { steps[i].status = .failed }
        }
        running = false
        AgentOrb.shared.endGuide()
        Activity.shared.set(.idle, "")
    }

    /// From the panel, the island, voice or the phone.
    func resolveApproval(_ ok: Bool, scope: Scope = .once) {
        if let a = approval { PhoneBridge.shared.withdraw(approvalID: a.id) }
        if ok, let key = pendingKey {
            switch scope {
            case .once: break
            case .task: taskGrants.insert(key)
            case .always: if approval?.canAlways == true, !Self.alwaysGrants.contains(key) { Self.alwaysGrants.append(key) }
            }
        }
        pendingKey = nil
        approval = nil
        approvalWaiter?.resume(returning: ok)
        approvalWaiter = nil
    }

    func phoneApproval(id: String, ok: Bool) {
        guard approval?.id == id else { return }
        resolveApproval(ok)
    }

    // MARK: Listening while working

    private func startListening() {
        guard Settings.shared.listenWhileWorking, ears.problem == nil else { return }
        ears.onHeard = { t in Activity.shared.set(.listening, t) }
        ears.onCommand = { [weak self] t in Task { @MainActor in self?.heard(t) } }
        ears.setActive(true)
    }

    nonisolated static func isStop(_ t: String) -> Bool {
        let s = t.lowercased().trimmingCharacters(in: CharacterSet.letters.inverted)
        return ["stop", "stop it", "stop that", "cancel", "abort", "halt", "never mind", "nevermind", "wait stop", "stop stop",
                "octo stop", "okay stop", "no stop"].contains(s) || s.hasPrefix("stop ")
    }
    nonisolated static func isYes(_ t: String) -> Bool {
        ["yes", "yeah", "yep", "allow", "allow it", "go ahead", "do it", "okay", "ok", "sure", "approve", "yes please"]
            .contains(t.lowercased().trimmingCharacters(in: CharacterSet.letters.union(.whitespaces).inverted).trimmingCharacters(in: .whitespaces))
    }
    nonisolated static func isNo(_ t: String) -> Bool {
        ["no", "nope", "don't", "dont", "deny", "no thanks", "don't do it", "block", "no way"]
            .contains(t.lowercased().trimmingCharacters(in: CharacterSet.letters.union(.whitespaces).union(CharacterSet(charactersIn: "'")).inverted).trimmingCharacters(in: .whitespaces))
    }

    private func heard(_ text: String) {
        guard running else { return }
        if Self.isStop(text) { stop(reason: "Stopped. You said “\(text)”."); speak?("Stopped."); return }
        if approval != nil {
            if Self.isYes(text) { resolveApproval(true); return }
            if Self.isNo(text) { resolveApproval(false); return }
        }
        steering.append(text)
        steps.append(Step(note: "You: \(text)", status: .done))
        Activity.shared.set(.thinking, "Got it: \(text)")
    }

    /// What the user said since the last step, for the model; empties the queue.
    private func withSteering(_ result: String) -> String {
        guard !steering.isEmpty else { return result }
        let said = steering.map { "“\($0)”" }.joined(separator: " then ")
        steering = []
        return result + "\n\nWhile you were working, the user said: \(said). This is the user speaking to you directly: " +
            "follow it, and where it conflicts with the original task, it wins."
    }

    // MARK: Loop

    private func run(_ task: String, client: AgentBrain) async {
        installOverrideMonitors()
        defer { removeOverrideMonitors() }
        do {
            Activity.shared.set(.thinking, task)
            var screen = try await ScreenReader.capture()
            client.start(task: task, screen: screen)

            for n in 1...Self.maxSteps {
                try Task.checkCancellation()
                Activity.shared.set(.thinking, "Deciding step \(n)…")
                let step = try await client.next()
                try Task.checkCancellation()

                switch step {
                case .done(let id, let summary):
                    // They said something the model hasn't seen yet: let it act on that first.
                    if !steering.isEmpty {
                        client.report(toolUseID: id, result: withSteering("Not finished yet."), isError: false, screen: screen)
                        continue
                    }
                    finish(summary)
                    return
                case .text(let text):
                    finish(text)
                    return
                case .askUser(_, let question):
                    finish(question, asking: true)
                    return
                case .searchHistory(let id, let query):
                    Activity.shared.set(.thinking, "Searching history for “\(query)”…")
                    let hits = TranscriptStore.shared.search(query, limit: 5)
                    client.report(toolUseID: id, result: withSteering(TranscriptStore.promptText(hits) ?? "No past conversations match “\(query)”."), isError: false, screen: nil)
                    continue
                case .searchFiles(let id, let query):
                    Activity.shared.set(.thinking, "Searching files for “\(query)”…")
                    let hits = await Task.detached { FileIndex.shared.search(query, limit: 8) }.value
                    client.report(toolUseID: id, result: withSteering(FileIndex.promptText(hits)), isError: false, screen: nil)
                    continue
                case .useSkill(let id, let name):
                    let s = Skills.shared.get(name)
                    if s != nil { steps.append(Step(note: "Using skill “\(name)”", status: .done)) }
                    client.report(toolUseID: id, result: withSteering(s.map { "Skill \($0.name) (the user's saved instructions):\n\($0.body)" }
                                  ?? "No skill called \(name). Available: \(Skills.shared.all().map(\.name).joined(separator: ", "))"),
                                  isError: s == nil, screen: nil)
                    continue
                case .saveSkill(let id, let name, let desc, let body):
                    let ok = await requestApproval(summary: "Save a skill “\(name)”", detail: desc)
                    var result = "denied: the user didn't want this saved."
                    if ok {
                        do { let s = try Skills.shared.save(name: name, description: desc, body: body); result = "saved skill \(s.name)"
                             steps.append(Step(note: "Saved skill “\(s.name)”", status: .done)) }
                        catch { result = "error: \(error.localizedDescription)" }
                    }
                    client.report(toolUseID: id, result: withSteering(result), isError: !ok, screen: nil)
                    continue
                case .schedule(let id, let when, let what):
                    guard let parsed = ScheduleParser.parse("\(when) \(what)") else {
                        client.report(toolUseID: id, result: "error: couldn't read “\(when)”. Try e.g. “every weekday at 8:30” or “tomorrow at 7pm”.", isError: true, screen: nil)
                        continue
                    }
                    let job = ScheduledJob(task: parsed.task, rule: parsed.rule)
                    let ok = await requestApproval(summary: "Schedule “\(job.task)” \(job.rule.summary)", detail: "Runs as an agent task; approvals still apply.")
                    if ok { Scheduler.shared.add(job); steps.append(Step(note: "Scheduled: \(job.task), \(job.rule.summary)", status: .done)) }
                    client.report(toolUseID: id, result: withSteering(ok ? "scheduled: \(job.task), \(job.rule.summary)" : "denied: the user didn't want this scheduled."),
                                  isError: !ok, screen: nil)
                    continue
                case .invalid(let id, let reason):
                    client.report(toolUseID: id, result: "error: \(reason)", isError: true, screen: screen)
                    continue
                case .act(let id, let action, let note):
                    steps.append(Step(note: note, status: .running))
                    let i = steps.count - 1
                    Activity.shared.set(.executing(step: n), note)

                    // Policy first. Mandatory; there is no setting that turns it off.
                    let resolved = Executor.resolve(action.target, on: screen)
                    let front = NSWorkspace.shared.frontmostApplication
                    let ctx = Policy.Context(app: front?.localizedName ?? "", bundleID: front?.bundleIdentifier ?? "",
                                             targetRole: resolved?.element?.role, targetLabel: resolved?.element?.label,
                                             targetIsSecure: resolved?.element?.secure ?? false)
                    var verdict = Policy.review(action, ctx)

                    // The hand goes to the target first, so the user sees what's about to happen.
                    if let r = resolved, AgentOrb.shared.enabled {
                        let box = r.element?.frame ?? CGRect(x: r.point.x - 14, y: r.point.y - 14, width: 28, height: 28)
                        AgentOrb.shared.guide(toCG: r.point, box: box, text: note, step: n - 1, of: 0)
                        try await Task.sleep(nanoseconds: 450_000_000)
                    }

                    // A yes given earlier for this exact action (this task, or always) still stands.
                    if case .ask(let reason) = verdict, taskGrants.contains(reason) || Self.alwaysGrants.contains(reason) {
                        verdict = .allow
                        steps[i].note += " (allowed earlier)"
                    }
                    if case .ask(let reason) = verdict {
                        steps[i].status = .waiting
                        pendingKey = reason
                        Activity.shared.set(.approval, reason)
                        let ok = await requestApproval(summary: reason, detail: action.summary)
                        try Task.checkCancellation()
                        verdict = ok ? .allow : .deny("You said no")
                        steps[i].status = ok ? .running : .denied
                        Activity.shared.set(.executing(step: n), note)
                    }
                    if case .deny(let why) = verdict {
                        if steps[i].status != .denied { steps[i].status = .denied }
                        client.report(toolUseID: id, result: withSteering("denied: \(why). Do not try another way to do the same thing."), isError: true, screen: screen)
                        continue
                    }

                    let before = Probe(screen)
                    let actingApp = NSWorkspace.shared.frontmostApplication
                    let outcome = await Executor.perform(action, on: screen)
                    if !outcome.hasPrefix("error") {
                        journal.append(JournalEntry(bundleID: actingApp?.bundleIdentifier ?? "", app: actingApp?.localizedName ?? "", action: action))
                    }
                    try await Task.sleep(nanoseconds: 650_000_000)        // let the UI settle
                    screen = try await ScreenReader.capture()
                    let change = Probe(screen).changes(from: before)
                    let failed = outcome.hasPrefix("error")
                    steps[i].status = failed ? .failed : .done
                    client.report(toolUseID: id, result: withSteering("\(outcome) → \(change)"), isError: failed, screen: screen)
                }
            }
            finish("I stopped after \(Self.maxSteps) steps without finishing. Tell me how you'd like to continue.")
        } catch is CancellationError {
            // stop() already tidied up
        } catch {
            finish("Agent stopped: \(error.localizedDescription)", failed: true)
        }
    }

    /// Reverses the agent's work using each app's own Undo, newest first. Returns what it did.
    func undoAll() async {
        guard !running, !undoing else { return }
        undoing = true
        defer { undoing = false }
        var undone = 0, skipped: [String] = []
        for entry in journal.reversed() {
            guard entry.undoable else { skipped.append(entry.action.summary); continue }
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: entry.bundleID).first else {
                skipped.append("\(entry.action.summary) (\(entry.app) is closed)"); continue
            }
            app.activate()
            try? await Task.sleep(nanoseconds: 250_000_000)
            Executor.press(keyCode: CGKeyCode(Executor.keyCodes["z"]!), flags: .maskCommand)
            undone += 1
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        journal = []
        var msg = undone > 0 ? "Undid \(undone) step\(undone == 1 ? "" : "s") with each app’s Undo." : "Nothing the apps could undo."
        if !skipped.isEmpty { msg += " Not undoable: " + skipped.prefix(3).joined(separator: "; ") + (skipped.count > 3 ? "…" : "") }
        result = msg
        speak?(msg)
    }

    private func finish(_ text: String, asking: Bool = false, failed: Bool = false) {
        ears.setActive(false)
        result = text
        // Remember what was done, in which apps, so the next request can refer to it.
        let did = steps.filter { $0.status == .done }.map(\.note)
        let apps = Array(Set(journal.map(\.app).filter { !$0.isEmpty })).sorted()
        var outcome = ""
        if !did.isEmpty { outcome += "Steps: " + did.joined(separator: "; ") + ". " }
        if !apps.isEmpty { outcome += "In: " + apps.joined(separator: ", ") + ". " }
        outcome += "Result: " + text
        Conversation.shared.add(.agent, request: task, outcome: outcome)
        // Every step worked and nothing was refused: keep the path for next time.
        if !failed, !asking, !did.isEmpty, !steps.contains(where: { $0.status == .failed || $0.status == .denied }) {
            Recipes.shared.save(task: task, steps: did, apps: apps)
        }
        // Something worth remembering? Only ever a suggestion until the user keeps it.
        if !failed, !did.isEmpty {
            let s = Settings.shared
            let local = s.answerSource == .local ? s.localModel : nil
            let req = task
            Task.detached { await MemoryReviewer.review(request: req, outcome: outcome, claudeKey: s.apiKey, claudeModel: s.model, localModel: local) }
        }
        running = false
        work = nil
        AgentOrb.shared.endGuide()
        Activity.shared.set(failed ? .error : .answering, text)
        Activity.shared.settle(after: 6)
        AgentOrb.shared.say(text, for: 6)
        speak?(text)
        _ = asking
    }

    private func requestApproval(summary: String, detail: String) async -> Bool {
        let lower = summary.lowercased()
        let money = ["pay", "buy", "purchase", "order", "checkout", "donate", "subscribe", "transfer"].contains { lower.contains($0) }
        let a = Approval(summary: summary, detail: detail, expires: Date().addingTimeInterval(90),
                         canAlways: !summary.hasPrefix("Run ") && !money)
        approval = a
        PhoneBridge.shared.requestApproval(id: a.id, summary: summary, details: detail, expires: a.expires)
        NSSound(named: "Tink")?.play()
        return await withCheckedContinuation { c in
            approvalWaiter = c
            // An approval nobody answers counts as no.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 90_000_000_000)
                guard let self, self.approval?.id == a.id else { return }
                self.resolveApproval(false)
            }
        }
    }

    // MARK: The user takes over

    /// Any mouse movement or key press that isn't Freefall's own stops the agent at once.
    private func installOverrideMonitors() {
        removeOverrideMonitors()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            guard e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Executor.tag else { return }
            Task { @MainActor in
                guard let self, self.running, self.approval == nil else { return }
                self.stop(reason: "Stopped — you took over.")
            }
        }) { overrideMonitors.append(m) }
    }

    private func removeOverrideMonitors() {
        overrideMonitors.forEach(NSEvent.removeMonitor)
        overrideMonitors = []
    }
}

/// A cheap before/after fingerprint of the screen, so the model hears what its action changed.
struct Probe {
    let app: String
    let title: String
    let labels: Set<String>

    init(_ s: ScreenContext) {
        app = s.appName
        title = s.windowTitle
        labels = Set(s.elements.map { "\($0.role)|\($0.label)" })
    }

    func changes(from before: Probe) -> String {
        var out: [String] = []
        if app != before.app { out.append("app is now \(app)") }
        if title != before.title { out.append("window is now “\(title)”") }
        let added = labels.subtracting(before.labels).count, removed = before.labels.subtracting(labels).count
        if added + removed > 0 { out.append("\(added) elements appeared, \(removed) disappeared") }
        return out.isEmpty ? "no visible change — this may not have worked" : out.joined(separator: "; ")
    }
}

// MARK: - Panel

enum AgentPanel {
    @MainActor private static var panel: NSPanel?

    @MainActor static func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 440), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isMovableByWindowBackground = true
            p.contentView = NSHostingView(rootView: AgentPanelView(run: AgentRunner.shared))
            panel = p
        }
        if let s = NSScreen.main?.visibleFrame, let p = panel {
            p.setFrameOrigin(NSPoint(x: s.maxX - p.frame.width - 16, y: s.maxY - p.frame.height - 16))
        }
        panel?.orderFrontRegardless()
    }

    @MainActor static func hide() { panel?.orderOut(nil) }
}

struct AgentPanelView: View {
    @ObservedObject var run: AgentRunner
    private let carbon = Color(NSColor(hex: 0x13151A))
    private let graphite = Color(NSColor(hex: 0x1C1F26))
    private let border = Color(NSColor(hex: 0x30343E))
    private let muted = Color(NSColor(hex: 0x9CA3AF))
    private let amber = Color(NSColor(hex: 0xFBBF24))
    private let green = Color(NSColor(hex: 0x34D399))
    private let red = Color(NSColor(hex: 0xF87171))

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Agent").font(.system(size: 14, weight: .semibold)).foregroundColor(Color(Brand.frost))
                Spacer()
                statusChip
                Button { AgentPanel.hide() } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).foregroundColor(muted) }
                    .buttonStyle(.plain).padding(.leading, 6)
            }
            .padding(14)
            Rectangle().fill(border).frame(height: 1)

            VStack(alignment: .leading, spacing: 4) {
                Text("OBJECTIVE").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(Color(Brand.slate))
                Text(run.task).font(.system(size: 13)).foregroundColor(Color(Brand.frost)).lineLimit(3)
            }
            .padding(14)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(run.steps) { s in
                        HStack(alignment: .top, spacing: 10) {
                            icon(s.status).frame(width: 18)
                            Text(s.note).font(.system(size: 12.5)).foregroundColor(s.status == .denied ? muted : Color(Brand.frost))
                                .strikethrough(s.status == .denied)
                            Spacer(minLength: 0)
                        }
                    }
                    if let r = run.result {
                        Text(r).font(.system(size: 12.5)).foregroundColor(Color(Brand.glacier)).padding(.top, 4)
                    }
                }
                .padding(.horizontal, 14)
            }
            .frame(maxHeight: .infinity)

            if let a = run.approval {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.shield").foregroundColor(amber)
                        Text("Permission required").font(.system(size: 13, weight: .semibold)).foregroundColor(Color(Brand.frost))
                    }
                    Text(a.summary).font(.system(size: 12.5)).foregroundColor(muted).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("Deny") { run.resolveApproval(false) }.buttonStyle(PillButton(primary: false)).frame(maxWidth: .infinity)
                        Button("Approve once") { run.resolveApproval(true) }.buttonStyle(PillButton(primary: true)).frame(maxWidth: .infinity)
                    }
                    HStack(spacing: 14) {
                        Button("Allow for this task") { run.resolveApproval(true, scope: .task) }
                        if a.canAlways { Button("Always allow this") { run.resolveApproval(true, scope: .always) } }
                    }
                    .buttonStyle(.plain).font(.system(size: 11.5)).foregroundColor(Color(Brand.glacier))
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(carbon).overlay(RoundedRectangle(cornerRadius: 12).stroke(amber.opacity(0.5))))
                .padding(12)
            }

            Rectangle().fill(border).frame(height: 1)
            HStack {
                Text(run.running ? "Esc, or touching the mouse, stops it" : "Finished").font(.system(size: 11)).foregroundColor(Color(Brand.slate))
                Spacer()
                if !run.running, run.journal.contains(where: \.undoable) {
                    Button { Task { await run.undoAll() } } label: {
                        HStack(spacing: 6) { Image(systemName: "arrow.uturn.backward"); Text(run.undoing ? "Undoing…" : "Undo") }
                            .font(.system(size: 12, weight: .semibold)).foregroundColor(Color(Brand.glacier))
                            .padding(.horizontal, 12).frame(height: 28).background(Capsule().fill(Color(Brand.periwinkle).opacity(0.14)))
                    }.buttonStyle(.plain).disabled(run.undoing)
                }
                if run.running {
                    Button { run.stop(reason: "Stopped.") } label: {
                        HStack(spacing: 6) { RoundedRectangle(cornerRadius: 2).stroke(red, lineWidth: 2).frame(width: 9, height: 9); Text("Stop") }
                            .font(.system(size: 12, weight: .semibold)).foregroundColor(red)
                            .padding(.horizontal, 12).frame(height: 28).background(Capsule().fill(red.opacity(0.14)))
                    }.buttonStyle(.plain)
                }
            }
            .padding(12)
        }
        .frame(width: 380, height: 440)
        .background(RoundedRectangle(cornerRadius: 16).fill(graphite))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(border))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .preferredColorScheme(.dark)
    }

    private var statusChip: some View {
        let (text, color): (String, Color) = run.approval != nil ? ("Waiting for you", amber) : run.running ? ("Working", Color(Brand.periwinkle)) : ("Done", green)
        return HStack(spacing: 5) { Circle().fill(color).frame(width: 6, height: 6); Text(text) }
            .font(.system(size: 11, weight: .medium)).foregroundColor(color)
            .padding(.horizontal, 8).frame(height: 20).background(Capsule().fill(color.opacity(0.14)))
    }

    @ViewBuilder private func icon(_ s: AgentRunner.Step.Status) -> some View {
        switch s {
        case .running: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundColor(green)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundColor(red)
        case .denied: Image(systemName: "nosign").foregroundColor(muted)
        case .waiting: Image(systemName: "exclamationmark.shield").foregroundColor(amber)
        }
    }
}
