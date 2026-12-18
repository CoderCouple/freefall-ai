import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FreefallCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let companion = Companion()
    private let island = Island()
    private var agentHotkey: GlobalHotkey?
    private var liveHotkey: GlobalHotkey?
    private var filesHotkey: GlobalHotkey?
    private var session: LiveSession!

    func applicationDidFinishLaunching(_ note: Notification) {
        installEditMenu()
        // Every turn also goes into the searchable history (unless history is off).
        Conversation.shared.onAdd = { mode, request, outcome in
            TranscriptStore.shared.add(mode: mode.rawValue, request: request, outcome: outcome)
        }
        TranscriptStore.shared.prune()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Brand.menuBarIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        island.start()
        // The menu bar icon lights up periwinkle whenever Freefall is active.
        Activity.shared.onChange = { [weak self] state in
            self?.statusItem.button?.image = state == .idle ? Brand.menuBarIcon()
                : Brand.markImage(size: 16, color: state == .error ? NSColor(hex: 0xFBBF24) : Brand.periwinkle, template: false)
        }
        companion.start()
        session = LiveSession(companion: companion)
        session.start()

        // Local neural voice: start the Kokoro server (if installed) and load the model now,
        // so the first reply doesn't wait for it.
        Task { await KokoroServer.shared.startIfInstalled() }
        // Load the local answer model now if it's the chosen one (~20 s the first time).
        if Settings.shared.answerSource == .local {
            Task.detached { await OllamaAssistant(model: Settings.shared.localModel).warmUp() }
        }

        // The command bar: ⌥Space, or ⌃Space when another app owns ⌥Space.
        CommandBar.shared.onAsk = { [weak self] q in self?.session.ask(q) }
        CommandBar.shared.onTalk = { [weak self] in self?.session.startLive() }
        // ⌃⌥V: start or end a Live conversation.
        liveHotkey = GlobalHotkey.register(keyCode: kVK_ANSI_V, modifiers: controlKey | optionKey, id: 3) { [weak self] in
            self?.session.toggleLive()
        }
        CommandBar.shared.onAgent = { task in AgentRunner.shared.start(task) }
        AgentRunner.shared.speak = { [weak self] text in self?.session.say(text) }
        // ⌃⌥A opens the command bar ready for an agent task (Enter still guides; ⌘3 runs the agent).
        agentHotkey = GlobalHotkey.register(keyCode: kVK_ANSI_A, modifiers: controlKey | optionKey, id: 2) { CommandBar.shared.show() }
        // ⌃⌥F: search files by what's in them. The index builds quietly in the background.
        filesHotkey = GlobalHotkey.register(keyCode: kVK_ANSI_F, modifiers: controlKey | optionKey, id: 4) { FileSearchWindow.show() }
        FileIndex.shared.start()
        // Other AI agents ask Octopod before dangerous shell commands (once their hook is on).
        AgentGuard.shared.speak = { [weak self] text in self?.session.say(text) }
        AgentGuard.shared.start()
        ScheduleRunner.shared.say = { [weak self] text in self?.session.say(text) }
        ScheduleRunner.shared.start()
        CommandBar.shared.onOpen = { [weak self] in self?.session.startLooking() }
        if CommandBar.shared.installHotkey() == nil {
            Log.voiceError("Neither ⌥Space nor ⌃Space is free; open the command bar from the menu or tap right ⌥")
        }

        // The floating agent on the desktop: click it to ask.
        AgentOrb.shared.onClick = { CommandBar.shared.show() }
        AgentOrb.shared.start()

        // Paired iPhones can ask and stop; their commands go through the same session.
        PhoneBridge.shared.onAsk = { [weak self] text in self?.session.ask(text) }
        PhoneBridge.shared.onStop = { [weak self] in self?.session.interrupt() }
        Task {
            await PhoneBridge.shared.start()
            if CommandLine.arguments.contains("--pair") { PairWindow.show(copyLink: true) }
            if let i = CommandLine.arguments.firstIndex(of: "--agent"), i + 1 < CommandLine.arguments.count {
                try? await Task.sleep(nanoseconds: 3_000_000_000)   // time to bring the target app forward
                AgentRunner.shared.start(CommandLine.arguments[i + 1])
            }
            if CommandLine.arguments.contains("--demo-states") {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self.session.demoStates()
            }
            if CommandLine.arguments.contains("--demo-guide") {
                try? await Task.sleep(nanoseconds: 2_500_000_000)   // let the orb appear first
                self.session.demoGuide()
            }
        }

        // The guide asks for each permission with an explanation, instead of a burst of system prompts.
        if Onboarding.isNeeded { Onboarding.show() }
    }

    /// A menu bar app has no visible main menu, but ⌘C/⌘V/⌘A/⌘Z in text fields are routed
    /// through the main menu's key equivalents. Without this, pasting the API key does nothing.
    private func installEditMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(withTitle: "Quit Octopod AI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    /// Opening Freefall again (Finder, Spotlight, Launchpad) while it runs shows Settings —
    /// the way back in when the menu bar icon is hidden behind the notch.
    func applicationWillTerminate(_ notification: Notification) {
        KokoroServer.shared.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if Onboarding.isNeeded { Onboarding.show() } else { SettingsWindow.show() }
        return false
    }

    // Rebuilt each time so permission status is current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let hint = NSMenuItem(title: "Hold right ⌥ or say “Octo” to talk · \(CommandBar.shared.shortcutLabel) to type", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(item("Ask Octopod…  \(CommandBar.shared.shortcutLabel)", #selector(typeQuestion)))
        menu.addItem(item(session.live ? "End Live Conversation  ⌃⌥V" : "Start Live Conversation  ⌃⌥V", #selector(toggleLive)))
        menu.addItem(item("Run Agent…  ⌃⌥A", #selector(typeQuestion)))
        let suggestions = Memory.shared.pending.count
        if suggestions > 0 {
            menu.addItem(item("Memory: \(suggestions) suggestion\(suggestions == 1 ? "" : "s") to review…", #selector(openSettings)))
        }
        let n = Conversation.shared.recent().count
        menu.addItem(item(n == 0 ? "New Conversation" : "New Conversation (forget \(n) turn\(n == 1 ? "" : "s"))", #selector(newConversation)))
        menu.addItem(.separator())
        for missing in Permissions.missing() {
            menu.addItem(item("⚠︎ Allow \(missing.name)…", #selector(openGuide)))
        }
        menu.addItem(item(PhoneBridge.shared.connected.isEmpty ? "Pair iPhone…" : "iPhone connected · Pair another…", #selector(pairPhone)))
        let orbItem = item("Show Floating Agent", #selector(toggleOrb))
        orbItem.state = AgentOrb.shared.enabled ? .on : .off
        menu.addItem(orbItem)
        let wakeItem = item("Listen for “Octo”", #selector(toggleWake))
        wakeItem.state = Settings.shared.wakeWord ? .on : .off
        if Settings.shared.wakeWord, let problem = session.wake.problem { wakeItem.toolTip = problem; wakeItem.title = "Listen for “Octo” (unavailable)" }
        menu.addItem(wakeItem)
        menu.addItem(item("Search Files…  ⌃⌥F", #selector(openFiles)))
        let jobs = Scheduler.shared.all.filter(\.enabled).count
        menu.addItem(item(jobs == 0 ? "Routines…" : "Routines (\(jobs) scheduled)…", #selector(openRoutines)))
        let guarded = AgentGuard.shared.installed.map(\.name).sorted()
        menu.addItem(item(guarded.isEmpty ? "Agent Guard…" : "Agent Guard: \(guarded.joined(separator: ", "))…", #selector(openGuard)))
        menu.addItem(item("Search History…", #selector(openHistory)))
        menu.addItem(item("Setup Guide…", #selector(openGuide)))
        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(item("Quit Octopod AI", #selector(NSApplication.terminate(_:)), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "", represented: Any? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = action == #selector(NSApplication.terminate(_:)) ? NSApp : self
        i.representedObject = represented
        return i
    }

    @objc private func typeQuestion() { session.openPrompt() }
    @objc private func openSettings() { SettingsWindow.show() }
    @objc private func openGuide() { Onboarding.show() }
    @objc private func pairPhone() { PairWindow.show() }
    @objc private func toggleOrb() { AgentOrb.shared.enabled.toggle() }
    @objc private func toggleLive() { session.toggleLive() }
    @objc private func toggleWake() { Settings.shared.wakeWord.toggle() }
    @objc private func openFiles() { FileSearchWindow.show() }
    @objc private func openGuard() { GuardWindow.show() }
    @objc private func openRoutines() { RoutinesWindow.show() }
    @objc private func newConversation() { Conversation.shared.clear() }
    @objc private func openHistory() { HistoryWindow.show() }
    @objc private func openPermission(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) }
    }
}

enum Permissions {
    struct Missing { let name: String; let settingsURL: URL }

    static func missing() -> [Missing] {
        var out: [Missing] = []
        if !AXIsProcessTrusted() {
            out.append(Missing(name: "Accessibility", settingsURL: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!))
        }
        if !CGPreflightScreenCaptureAccess() {
            out.append(Missing(name: "Screen Recording", settingsURL: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!))
        }
        return out
    }

    static func requestMissing() {
        if !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        }
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    }
}
