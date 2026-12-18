import Foundation

public enum BridgeError: Error, Equatable, Sendable {
    case malformed(String)
    case unknownMessage(String)
    case frameTooLarge(Int)
    case versionMismatch(Int)
    case handshakeFailed(String)
    case pairingCodeMismatch
    case pairingExpired
    case notPaired
    case replay
    case decryptFailed
    case invalidPairingURL
    case closed
    case timeout
}

/// Length-prefixed framing: a 4-byte big-endian payload length, then the payload.
public enum Framing {
    public static let headerSize = 4

    public static func frame(_ payload: Data) -> Data {
        var out = Data(capacity: headerSize + payload.count)
        out.appendBigEndian(UInt32(payload.count))
        out.append(payload)
        return out
    }
}

/// Reassembles frames from an arbitrary chunked byte stream. A length over `maxFrameSize` is
/// treated as hostile and fails the decoder (the connection should be dropped).
public struct FrameDecoder: Sendable {
    public let maxFrameSize: Int
    private var buffer = Data()

    public init(maxFrameSize: Int) {
        self.maxFrameSize = maxFrameSize
    }

    public mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    /// The next complete frame, or nil if more bytes are needed.
    public mutating func next() throws -> Data? {
        guard buffer.count >= Framing.headerSize else { return nil }
        let length = Int(buffer.readBigEndian(UInt32.self, at: 0))
        guard length <= maxFrameSize else { throw BridgeError.frameTooLarge(length) }
        guard buffer.count >= Framing.headerSize + length else { return nil }
        let start = buffer.startIndex + Framing.headerSize
        let payload = Data(buffer[start..<start + length])
        buffer = Data(buffer[(start + length)...])
        return payload
    }

    /// Convenience: append a chunk and drain every complete frame.
    public mutating func feed(_ chunk: Data) throws -> [Data] {
        append(chunk)
        var frames: [Data] = []
        while let f = try next() { frames.append(f) }
        return frames
    }
}
