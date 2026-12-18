import Foundation

/// Wire protocol version. Sent in the handshake; peers with a different version are refused.
public enum BridgeProtocol {
    public static let version = 1
    /// Bonjour service type the Mac advertises on the local network.
    public static let serviceType = "_freefall._tcp"
}

/// What the Mac is doing right now, mirrored by the phone's status island.
public enum BridgeState: String, Codable, Sendable, CaseIterable {
    case listening, thinking, guiding, executing, approval, idle
}

/// The only approval scope a phone may grant. Anything broader must be granted on the Mac.
public enum ApprovalScope: String, Codable, Sendable {
    case once
}

public struct ApprovalRequest: Equatable, Sendable {
    public var id: String
    public var summary: String
    public var details: String
    public var expires: Date

    public init(id: String, summary: String, details: String, expires: Date) {
        self.id = id
        self.summary = summary
        self.details = details
        self.expires = expires
    }
}

/// Mac → phone.
public enum MacMessage: Equatable, Sendable {
    case status(state: BridgeState, text: String)
    case transcript(text: String, isFinal: Bool)
    case answer(speech: String)
    case approvalRequest(ApprovalRequest)
    /// Sent only in reply to `PhoneMessage.requestThumbnail` (the server enforces this).
    case screenThumbnail(jpeg: Data, takenAt: Date)
    case error(message: String)
    /// Reply to `PhoneMessage.ping`.
    case pong
}

/// Phone → Mac. Treated by the Mac as untrusted input (see `CommandGate`).
public enum PhoneMessage: Equatable, Sendable {
    case ask(text: String)
    case approve(id: String, scope: ApprovalScope)
    case deny(id: String)
    case stop
    case requestThumbnail
    case ping
}

/// Encodes messages into the plaintext that goes inside an encrypted frame.
///
/// Layout: one tag byte, then the body. Tag 0 = compact JSON with a `t` discriminator and only
/// the fields that message uses. Tag 1 = screen thumbnail, binary so the JPEG is not base64
/// inflated: 8-byte big-endian `takenAt` (Float64 bits, seconds since 1970) then the JPEG bytes.
public enum WireCodec {
    static let jsonTag: UInt8 = 0
    static let thumbnailTag: UInt8 = 1

    private struct Fields: Codable {
        var t: String
        var state: BridgeState?
        var text: String?
        var final: Bool?
        var speech: String?
        var id: String?
        var summary: String?
        var details: String?
        var expires: Double?
        var scope: ApprovalScope?
        var message: String?
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    // MARK: Mac → phone

    public static func encode(_ message: MacMessage) throws -> Data {
        if case let .screenThumbnail(jpeg, takenAt) = message {
            var out = Data([thumbnailTag])
            out.appendBigEndian(takenAt.timeIntervalSince1970.bitPattern)
            out.append(jpeg)
            return out
        }
        var f: Fields
        switch message {
        case let .status(state, text): f = Fields(t: "status"); f.state = state; f.text = text
        case let .transcript(text, isFinal): f = Fields(t: "transcript"); f.text = text; f.final = isFinal
        case let .answer(speech): f = Fields(t: "answer"); f.speech = speech
        case let .approvalRequest(r):
            f = Fields(t: "approvalRequest"); f.id = r.id; f.summary = r.summary; f.details = r.details
            f.expires = r.expires.timeIntervalSince1970
        case let .error(message): f = Fields(t: "error"); f.message = message
        case .pong: f = Fields(t: "pong")
        case .screenThumbnail: preconditionFailure("handled above")
        }
        return Data([jsonTag]) + (try encoder.encode(f))
    }

    public static func decodeMac(_ data: Data) throws -> MacMessage {
        guard let tag = data.first else { throw BridgeError.malformed("empty message") }
        let body = data.dropFirst()
        if tag == thumbnailTag {
            guard body.count >= 8 else { throw BridgeError.malformed("short thumbnail") }
            let bits = body.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return .screenThumbnail(jpeg: Data(body.dropFirst(8)), takenAt: Date(timeIntervalSince1970: Double(bitPattern: bits)))
        }
        let f = try fields(tag: tag, body: body)
        switch f.t {
        case "status": return .status(state: try req(f.state), text: f.text ?? "")
        case "transcript": return .transcript(text: try req(f.text), isFinal: f.final ?? false)
        case "answer": return .answer(speech: try req(f.speech))
        case "approvalRequest":
            return .approvalRequest(ApprovalRequest(id: try req(f.id), summary: try req(f.summary), details: f.details ?? "",
                                                    expires: Date(timeIntervalSince1970: try req(f.expires))))
        case "error": return .error(message: f.message ?? "")
        case "pong": return .pong
        default: throw BridgeError.unknownMessage(f.t)
        }
    }

    // MARK: Phone → Mac

    public static func encode(_ message: PhoneMessage) throws -> Data {
        var f: Fields
        switch message {
        case let .ask(text): f = Fields(t: "ask"); f.text = text
        case let .approve(id, scope): f = Fields(t: "approve"); f.id = id; f.scope = scope
        case let .deny(id): f = Fields(t: "deny"); f.id = id
        case .stop: f = Fields(t: "stop")
        case .requestThumbnail: f = Fields(t: "requestThumbnail")
        case .ping: f = Fields(t: "ping")
        }
        return Data([jsonTag]) + (try encoder.encode(f))
    }

    public static func decodePhone(_ data: Data) throws -> PhoneMessage {
        guard let tag = data.first else { throw BridgeError.malformed("empty message") }
        let f = try fields(tag: tag, body: data.dropFirst())
        switch f.t {
        case "ask": return .ask(text: try req(f.text))
        case "approve": return .approve(id: try req(f.id), scope: try req(f.scope))
        case "deny": return .deny(id: try req(f.id))
        case "stop": return .stop
        case "requestThumbnail": return .requestThumbnail
        case "ping": return .ping
        default: throw BridgeError.unknownMessage(f.t)
        }
    }

    private static func fields(tag: UInt8, body: Data) throws -> Fields {
        guard tag == jsonTag else { throw BridgeError.malformed("unknown tag \(tag)") }
        do { return try JSONDecoder().decode(Fields.self, from: body) } catch { throw BridgeError.malformed("bad json") }
    }

    private static func req<T>(_ value: T?) throws -> T {
        guard let value else { throw BridgeError.malformed("missing field") }
        return value
    }
}

extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func readBigEndian<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
        var v: T = 0
        for i in 0..<MemoryLayout<T>.size { v = v << 8 | T(self[self.startIndex + offset + i]) }
        return v
    }
}
