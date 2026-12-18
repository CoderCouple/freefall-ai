import Foundation

/// Decides, for every agent action, whether it may run, must be approved by the user, or is
/// refused. Mandatory: there is no setting that turns it off. It classifies by what the
/// action *does* (submit, run, send, pay, delete) and treats label words only as a tripwire.
/// Lessons from the Glide review: terminals, ⌘Return and menu paths must all be checked.
public enum Policy {
    public enum Verdict: Equatable, Sendable {
        case allow
        case ask(String)       // reason shown on the approval card
        case deny(String)
    }

    /// What the executor knows about where the action lands.
    public struct Context: Sendable {
        public var app: String
        public var bundleID: String
        public var targetRole: String?
        public var targetLabel: String?
        public var targetIsSecure: Bool
        public init(app: String, bundleID: String, targetRole: String? = nil, targetLabel: String? = nil, targetIsSecure: Bool = false) {
            self.app = app; self.bundleID = bundleID; self.targetRole = targetRole
            self.targetLabel = targetLabel; self.targetIsSecure = targetIsSecure
        }
    }

    static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
                                         "org.alacritty", "net.kovidgoyal.kitty", "com.github.wez.wezterm", "co.zeit.hyper"]
    static let messaging: Set<String> = ["com.apple.MobileSMS", "com.apple.mail", "com.tinyspeck.slackmacgap", "net.whatsapp.WhatsApp",
                                         "com.hnc.Discord", "ru.keepcoder.Telegram", "com.microsoft.teams2", "org.whispersystems.signal-desktop",
                                         "com.microsoft.Outlook", "com.readdle.smartemail-Mac"]
    static let systemSettings: Set<String> = ["com.apple.systempreferences", "com.apple.Passwords", "com.apple.keychainaccess"]
    static let ownBundle = "ai.freefall.app"

    /// Multilingual words on a button that usually mean "this does something you can't take back".
    static let riskyWords: [String] = [
        "send", "submit", "post", "publish", "tweet", "reply all", "share", "invite",
        "pay", "pay now", "buy", "buy now", "purchase", "checkout", "check out", "place order", "place your order",
        "complete purchase", "subscribe", "donate", "book now", "reserve", "confirm", "transfer",
        "delete", "remove", "erase", "empty trash", "move to trash", "discard", "don't save", "revoke", "deactivate",
        "close account", "uninstall", "reset", "overwrite", "replace", "format", "sign out", "log out",
        "deploy", "merge", "approve", "accept",
        "enviar", "envoyer", "senden", "invia", "eliminar", "borrar", "supprimer", "löschen", "elimina",
        "pagar", "payer", "bezahlen", "comprar", "acheter", "kaufen", "publicar", "publier", "confirmar", "confirmer", "bestätigen",
        "भेजें", "हटाएं", "भुगतान करें", "खरीदें",
    ]

    public static func review(_ action: AgentAction, _ c: Context) -> Verdict {
        // Never drive Freefall itself (it could approve its own requests).
        if c.bundleID == ownBundle { return .deny("Octopod doesn’t operate its own windows") }

        switch action {
        case .type(let text, _, let submit):
            if c.targetIsSecure { return .deny("It won’t type into password fields") }
            if terminals.contains(c.bundleID), submit || text.contains("\n") {
                return .ask("Run “\(text.prefix(80))” in \(c.app)")
            }
            if messaging.contains(c.bundleID), submit || text.contains("\n") {
                return .ask("Send “\(text.prefix(80))” in \(c.app)")
            }
            if submit { return .ask("Type “\(text.prefix(60))” and press Return in \(c.app)") }
            return .allow

        case .key(let combo):
            let k = combo.lowercased()
            let parts = Set(k.split(separator: "+").map(String.init))
            let isReturn = parts.contains("return") || parts.contains("enter")
            if isReturn, parts.contains("cmd") || parts.contains("ctrl") || parts.contains("control") {
                return .ask("Press \(combo) in \(c.app) (usually sends or submits)")
            }
            if isReturn, terminals.contains(c.bundleID) { return .ask("Press Return in \(c.app) (runs the command)") }
            if isReturn, messaging.contains(c.bundleID) { return .ask("Press Return in \(c.app) (may send a message)") }
            if parts.contains("cmd"), parts.contains("delete") || parts.contains("backspace") { return .ask("Press \(combo) (deletes)") }
            if parts == ["cmd", "q"] { return .ask("Quit \(c.app)") }
            return .allow

        case .click(_), .doubleClick(_), .rightClick(_):
            if systemSettings.contains(c.bundleID) { return .ask("Change a setting in \(c.app): “\(c.targetLabel ?? "unlabelled control")”") }
            if let label = c.targetLabel, matchesRisky(label) { return .ask("Click “\(label)” in \(c.app)") }
            return .allow

        case .menu(let path):
            // A menu command is a click on its last item: same tripwire, plus Quit.
            let item = path.last ?? ""
            if systemSettings.contains(c.bundleID) { return .ask("Change a setting in \(c.app): “\(path.joined(separator: " › "))”") }
            if matchesRisky(item) || item.lowercased().hasPrefix("quit") { return .ask("Choose “\(path.joined(separator: " › "))” in \(c.app)") }
            return .allow

        case .openApp, .openURL, .scroll, .wait, .window, .volume:
            return .allow
        }
    }

    /// Whole-word match, ignoring punctuation and case, so "Place your order!" and "Send →" match.
    static func matchesRisky(_ label: String) -> Bool {
        let l = label.lowercased().replacingOccurrences(of: "’", with: "'")
        let words = l.components(separatedBy: CharacterSet.letters.union(.nonBaseCharacters).union(.decimalDigits)
            .union(CharacterSet(charactersIn: "'")).inverted).filter { !$0.isEmpty }
        let padded = " " + words.joined(separator: " ") + " "
        return riskyWords.contains { padded.contains(" " + $0 + " ") }
    }
}
