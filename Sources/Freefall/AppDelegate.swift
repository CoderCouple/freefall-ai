import AppKit
import ApplicationServices
import FreefallCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let companion = Companion()
    private var session: LiveSession!

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Brand.menuBarIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        companion.start()
        session = LiveSession(companion: companion)
        session.start()

        Task {
            _ = await Listener.requestPermissions()
            Permissions.requestMissing()
            if Settings.shared.apiKey == nil { SettingsWindow.show() }
        }
    }

    // Rebuilt each time so permission status is current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let hint = NSMenuItem(title: "Hold right ⌥ to talk · tap to type", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
        menu.addItem(item("Type a Question…", #selector(typeQuestion)))
        menu.addItem(.separator())
        for missing in Permissions.missing() {
            menu.addItem(item("⚠︎ Allow \(missing.name)…", #selector(openPermission(_:)), represented: missing.settingsURL))
        }
        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        menu.addItem(.separator())
        menu.addItem(item("Quit Freefall", #selector(NSApplication.terminate(_:)), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "", represented: Any? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = action == #selector(NSApplication.terminate(_:)) ? NSApp : self
        i.representedObject = represented
        return i
    }

    @objc private func typeQuestion() { session.openPrompt() }
    @objc private func openSettings() { SettingsWindow.show() }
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
