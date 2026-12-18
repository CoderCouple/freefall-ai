import AppKit
import FreefallCore
import Network
import SwiftUI

/// Watches other AI agents on this Mac. Claude Code and Cursor run a small hook before every
/// shell command; the hook asks Octopod over localhost. Safe commands pass at once. Dangerous
/// ones (deleting, force-pushing, erasing, running as admin…) wait for the user: a card, a
/// sound and a spoken line, answerable here or on the paired iPhone. No answer in two minutes
/// blocks the command. If Octopod isn't running, the hook steps aside and the agent carries on.
@MainActor
final class AgentGuard: ObservableObject {
    static let shared = AgentGuard()
    static let port: UInt16 = 8724

    enum Agent: String, CaseIterable, Identifiable {
        case claude, cursor
        var id: String { rawValue }
        var name: String { self == .claude ? "Claude Code" : "Cursor" }
        var configPath: URL {
            let home = FileManager.default.homeDirectoryForCurrentUser
            return self == .claude ? home.appendingPathComponent(".claude/settings.json") : home.appendingPathComponent(".cursor/hooks.json")
        }
    }

    struct Request: Identifiable {
        let id = UUID().uuidString
        let agent: String
        let command: String
        let folder: String
        let finding: CommandRisk.Finding
        let at = Date()
    }

    struct LogEntry: Identifiable {
        let id = UUID()
        let request: Request
        let decision: String          // "allowed", "blocked", "blocked (no answer)"
    }

    @Published private(set) var pending: [Request] = []
    @Published private(set) var log: [LogEntry] = []
    @Published private(set) var installed: Set<Agent> = []
    var speak: ((String) -> Void)?

    private var listener: NWListener?
    private var waiters: [String: (Bool) -> Void] = [:]
    private let token: String
    static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Freefall")
    static var script: URL { dir.appendingPathComponent("bin/octopod-guard") }

    private init() {
        // A shared secret in a file only this user can read, so other local programs can't
        // pose as the hook (or flood the user with fake alerts).
        let tokenFile = Self.dir.appendingPathComponent("guard-token")
        if let t = try? String(contentsOf: tokenFile, encoding: .utf8), t.count >= 32 { token = t }
        else {
            token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
            try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: tokenFile.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        }
        installed = Set(Agent.allCases.filter(isInstalled))
    }

    // MARK: Server

    func start() {
        writeScript()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .main)
            Task { @MainActor in self?.receive(conn, buffer: Data()) }
        }
        l.start(queue: .main)
        listener = l
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                var buf = buffer
                if let data { buf.append(data) }
                if let req = Self.parseHTTP(buf) { self.handle(req, conn) }
                else if done || error != nil || buf.count > 2_000_000 { conn.cancel() }
                else { self.receive(conn, buffer: buf) }
            }
        }
    }

    /// Returns headers and body once the whole request has arrived.
    nonisolated static func parseHTTP(_ d: Data) -> (headers: [String: String], body: Data)? {
        guard let sep = d.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: d[..<sep.lowerBound], as: UTF8.self)
        var headers: [String: String] = [:]
        for line in head.split(separator: "\r\n").dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 { headers[kv[0].lowercased()] = kv[1].trimmingCharacters(in: .whitespaces) }
        }
        let body = d[sep.upperBound...]
        guard body.count >= Int(headers["content-length"] ?? "0") ?? 0 else { return nil }
        return (headers, Data(body))
    }

    private func handle(_ req: (headers: [String: String], body: Data), _ conn: NWConnection) {
        func reply(_ body: String) {
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
        }
        guard req.headers["x-octopod-token"] == token else { reply(""); return }
        let agent = req.headers["x-agent"] ?? "an AI agent"
        let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
        // Claude Code: {tool_name, tool_input: {command}, cwd}. Cursor: {command, cwd}.
        let command = ((obj["tool_input"] as? [String: Any])?["command"] as? String) ?? (obj["command"] as? String) ?? ""
        let folder = (obj["cwd"] as? String) ?? ""
        guard !command.isEmpty, let finding = CommandRisk.check(command) else { reply(Self.allow(agent)); return }

        let r = Request(agent: Agent(rawValue: agent)?.name ?? agent, command: command, folder: folder, finding: finding)
        ask(r) { ok in reply(ok ? Self.allow(agent) : Self.deny(agent, r)) }
    }

    /// Allow means "no objection": the agent's own permission prompts still apply.
    nonisolated static func allow(_ agent: String) -> String { agent == "cursor" ? #"{"permission":"allow"}"# : "" }

    nonisolated static func deny(_ agent: String, _ r: Request) -> String {
        let why = "Octopod blocked this: it \(r.finding.what), and the user said no. Don't try another way to do the same thing; ask the user."
        let obj: [String: Any] = agent == "cursor"
            ? ["permission": "deny", "userMessage": "Blocked by Octopod", "agentMessage": why]
            : ["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": why]]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data(), as: UTF8.self)
    }

    // MARK: Asking the user

    private func ask(_ r: Request, _ done: @escaping (Bool) -> Void) {
        pending.append(r)
        waiters[r.id] = done
        GuardPanel.show()
        NSSound(named: "Sosumi")?.play()
        Activity.shared.set(.approval, "\(r.agent) wants to run a command that \(r.finding.what)")
        speak?("Heads up. \(r.agent) wants to run a command that \(r.finding.what). Allow it?")
        PhoneBridge.shared.requestApproval(id: r.id, summary: "\(r.agent): \(r.finding.what)", details: r.command, expires: Date().addingTimeInterval(120))
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000_000)
            self?.resolve(id: r.id, allow: false, timedOut: true)
        }
    }

    func resolve(id: String, allow: Bool, timedOut: Bool = false) {
        guard let done = waiters.removeValue(forKey: id), let i = pending.firstIndex(where: { $0.id == id }) else { return }
        let r = pending.remove(at: i)
        PhoneBridge.shared.withdraw(approvalID: id)
        log.insert(LogEntry(request: r, decision: allow ? "allowed" : timedOut ? "blocked (no answer)" : "blocked"), at: 0)
        if log.count > 100 { log.removeLast() }
        done(allow)
        if pending.isEmpty { GuardPanel.hide(); Activity.shared.settle(after: 0.5) }
    }

    // MARK: Hooks

    /// The hook: sends what the agent is about to run to Octopod and prints the answer. If
    /// Octopod isn't running, it prints nothing, which lets the agent continue as usual.
    private func writeScript() {
        let s = """
        #!/bin/bash
        # Octopod AI guard hook: asks Octopod before another AI agent runs a dangerous command.
        TOKEN=$(cat "$HOME/Library/Application Support/Freefall/guard-token" 2>/dev/null) || exit 0
        INPUT=$(cat)
        curl -s -m 130 -H "x-octopod-token: $TOKEN" -H "x-agent: $1" -H "content-type: application/json" \\
             --data-binary "$INPUT" http://127.0.0.1:\(Self.port)/guard 2>/dev/null
        exit 0
        """
        try? FileManager.default.createDirectory(at: Self.script.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: Self.script.path, contents: Data(s.utf8), attributes: [.posixPermissions: 0o755])
    }

    private func hookCommand(_ a: Agent) -> String { "\"\(Self.script.path)\" \(a.rawValue)" }

    func isInstalled(_ a: Agent) -> Bool {
        guard let d = try? Data(contentsOf: a.configPath) else { return false }
        return String(decoding: d, as: UTF8.self).contains("octopod-guard")
    }

    /// Adds the hook to the agent's config, keeping everything else and a backup of the original.
    func install(_ a: Agent) -> String? {
        let url = a.configPath
        var obj: [String: Any] = [:]
        if let d = try? Data(contentsOf: url) {
            guard let parsed = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
                return "\(url.path) isn't valid JSON, so I left it alone."
            }
            obj = parsed
            try? d.write(to: url.appendingPathExtension("octopod-backup"))
        }
        var hooks = obj["hooks"] as? [String: Any] ?? [:]
        switch a {
        case .claude:
            var list = hooks["PreToolUse"] as? [[String: Any]] ?? []
            list.removeAll { "\($0)".contains("octopod-guard") }
            list.append(["matcher": "Bash", "hooks": [["type": "command", "command": hookCommand(a), "timeout": 150]]])
            hooks["PreToolUse"] = list
        case .cursor:
            obj["version"] = obj["version"] ?? 1
            var list = hooks["beforeShellExecution"] as? [[String: Any]] ?? []
            list.removeAll { "\($0)".contains("octopod-guard") }
            list.append(["command": hookCommand(a)])
            hooks["beforeShellExecution"] = list
        }
        obj["hooks"] = hooks
        return save(obj, to: url, a)
    }

    func uninstall(_ a: Agent) -> String? {
        let url = a.configPath
        guard let d = try? Data(contentsOf: url), var obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { installed.remove(a); return nil }
        var hooks = obj["hooks"] as? [String: Any] ?? [:]
        let key = a == .claude ? "PreToolUse" : "beforeShellExecution"
        var list = hooks[key] as? [[String: Any]] ?? []
        list.removeAll { "\($0)".contains("octopod-guard") }
        hooks[key] = list.isEmpty ? nil : list
        obj["hooks"] = hooks.isEmpty ? nil : hooks
        return save(obj, to: url, a)
    }

    private func save(_ obj: [String: Any], to url: URL, _ a: Agent) -> String? {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: url, options: .atomic)
            installed = Set(Agent.allCases.filter(isInstalled))
            return nil
        } catch { return "Couldn't update \(url.path): \(error.localizedDescription)" }
    }
}

// MARK: - The alert card

enum GuardPanel {
    @MainActor private static var panel: NSPanel?

    @MainActor static func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 230), styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView, .hudWindow, .utilityWindow],
                            backing: .buffered, defer: false)
            p.titlebarAppearsTransparent = true
            p.titleVisibility = .hidden
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView: GuardCard(guard_: AgentGuard.shared))
            panel = p
        }
        if let p = panel, let s = NSScreen.main {
            p.setFrameOrigin(NSPoint(x: s.visibleFrame.maxX - p.frame.width - 16, y: s.visibleFrame.maxY - p.frame.height - 16))
            p.orderFrontRegardless()
        }
    }

    @MainActor static func hide() { panel?.orderOut(nil) }
}

struct GuardCard: View {
    @ObservedObject var guard_: AgentGuard
    var body: some View {
        if let r = guard_.pending.first {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.shield.fill").foregroundColor(.white)
                    Text("\(r.agent) wants to run a command").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                    Spacer()
                    if guard_.pending.count > 1 { Text("+\(guard_.pending.count - 1) more").font(.system(size: 11)).foregroundColor(Color(Brand.slate)) }
                }
                Text("It \(r.finding.what).").font(.system(size: 12)).foregroundColor(Color(Brand.frost))
                ScrollView {
                    Text(r.command).font(.system(size: 11, design: .monospaced)).foregroundColor(.white).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 70).padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.07)))
                if !r.folder.isEmpty {
                    Text("in \(r.folder.replacingOccurrences(of: NSHomeDirectory(), with: "~"))").font(.system(size: 10)).foregroundColor(Color(Brand.slate)).lineLimit(1).truncationMode(.middle)
                }
                HStack {
                    Spacer()
                    Button("Block") { guard_.resolve(id: r.id, allow: false) }.keyboardShortcut(.cancelAction)
                    Button("Allow") { guard_.resolve(id: r.id, allow: true) }
                }
            }
            .padding(16)
            .frame(width: 420)
            .background(Color(Brand.obsidian))
            .preferredColorScheme(.dark)
        } else {
            Color.clear.frame(width: 1, height: 1)
        }
    }
}

// MARK: - Settings window

enum GuardWindow {
    @MainActor private static var window: NSWindow?
    @MainActor static func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520), styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Agent Guard"
            w.titlebarAppearsTransparent = true
            w.backgroundColor = Brand.obsidian
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: GuardSettingsView(guard_: AgentGuard.shared))
            window = w
        }
        window?.showInFront()
    }
}

struct GuardSettingsView: View {
    @ObservedObject var guard_: AgentGuard
    @State private var problem: String?
    private let muted = Color(NSColor(hex: 0x9CA3AF))

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Agent Guard").font(.system(size: 20, weight: .semibold)).foregroundColor(Color(Brand.frost)).padding(.top, 18)
            Text("When another AI agent tries to delete files, force-push, erase a disk or run something as administrator, Octopod stops it and asks you first. Everything else runs as usual.")
                .font(.system(size: 12)).foregroundColor(muted).fixedSize(horizontal: false, vertical: true)
            ForEach(AgentGuard.Agent.allCases) { a in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(a.name).font(.system(size: 13, weight: .medium)).foregroundColor(Color(Brand.frost))
                        Text(a.configPath.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(.system(size: 10, design: .monospaced)).foregroundColor(Color(Brand.slate))
                    }
                    Spacer()
                    Toggle("", isOn: Binding(get: { guard_.installed.contains(a) },
                                             set: { on in problem = on ? guard_.install(a) : guard_.uninstall(a) }))
                        .toggleStyle(.switch).labelsHidden()
                }
                .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(Color(NSColor(hex: 0x13151A))))
            }
            if let problem { Text(problem).font(.system(size: 11)).foregroundColor(.white) }
            Text("Restart the agent after turning protection on. Your original config is kept next to it as .octopod-backup.")
                .font(.system(size: 11)).foregroundColor(Color(Brand.slate))
            Text("Recent").font(.system(size: 13, weight: .semibold)).foregroundColor(Color(Brand.frost))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(guard_.log) { e in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(e.decision.uppercased()) · \(e.request.agent) · \(e.request.at.formatted(date: .omitted, time: .shortened))")
                                .font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(muted)
                            Text(e.request.command).font(.system(size: 11, design: .monospaced)).foregroundColor(Color(Brand.frost)).lineLimit(2)
                        }
                    }
                    if guard_.log.isEmpty { Text("Nothing stopped yet.").font(.system(size: 11)).foregroundColor(Color(Brand.slate)) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 22).padding(.bottom, 16)
        .frame(minWidth: 480, minHeight: 440)
        .background(Color(Brand.obsidian))
        .preferredColorScheme(.dark)
    }
}
