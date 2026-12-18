import Foundation

/// Requests simple enough to do locally, instantly, with no model call and no screenshot:
/// opening an app or a website. Anything else goes to the model.
public enum QuickCommand: Equatable, Sendable {
    case openApp(String)
    case openURL(URL)

    public static func match(_ raw: String) -> QuickCommand? {
        // Speech adds punctuation and capitals: "Open Safari."
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,")))
        var lower = trimmed.lowercased()
        var s = trimmed
        // "Can you open Chrome?" is a request, not a question.
        for polite in ["hey octopod ", "octopod ", "can you ", "could you ", "would you ", "will you ", "please ", "go ahead and "] where lower.hasPrefix(polite) {
            s = String(s.dropFirst(polite.count)); lower = s.lowercased()
        }
        var rest: Substring?
        for verb in ["please open ", "open up ", "open ", "launch ", "start ", "switch to ", "go to ", "visit ", "navigate to "] where lower.hasPrefix(verb) {
            rest = s.dropFirst(verb.count)
            break
        }
        guard let target = rest.map({ $0.trimmingCharacters(in: .whitespaces) }), !target.isEmpty else { return nil }

        // A website: keep the original case, paths are case-sensitive.
        let t = target.lowercased()
        if t.hasPrefix("http://") || t.hasPrefix("https://"), let u = URL(string: target) { return .openURL(u) }
        let tlds = [".com", ".org", ".net", ".io", ".dev", ".ai", ".app", ".co", ".in", ".edu", ".gov", ".me"]
        if !target.contains(" "), tlds.contains(where: { t.hasSuffix($0) || t.contains($0 + "/") }),
           let u = URL(string: "https://" + target) { return .openURL(u) }

        // An app: short names only, so "open the settings for notifications" still goes to the model.
        let name = target.replacingOccurrences(of: "^(the|my) ", with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: " (app|application|browser)( for me)?$", with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: " for me$", with: "", options: [.regularExpression, .caseInsensitive])
        guard name.split(separator: " ").count <= 3, !lower.contains(" and ") else { return nil }
        return .openApp(name)
    }
}
