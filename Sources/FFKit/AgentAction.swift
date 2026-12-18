import Foundation

/// One thing the agent can do. Typed, so nothing reaches the executor as a loose dictionary.
public enum AgentAction: Equatable, Sendable {
    case click(Target)
    case doubleClick(Target)
    case rightClick(Target)
    /// Types text, optionally into a target first; `submit` presses Return afterwards.
    case type(text: String, into: Target?, submit: Bool)
    /// A key combination like "cmd+t" or "escape".
    case key(String)
    case scroll(direction: String, at: Target?)
    case openApp(String)
    case openURL(URL)
    case wait(seconds: Double)
    /// A menu bar command by its titles, e.g. ["File", "Export as PDF…"]. Works without seeing the menu.
    case menu([String])
    case window(WindowPlace)
    case volume(VolumeChange)

    public enum Target: Equatable, Sendable {
        case element(String)           // an element id from the screen snapshot ("e12")
        case point(CGPoint)            // screenshot pixels, only when no element fits
    }

    /// What the user sees in the agent panel and approval card.
    public var summary: String {
        func t(_ x: Target?) -> String {
            switch x {
            case .element(let id)?: return id
            case .point(let p)?: return "(\(Int(p.x)), \(Int(p.y)))"
            case nil: return "the focused field"
            }
        }
        switch self {
        case .click(let x): return "Click \(t(x))"
        case .doubleClick(let x): return "Double-click \(t(x))"
        case .rightClick(let x): return "Right-click \(t(x))"
        case .type(let text, let x, let submit):
            return "Type “\(text.prefix(40))\(text.count > 40 ? "…" : "")” into \(t(x))\(submit ? " and press Return" : "")"
        case .key(let k): return "Press \(k)"
        case .scroll(let d, _): return "Scroll \(d)"
        case .openApp(let a): return "Open \(a)"
        case .openURL(let u): return "Open \(u.host ?? u.absoluteString)"
        case .wait(let s): return "Wait \(s) s"
        case .menu(let path): return "Choose " + path.joined(separator: " › ")
        case .window(let p): return p == .maximize ? "Maximize the window" : p == .minimize ? "Minimize the window"
            : "Move the window to the \(p.rawValue.replacingOccurrences(of: "_", with: " "))"
        case .volume(let v): return v.summary
        }
    }

    public var target: Target? {
        switch self {
        case .click(let x), .doubleClick(let x), .rightClick(let x): return x
        case .type(_, let x, _), .scroll(_, let x): return x
        default: return nil
        }
    }

    /// Parses the model's `act` tool input. Returns nil for anything malformed.
    public static func parse(_ input: [String: Any]) -> AgentAction? {
        func target() -> Target? {
            if let e = input["element"] as? String, !e.isEmpty { return .element(e) }
            if let x = (input["x"] as? NSNumber)?.doubleValue, let y = (input["y"] as? NSNumber)?.doubleValue, x >= 0, y >= 0 {
                return .point(CGPoint(x: x, y: y))
            }
            return nil
        }
        switch input["action"] as? String {
        case "click": return target().map { .click($0) }
        case "double_click": return target().map { .doubleClick($0) }
        case "right_click": return target().map { .rightClick($0) }
        case "type":
            guard let text = input["text"] as? String, !text.isEmpty, text.count <= 2000 else { return nil }
            return .type(text: text, into: target(), submit: input["submit"] as? Bool ?? false)
        case "key":
            guard let k = input["keys"] as? String, !k.isEmpty, k.count < 40 else { return nil }
            return .key(k.lowercased().replacingOccurrences(of: " ", with: ""))
        case "scroll":
            let d = (input["direction"] as? String ?? "down").lowercased()
            guard ["up", "down", "left", "right"].contains(d) else { return nil }
            return .scroll(direction: d, at: target())
        case "open_app":
            guard let a = input["app"] as? String, !a.isEmpty else { return nil }
            return .openApp(a)
        case "open_url":
            guard var s = input["url"] as? String, !s.isEmpty else { return nil }
            if s.hasPrefix("/") { s = URL(fileURLWithPath: s).absoluteString }
            if !s.contains("://") { s = "https://" + s }
            guard let u = URL(string: s), ["http", "https", "file"].contains(u.scheme?.lowercased() ?? "") else { return nil }
            // Files open in their own app; never run programs or scripts this way.
            if u.isFileURL {
                // Only documents in the user's own folders: no system files, hidden folders, Library, or programs.
                let parts = u.standardizedFileURL.pathComponents
                let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.pathComponents
                guard parts.count > home.count, Array(parts.prefix(home.count)) == home,
                      !parts.dropFirst(home.count).contains(where: { $0.hasPrefix(".") || $0 == "Library" }),
                      !["app", "command", "sh", "tool", "pkg", "scpt", "workflow", "terminal", "zsh", "py"].contains(u.pathExtension.lowercased())
                else { return nil }
            }
            return .openURL(u)
        case "menu":
            let path = (input["path"] as? String ?? "").components(separatedBy: CharacterSet(charactersIn: ">›/"))
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard (2...5).contains(path.count) else { return nil }
            return .menu(path)
        case "window":
            return WindowPlace.parse(input["position"] as? String ?? "").map { .window($0) }
        case "volume":
            let v = input["level"].map { "\($0)" } ?? ""
            return VolumeChange.parse(v).map { .volume($0) }
        case "wait":
            return .wait(seconds: min(5, max(0.2, (input["seconds"] as? NSNumber)?.doubleValue ?? 1)))
        default: return nil
        }
    }
}
