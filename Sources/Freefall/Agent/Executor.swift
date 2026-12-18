import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FreefallCore

/// Performs one AgentAction. Buttons are pressed through Accessibility when possible (exact and
/// immune to layout shifts); otherwise real mouse and keyboard events, each tagged so the
/// override monitor can tell Freefall's input from the user's.
@MainActor
enum Executor {
    /// Marks events Freefall posts itself.
    static let tag: Int64 = 0x4652_4545   // "FREE"

    struct Resolved {
        let point: CGPoint                 // global top-left coordinates
        let element: ScreenElement?
        let handle: AXUIElement?
    }

    static func resolve(_ t: AgentAction.Target?, on screen: ScreenContext) -> Resolved? {
        switch t {
        case .element(let id)?:
            guard let e = screen.element(id) else { return nil }
            return Resolved(point: CGPoint(x: e.frame.midX, y: e.frame.midY), element: e, handle: ElementHandles.handle(id))
        case .point(let p)?:
            guard p.x <= screen.imageSize.width, p.y <= screen.imageSize.height else { return nil }
            return Resolved(point: screen.imageToScreen(p), element: nil, handle: nil)
        case nil:
            return nil
        }
    }

    /// Returns a one-line result for the model, starting with "error:" on failure.
    static func perform(_ action: AgentAction, on screen: ScreenContext) async -> String {
        switch action {
        case .click(let t), .doubleClick(let t), .rightClick(let t):
            guard let r = resolve(t, on: screen) else { return "error: unknown target — use an element id from the latest list" }
            if case .click = action, let h = r.handle, AXUIElementPerformAction(h, kAXPressAction as CFString) == .success {
                return "pressed \(r.element.map { "\($0.role) “\($0.label)”" } ?? "element")"
            }
            let button: CGMouseButton = { if case .rightClick = action { return .right }; return .left }()
            let count: Int = { if case .doubleClick = action { return 2 }; return 1 }()
            click(at: r.point, button: button, count: count)
            return "\(count == 2 ? "double-" : button == .right ? "right-" : "")clicked at \(Int(r.point.x)),\(Int(r.point.y))"

        case .type(let text, let t, let submit):
            if let t {
                guard let r = resolve(t, on: screen) else { return "error: unknown target for typing" }
                if r.element?.secure == true { return "error: refused — password field" }
                if let h = r.handle, AXUIElementSetAttributeValue(h, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                } else { click(at: r.point) }
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            type(text)
            if submit { press(keyCode: CGKeyCode(kVK_Return), flags: []) }
            return "typed \(text.count) characters\(submit ? " and pressed Return" : "")"

        case .key(let combo):
            guard let (code, flags) = parse(combo) else { return "error: unknown key \(combo)" }
            press(keyCode: code, flags: flags)
            return "pressed \(combo)"

        case .scroll(let dir, let t):
            let at = resolve(t, on: screen)?.point ?? CGPoint(x: screen.displayBounds.midX, y: screen.displayBounds.midY)
            let amount: Int32 = 8
            let (dx, dy): (Int32, Int32) = dir == "up" ? (0, amount) : dir == "down" ? (0, -amount) : dir == "left" ? (amount, 0) : (-amount, 0)
            move(to: at)
            if let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                e.setIntegerValueField(.eventSourceUserData, value: tag)
                e.post(tap: .cghidEventTap)
            }
            return "scrolled \(dir)"

        case .openApp(let name):
            guard let url = AppFinder.find(name) else { return "error: no app called \(name) is installed" }
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return "opened \(url.deletingPathExtension().lastPathComponent)"

        case .openURL(let url):
            NSWorkspace.shared.open(url)
            return "opened \(url.absoluteString)"

        case .wait(let s):
            try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
            return "waited \(s) s"

        case .menu(let path): return SystemControl.chooseMenu(path)
        case .window(let p): return SystemControl.place(p)
        case .volume(let v): return SystemControl.volume(v)
        }
    }

    // MARK: Input

    private static func post(_ e: CGEvent?) {
        guard let e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: tag)
        e.post(tap: .cghidEventTap)
    }

    static func move(to p: CGPoint) {
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
    }

    static func click(at p: CGPoint, button: CGMouseButton = .left, count: Int = 1) {
        move(to: p)
        let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        for i in 1...count {
            let d = CGEvent(mouseEventSource: nil, mouseType: down, mouseCursorPosition: p, mouseButton: button)
            let u = CGEvent(mouseEventSource: nil, mouseType: up, mouseCursorPosition: p, mouseButton: button)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            post(d); post(u)
        }
    }

    static func type(_ text: String) {
        // Unicode in small chunks; works for any language and doesn't depend on the keyboard layout.
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 16, units.count)])
            for keyDown in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: keyDown)
                e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                post(e)
            }
            i += 16
            usleep(4000)
        }
    }

    static func press(keyCode: CGKeyCode, flags: CGEventFlags) {
        for keyDown in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: keyDown)
            e?.flags = flags
            post(e)
        }
    }

    static let keyCodes: [String: Int] = [
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "escape": kVK_Escape, "esc": kVK_Escape,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G,
        "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N,
        "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U,
        "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
        "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, ";": kVK_ANSI_Semicolon, "[": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5,
    ]

    static func parse(_ combo: String) -> (CGKeyCode, CGEventFlags)? {
        var flags: CGEventFlags = []
        var key: String?
        for part in combo.lowercased().split(separator: "+").map(String.init) {
            switch part {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: key = part
            }
        }
        guard let key, let code = keyCodes[key] else { return nil }
        return (CGKeyCode(code), flags)
    }
}
