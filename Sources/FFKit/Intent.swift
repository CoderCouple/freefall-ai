import Foundation

/// Decides whether something the user said is a question (Guide: show me) or a request to act
/// (Agent: do it for me). Questions stay in Guide, which can't touch anything.
public enum Intent: Equatable, Sendable {
    case guide, agent

    static let doVerbs = [
        "open", "launch", "start", "create", "make", "write", "type", "compose", "draft", "send", "reply", "email",
        "search", "look up", "find", "play", "pause", "add", "set", "turn on", "turn off", "enable", "disable",
        "close", "quit", "new", "save", "rename", "move", "copy", "paste", "fill", "sign up", "go to", "navigate",
        "schedule", "book", "remind", "click", "select", "scroll", "show me how to", "do",
    ]
    static let questionStarts = ["how", "where", "what", "why", "which", "who", "when", "can you explain", "explain",
                                 "is", "are", "does", "do i", "should", "could you tell", "tell me", "show me", "help me understand"]

    /// Drops greetings, fillers and politeness from the front: "Hey, can you open Chrome" → "open Chrome".
    /// Speech puts commas after them, so punctuation between words is skipped too.
    public static func stripLead(_ raw: String) -> Substring {
        let lead: Set<String> = ["hey", "hi", "hello", "ok", "okay", "so", "um", "uh", "yo", "alright", "right", "now",
                                 "octopod", "octo", "freefall", "please", "can", "could", "would", "will", "you", "and",
                                 "just", "kindly"]
        let phrases = ["go ahead and ", "i want you to ", "i'd like you to ", "i need you to "]
        var s = Substring(raw)
        while true {
            s = s.drop(while: { $0 == " " || $0 == "," || $0 == "." || $0 == "!" })
            if let p = phrases.first(where: { s.lowercased().hasPrefix($0) }) { s = s.dropFirst(p.count); continue }
            let word = s.prefix(while: { $0.isLetter || $0 == "'" })
            guard !word.isEmpty, lead.contains(word.lowercased()),
                  s.dropFirst(word.count).first.map({ $0 == " " || $0 == "," }) ?? false else { return s }
            s = s.dropFirst(word.count)
        }
    }

    public static func classify(_ raw: String) -> Intent {
        var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // "Can you open Chrome?" asks for an action despite the question mark.
        let request = ["can you ", "could you ", "would you ", "will you "].contains(where: { s.contains($0) })
            && doVerbs.contains(where: { stripLead(s).lowercased().hasPrefix($0 + " ") })
        if s.hasSuffix("?"), !request { return .guide }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "?.! "))
        // "Show me how to…" is a request for guidance, not action.
        if s.hasPrefix("show me how") || s.hasPrefix("teach me") || s.hasPrefix("walk me through") { return .guide }
        s = String(stripLead(s))
        if s.hasSuffix(" for me") || s.contains(" for me ") { return .agent }
        if questionStarts.contains(where: { s.hasPrefix($0 + " ") }) { return .guide }
        if doVerbs.contains(where: { s.hasPrefix($0 + " ") }) { return .agent }
        return .guide
    }
}
