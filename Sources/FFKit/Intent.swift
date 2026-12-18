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

    public static func classify(_ raw: String) -> Intent {
        var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // "Can you open Chrome?" asks for an action despite the question mark.
        let request = ["can you ", "could you ", "would you ", "will you "].contains(where: { s.hasPrefix($0) })
        if s.hasSuffix("?"), !request { return .guide }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "?.! "))
        // "Show me how to…" is a request for guidance, not action.
        if s.hasPrefix("show me how") || s.hasPrefix("teach me") || s.hasPrefix("walk me through") { return .guide }
        for polite in ["please ", "can you ", "could you ", "would you ", "hey octopod ", "octopod ", "hey freefall ", "freefall ", "go ahead and ", "i want you to ", "i'd like you to "] where s.hasPrefix(polite) {
            s = String(s.dropFirst(polite.count))
        }
        if s.hasSuffix(" for me") || s.contains(" for me ") { return .agent }
        if questionStarts.contains(where: { s.hasPrefix($0 + " ") }) { return .guide }
        if doVerbs.contains(where: { s.hasPrefix($0 + " ") }) { return .agent }
        return .guide
    }
}
