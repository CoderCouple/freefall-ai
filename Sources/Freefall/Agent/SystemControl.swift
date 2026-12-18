import AppKit
import ApplicationServices
import FreefallCore

/// Menus, windows and volume: things the agent (and instant commands) do without hunting for
/// pixels. All through Accessibility or in-process scripting, so no extra permissions.
@MainActor
enum SystemControl {
    // MARK: Menus

    /// Chooses a menu bar command in the front app by its titles, matching loosely
    /// ("export as pdf" finds "Export as PDF…"). On a miss, says which items exist.
    static func chooseMenu(_ path: [String]) -> String {
        guard let app = NSWorkspace.shared.frontmostApplication else { return "error: no app in front" }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard var node: AXUIElement = attr(ax, kAXMenuBarAttribute) else { return "error: \(app.localizedName ?? "this app") has no menu bar" }
        for (i, want) in path.enumerated() {
            // Menu bar items and menu items hold their entries inside an AXMenu child.
            var items = children(node)
            if items.count == 1, (attr(items[0], kAXRoleAttribute) as String?) == "AXMenu" { items = children(items[0]) }
            let titled = items.compactMap { el -> (AXUIElement, String)? in
                guard let t: String = attr(el, kAXTitleAttribute), !t.isEmpty else { return nil }
                return (el, t)
            }
            guard let hit = titled.first(where: { norm($0.1) == norm(want) })
                    ?? titled.first(where: { norm($0.1).hasPrefix(norm(want)) || norm($0.1).contains(norm(want)) }) else {
                let names = titled.map(\.1).prefix(30).joined(separator: ", ")
                return "error: no “\(want)” in \(i == 0 ? "the menu bar" : path[i - 1]). Items: \(names)"
            }
            if i == path.count - 1 {
                if (attr(hit.0, kAXEnabledAttribute) as Bool?) == false { return "error: “\(hit.1)” is greyed out right now" }
                return AXUIElementPerformAction(hit.0, kAXPressAction as CFString) == .success
                    ? "chose \(path.dropLast().joined(separator: " › ")) › \(hit.1)" : "error: couldn't choose “\(hit.1)”"
            }
            node = hit.0
        }
        return "error: empty menu path"
    }

    private static func norm(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: Windows

    static func place(_ p: WindowPlace) -> String {
        guard let app = NSWorkspace.shared.frontmostApplication else { return "error: no app in front" }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard let win: AXUIElement = attr(ax, kAXFocusedWindowAttribute) ?? (attr(ax, kAXWindowsAttribute) as [AXUIElement]?)?.first
        else { return "error: \(app.localizedName ?? "the app") has no window" }
        let name = app.localizedName ?? "the window"
        if p == .minimize {
            AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            return "minimized \(name)"
        }
        // The screen the window is on; AX uses top-left global coordinates, AppKit bottom-left.
        let current = frame(of: win) ?? .zero
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let screen = NSScreen.screens.first { s in
            let f = s.frame
            return CGRect(x: f.minX, y: primaryH - f.maxY, width: f.width, height: f.height).contains(CGPoint(x: current.midX, y: current.midY))
        } ?? NSScreen.main ?? NSScreen.screens[0]
        let v = screen.visibleFrame
        let area = CGRect(x: v.minX, y: primaryH - v.maxY, width: v.width, height: v.height)
        let w = area.width / 2, h = area.height / 2
        let target: CGRect
        switch p {
        case .left: target = CGRect(x: area.minX, y: area.minY, width: w, height: area.height)
        case .right: target = CGRect(x: area.midX, y: area.minY, width: w, height: area.height)
        case .top: target = CGRect(x: area.minX, y: area.minY, width: area.width, height: h)
        case .bottom: target = CGRect(x: area.minX, y: area.midY, width: area.width, height: h)
        case .topLeft: target = CGRect(x: area.minX, y: area.minY, width: w, height: h)
        case .topRight: target = CGRect(x: area.midX, y: area.minY, width: w, height: h)
        case .bottomLeft: target = CGRect(x: area.minX, y: area.midY, width: w, height: h)
        case .bottomRight: target = CGRect(x: area.midX, y: area.midY, width: w, height: h)
        case .maximize: target = area
        case .center:
            let size = CGSize(width: min(current.width, area.width), height: min(current.height, area.height))
            target = CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        case .minimize: return ""
        }
        // Position, size, then position again: some apps clamp the size against the old position.
        setFrame(win, target)
        return "moved \(name) to the \(p.rawValue.replacingOccurrences(of: "_", with: " "))"
    }

    private static func setFrame(_ win: AXUIElement, _ r: CGRect) {
        var origin = r.origin, size = r.size
        for _ in 0..<2 {
            if let pv = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, pv) }
            if let sv = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sv) }
        }
    }

    private static func frame(of el: AXUIElement) -> CGRect? {
        guard let pv: AXValue = attr(el, kAXPositionAttribute), let sv: AXValue = attr(el, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv, .cgPoint, &p); AXValueGetValue(sv, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    // MARK: Volume

    /// Standard Additions run inside our own process, so this needs no Automation permission.
    static func volume(_ v: VolumeChange) -> String {
        let script: String
        switch v {
        case .up: script = "set volume output volume ((output volume of (get volume settings)) + 12) without output muted"
        case .down: script = "set volume output volume ((output volume of (get volume settings)) - 12)"
        case .mute: script = "set volume with output muted"
        case .unmute: script = "set volume without output muted"
        case .set(let n): script = "set volume output volume \(n) without output muted"
        }
        var err: NSDictionary?
        NSAppleScript(source: script + "\nreturn output volume of (get volume settings)")?.executeAndReturnError(&err)
        if let err { return "error: \(err[NSAppleScript.errorMessage] ?? "couldn't change the volume")" }
        let now = NSAppleScript(source: "output volume of (get volume settings)")?.executeAndReturnError(nil).int32Value ?? 0
        return v == .mute ? "muted" : "volume is \(now)%"
    }

    // MARK: AX helpers

    private static func children(_ el: AXUIElement) -> [AXUIElement] { attr(el, kAXChildrenAttribute) ?? [] }

    private static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success, let v else { return nil }
        return v as? T
    }
}
