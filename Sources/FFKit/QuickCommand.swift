import Foundation

/// Requests simple enough to do locally, instantly, with no model call and no screenshot:
/// opening an app or a website. Anything else goes to the model.
public enum QuickCommand: Equatable, Sendable {
    case openApp(String)
    case openURL(URL)
    case window(WindowPlace)
    case volume(VolumeChange)

    public static func match(_ raw: String) -> QuickCommand? {
        // Speech adds punctuation and capitals: "Open Safari."
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,")))
        // "Hey, can you open Chrome?" is a request, not a question.
        let s = String(Intent.stripLead(trimmed))
        let lower = s.lowercased()
        // Windows and sound: "move this window to the left", "maximize", "volume 30", "mute".
        let words = lower.split(separator: " ")
        if words.count <= 8, lower.contains("window") || ["maximize", "minimize", "maximise", "minimise"].contains(where: { lower.hasPrefix($0) }),
           ["move", "put", "snap", "send", "maxim", "minim", "center", "centre", "make", "window"].contains(where: { lower.hasPrefix($0) }),
           let p = WindowPlace.parse(lower) { return .window(p) }
        if words.count <= 6, lower.contains("volume") || ["mute", "unmute", "mute sound", "unmute sound"].contains(lower),
           let v = VolumeChange.parse(lower) { return .volume(v) }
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
