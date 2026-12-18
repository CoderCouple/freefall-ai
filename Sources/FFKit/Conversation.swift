import Foundation

/// One conversation shared by Guide, Live and Agent, so "make it longer" after "write a haiku
/// in TextEdit" knows what "it" is, and Guide can answer "what did you just do?".
/// Short-term only: it resets after 20 idle minutes or on "New Conversation".
public final class Conversation: @unchecked Sendable {
    public static let shared = Conversation()

    public enum Mode: String, Sendable { case guide, live, agent, command }

    public struct Turn: Sendable {
        public let mode: Mode
        public let request: String
        /// What Freefall said, or for the agent what it did and in which app.
        public let outcome: String
        public let at: Date
    }

    public static let idleReset: TimeInterval = 20 * 60
    public static let keep = 10

    private var turns: [Turn] = []
    /// Called after every turn (the app records it in the searchable history).
    public var onAdd: ((Mode, String, String) -> Void)?
    private let lock = NSLock()

    public init() {}

    public func add(_ mode: Mode, request: String, outcome: String, now: Date = Date()) {
        lock.withLock {
            expireIfIdle(now)
            turns.append(Turn(mode: mode, request: request, outcome: String(outcome.prefix(600)), at: now))
            if turns.count > Self.keep { turns.removeFirst(turns.count - Self.keep) }
        }
        onAdd?(mode, request, outcome)
    }

    public func recent(now: Date = Date()) -> [Turn] {
        lock.withLock { expireIfIdle(now); return turns }
    }

    public func clear() { lock.withLock { turns = [] } }

    /// The history as prompt text, oldest first, or nil when there is none.
    public func promptText(now: Date = Date()) -> String? {
        let t = recent(now: now)
        guard !t.isEmpty else { return nil }
        let lines = t.map { turn -> String in
            switch turn.mode {
            case .agent: return "User asked you to: \(turn.request)\nYou did: \(turn.outcome)"
            case .command: return "User: \(turn.request)\nYou: \(turn.outcome)"
            default: return "User: \(turn.request)\nFreefall: \(turn.outcome)"
            }
        }
        return "Earlier in this conversation (oldest first). Use it to understand references like \"it\", \"that\" or \"again\":\n"
            + lines.joined(separator: "\n")
    }

    private func expireIfIdle(_ now: Date) {
        if let last = turns.last, now.timeIntervalSince(last.at) > Self.idleReset { turns = [] }
    }
}
