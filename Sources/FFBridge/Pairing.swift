import CryptoKit
import Foundation

/// What the Mac shows as a QR code: `freefall://pair?v=1&n=…&h=…&p=…&k=…&c=…&e=…`.
///
/// - `n` Bonjour service name, `h` host name, `p` TCP port (fallback when Bonjour is unavailable)
/// - `k` the Mac's long-term X25519 public key, base64url
/// - `c` one-time 6-digit pairing code, `e` expiry (unix seconds)
///
/// The QR is the out-of-band channel: it tells the phone which key the Mac must prove it owns.
/// The code is mixed into the handshake's key confirmation, so a connection only pairs if both
/// sides hold the same code (no trust-on-first-use).
public struct PairingPayload: Equatable, Sendable {
    public var serviceName: String
    public var host: String
    public var port: UInt16
    public var macPublicKey: Data
    public var code: String
    public var expires: Date

    public init(serviceName: String, host: String, port: UInt16, macPublicKey: Data, code: String, expires: Date) {
        self.serviceName = serviceName
        self.host = host
        self.port = port
        self.macPublicKey = macPublicKey
        self.code = code
        self.expires = expires
    }

    public var url: String {
        var c = URLComponents()
        c.scheme = "freefall"
        c.host = "pair"
        c.queryItems = [
            URLQueryItem(name: "v", value: String(BridgeProtocol.version)),
            URLQueryItem(name: "n", value: serviceName),
            URLQueryItem(name: "h", value: host),
            URLQueryItem(name: "p", value: String(port)),
            URLQueryItem(name: "k", value: macPublicKey.base64URL),
            URLQueryItem(name: "c", value: code),
            URLQueryItem(name: "e", value: String(Int(expires.timeIntervalSince1970))),
        ]
        return c.string ?? ""
    }

    public init(url string: String) throws {
        guard let c = URLComponents(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == "freefall", c.host == "pair" else { throw BridgeError.invalidPairingURL }
        var q: [String: String] = [:]
        for item in c.queryItems ?? [] { q[item.name] = item.value }
        guard let v = q["v"].flatMap(Int.init) else { throw BridgeError.invalidPairingURL }
        guard v == BridgeProtocol.version else { throw BridgeError.versionMismatch(v) }
        guard let n = q["n"], !n.isEmpty, let h = q["h"],
              let p = q["p"].flatMap(UInt16.init),
              let k = q["k"].flatMap(Data.init(base64URL:)), k.count == 32,
              let code = q["c"], PairingCode.isWellFormed(code),
              let e = q["e"].flatMap(Double.init)
        else { throw BridgeError.invalidPairingURL }
        self.init(serviceName: n, host: h, port: p, macPublicKey: k, code: code, expires: Date(timeIntervalSince1970: e))
    }

    public func isExpired(now: Date = Date()) -> Bool { now >= expires }
}

public enum PairingCode {
    /// A uniformly random 6-digit code, zero-padded.
    public static func generate() -> String {
        var rng = SystemRandomNumberGenerator()
        return String(format: "%06d", Int.random(in: 0..<1_000_000, using: &rng))
    }

    public static func isWellFormed(_ code: String) -> Bool {
        code.count == 6 && code.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

/// The Mac's open pairing window: one code, a short expiry and a small number of attempts.
/// A wrong code burns an attempt; running out closes the window (stops online guessing).
public struct PairingWindow: Sendable {
    public let code: String
    public let expires: Date
    public private(set) var attemptsLeft: Int

    public init(code: String = PairingCode.generate(), expires: Date, attempts: Int = 5) {
        self.code = code
        self.expires = expires
        self.attemptsLeft = attempts
    }

    public func isOpen(now: Date = Date()) -> Bool { now < expires && attemptsLeft > 0 }

    public mutating func recordFailure() { attemptsLeft = max(0, attemptsLeft - 1) }
}

/// Short stable id for a public key: first 8 bytes of SHA-256, hex.
public func fingerprint(_ publicKey: Data) -> String {
    SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02x", $0) }.joined()
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }
}
