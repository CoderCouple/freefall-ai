import Foundation

/// A phone command after the Mac has validated it. This is all the Mac app ever sees from the
/// phone; raw `PhoneMessage`s never leave the bridge.
public enum BridgeCommand: Equatable, Sendable {
    /// Cancel the current turn. Always allowed.
    case stop
    /// A question. Sanitised here; the app must still run it through the normal session and
    /// safety pipeline exactly like a typed question.
    case ask(String)
    /// Approval for a pending request that the Mac itself sent, before its expiry. One use.
    case approveOnce(id: String)
    case deny(id: String)
    /// The phone wants a screen thumbnail. The app decides whether to capture one.
    case requestThumbnail
}

/// Validates untrusted phone input. Pure state, so it is unit-tested directly.
public struct CommandGate: Sendable {
    public static let maxAskLength = 2_000
    /// Live view: the phone asks for each frame, at most about 7 a second.
    public static let thumbnailInterval: TimeInterval = 0.14

    private var pending: [String: Date] = [:]
    private var lastThumbnailRequest: Date?

    public init() {}

    /// Called for every approval request the Mac sends.
    public mutating func register(_ request: ApprovalRequest) {
        pending[request.id] = request.expires
    }

    /// The Mac resolved or withdrew the request (e.g. approved on the Mac, or timed out).
    public mutating func withdraw(id: String) {
        pending[id] = nil
    }

    public var pendingIDs: Set<String> { Set(pending.keys) }

    /// Returns the command to hand to the app, or nil to drop it.
    public mutating func admit(_ message: PhoneMessage, now: Date = Date()) -> BridgeCommand? {
        pending = pending.filter { $0.value > now }
        switch message {
        case .stop:
            return .stop
        case let .ask(text):
            let cleaned = String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            return .ask(String(cleaned.prefix(Self.maxAskLength)))
        case let .approve(id, scope):
            guard scope == .once, let expires = pending[id], now < expires else { return nil }
            pending[id] = nil
            return .approveOnce(id: id)
        case let .deny(id):
            // Denying is always safe, but only meaningful for a request we sent.
            guard pending.removeValue(forKey: id) != nil else { return nil }
            return .deny(id: id)
        case .requestThumbnail:
            if let last = lastThumbnailRequest, now.timeIntervalSince(last) < Self.thumbnailInterval { return nil }
            lastThumbnailRequest = now
            return .requestThumbnail
        case .ping:
            return nil // answered by the transport
        }
    }
}
