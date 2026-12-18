import CryptoKit
import Foundation

public typealias BridgeKey = Curve25519.KeyAgreement.PrivateKey

/// `pair` = first contact, authenticated by the one-time code. `resume` = a phone the Mac already
/// trusts reconnecting; authenticated by both long-term keys alone.
public enum HandshakeMode: String, Codable, Sendable {
    case pair, resume
}

// Handshake frames are small plaintext JSON; everything after them is encrypted.
struct ClientHello: Codable { var v: Int; var mode: HandshakeMode; var ps: Data; var pe: Data }
struct ServerHello: Codable { var v: Int; var me: Data }
struct KeyConfirm: Codable { var tag: Data }

/// Session keys. Both sides compute four X25519 agreements (ephemeral-ephemeral for forward
/// secrecy, ephemeral-static and static-ephemeral to authenticate each side's long-term key,
/// static-static to bind the pair), then HKDF-SHA256 with the transcript hash as salt.
/// The key-confirmation key additionally mixes in the pairing code in `pair` mode.
struct SessionKeys {
    var phoneToMac: SymmetricKey
    var macToPhone: SymmetricKey
    var confirm: SymmetricKey

    static let protocolLabel = "freefall-bridge/\(BridgeProtocol.version)"

    static func transcript(mode: HandshakeMode, phoneStatic: Data, phoneEphemeral: Data, macStatic: Data, macEphemeral: Data) -> Data {
        var t = Data(protocolLabel.utf8)
        t.append(Data(mode.rawValue.utf8))
        for part in [phoneStatic, phoneEphemeral, macStatic, macEphemeral] { t.append(part) }
        return Data(SHA256.hash(data: t))
    }

    static func derive(secrets: [SharedSecret], transcriptHash: Data, code: String?) throws -> SessionKeys {
        var ikm = Data()
        for s in secrets {
            let bytes = s.withUnsafeBytes { Data($0) }
            // A low-order public key yields an all-zero secret; refuse it.
            guard bytes.contains(where: { $0 != 0 }) else { throw BridgeError.handshakeFailed("degenerate key") }
            ikm.append(bytes)
        }
        let material = SymmetricKey(data: ikm)
        func key(_ info: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: transcriptHash,
                                   info: Data("\(protocolLabel) \(info)".utf8), outputByteCount: 32)
        }
        return SessionKeys(phoneToMac: key("p2m"), macToPhone: key("m2p"), confirm: key("confirm " + (code ?? "")))
    }

    func confirmTag(_ role: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(role.utf8), using: confirm))
    }

    func isValidConfirm(_ tag: Data, role: String) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Data(role.utf8), using: confirm)
    }
}

private func publicKey(_ raw: Data) throws -> Curve25519.KeyAgreement.PublicKey {
    do { return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw) } catch {
        throw BridgeError.handshakeFailed("bad public key")
    }
}

private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
    do { return try JSONDecoder().decode(type, from: data) } catch { throw BridgeError.handshakeFailed("malformed \(type)") }
}

/// The phone's side of the handshake (initiator). Pure: no I/O, so it is unit-testable.
///
///     P → M  ClientHello { v, mode, phone static pub, phone ephemeral pub }
///     M → P  ServerHello { v, mac ephemeral pub }
///     P → M  KeyConfirm  HMAC(confirmKey, "phone")
///     M → P  KeyConfirm  HMAC(confirmKey, "mac")
public struct PhoneHandshake {
    private let staticKey: BridgeKey
    private let ephemeral = BridgeKey()
    private let macStatic: Curve25519.KeyAgreement.PublicKey
    public let mode: HandshakeMode
    private let code: String?
    private var keys: SessionKeys?

    /// `pairingCode` non-nil = pair mode.
    public init(staticKey: BridgeKey, macPublicKey: Data, pairingCode: String? = nil) throws {
        self.staticKey = staticKey
        self.macStatic = try publicKey(macPublicKey)
        self.code = pairingCode
        self.mode = pairingCode == nil ? .resume : .pair
    }

    public func hello() throws -> Data {
        try JSONEncoder().encode(ClientHello(v: BridgeProtocol.version, mode: mode,
                                             ps: staticKey.publicKey.rawRepresentation,
                                             pe: ephemeral.publicKey.rawRepresentation))
    }

    /// Consumes the ServerHello and returns the phone's KeyConfirm frame.
    public mutating func receiveServerHello(_ data: Data) throws -> Data {
        let hello = try decode(ServerHello.self, data)
        guard hello.v == BridgeProtocol.version else { throw BridgeError.versionMismatch(hello.v) }
        let me = try publicKey(hello.me)
        let secrets = try [
            ephemeral.sharedSecretFromKeyAgreement(with: me), // ee
            ephemeral.sharedSecretFromKeyAgreement(with: macStatic), // es
            staticKey.sharedSecretFromKeyAgreement(with: me), // se
            staticKey.sharedSecretFromKeyAgreement(with: macStatic), // ss
        ]
        let th = SessionKeys.transcript(mode: mode, phoneStatic: staticKey.publicKey.rawRepresentation,
                                        phoneEphemeral: ephemeral.publicKey.rawRepresentation,
                                        macStatic: macStatic.rawRepresentation, macEphemeral: hello.me)
        let k = try SessionKeys.derive(secrets: secrets, transcriptHash: th, code: code)
        keys = k
        return try JSONEncoder().encode(KeyConfirm(tag: k.confirmTag("phone")))
    }

    /// Verifies the Mac's KeyConfirm: proves it holds the private key from the QR (and, when
    /// pairing, the same code). Returns the encrypted channel.
    public func finish(serverConfirm data: Data) throws -> SecureChannel {
        guard let keys else { throw BridgeError.handshakeFailed("out of order") }
        let confirm = try decode(KeyConfirm.self, data)
        guard keys.isValidConfirm(confirm.tag, role: "mac") else {
            throw mode == .pair ? BridgeError.pairingCodeMismatch : BridgeError.handshakeFailed("mac key mismatch")
        }
        return SecureChannel(sendKey: keys.phoneToMac, receiveKey: keys.macToPhone)
    }
}

/// The Mac's side of the handshake (responder). The caller inspects `mode` and `phonePublicKey`
/// after `receiveClientHello` and decides (trusted list / open pairing window) before replying.
public struct MacHandshake {
    private let staticKey: BridgeKey
    private let ephemeral = BridgeKey()
    public private(set) var mode: HandshakeMode = .resume
    public private(set) var phonePublicKey = Data()
    private var phoneEphemeral = Data()
    private var keys: SessionKeys?

    public init(staticKey: BridgeKey) {
        self.staticKey = staticKey
    }

    public mutating func receiveClientHello(_ data: Data) throws {
        let hello = try decode(ClientHello.self, data)
        guard hello.v == BridgeProtocol.version else { throw BridgeError.versionMismatch(hello.v) }
        _ = try publicKey(hello.ps)
        _ = try publicKey(hello.pe)
        mode = hello.mode
        phonePublicKey = hello.ps
        phoneEphemeral = hello.pe
    }

    /// Derives keys and returns the ServerHello. `code` is the open pairing window's code in
    /// pair mode, nil in resume mode.
    public mutating func reply(code: String?) throws -> Data {
        let ps = try publicKey(phonePublicKey), pe = try publicKey(phoneEphemeral)
        let secrets = try [
            ephemeral.sharedSecretFromKeyAgreement(with: pe), // ee
            staticKey.sharedSecretFromKeyAgreement(with: pe), // es
            ephemeral.sharedSecretFromKeyAgreement(with: ps), // se
            staticKey.sharedSecretFromKeyAgreement(with: ps), // ss
        ]
        let th = SessionKeys.transcript(mode: mode, phoneStatic: phonePublicKey, phoneEphemeral: phoneEphemeral,
                                        macStatic: staticKey.publicKey.rawRepresentation,
                                        macEphemeral: ephemeral.publicKey.rawRepresentation)
        keys = try SessionKeys.derive(secrets: secrets, transcriptHash: th, code: mode == .pair ? code : nil)
        return try JSONEncoder().encode(ServerHello(v: BridgeProtocol.version, me: ephemeral.publicKey.rawRepresentation))
    }

    /// Verifies the phone's KeyConfirm. Throws `pairingCodeMismatch` (pair) or
    /// `handshakeFailed` (resume) on a wrong code or key. Returns the Mac's KeyConfirm frame.
    public func verifyClientConfirm(_ data: Data) throws -> (reply: Data, channel: SecureChannel) {
        guard let keys else { throw BridgeError.handshakeFailed("out of order") }
        let confirm = try decode(KeyConfirm.self, data)
        guard keys.isValidConfirm(confirm.tag, role: "phone") else {
            throw mode == .pair ? BridgeError.pairingCodeMismatch : BridgeError.handshakeFailed("phone key mismatch")
        }
        let reply = try JSONEncoder().encode(KeyConfirm(tag: keys.confirmTag("mac")))
        return (reply, SecureChannel(sendKey: keys.macToPhone, receiveKey: keys.phoneToMac))
    }
}

/// ChaCha20-Poly1305 per direction. Each frame is `[8-byte big-endian counter][ciphertext][tag]`;
/// the nonce is the counter, the counter is also authenticated data. The receiver accepts only
/// the exact next counter (TCP is in order), so replayed, dropped or reordered frames fail.
public struct SecureChannel: Sendable {
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    public private(set) var sendCounter: UInt64 = 0
    public private(set) var receiveCounter: UInt64 = 0

    init(sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var n = Data(count: 4)
        n.appendBigEndian(counter)
        return try ChaChaPoly.Nonce(data: n)
    }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        guard sendCounter < UInt64.max else { throw BridgeError.closed }
        var header = Data()
        header.appendBigEndian(sendCounter)
        let box = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: Self.nonce(sendCounter), authenticating: header)
        sendCounter += 1
        return header + box.ciphertext + box.tag
    }

    public mutating func open(_ frame: Data) throws -> Data {
        guard frame.count >= 8 + 16 else { throw BridgeError.decryptFailed }
        let counter = frame.readBigEndian(UInt64.self, at: 0)
        guard counter == receiveCounter else { throw BridgeError.replay }
        let body = frame.dropFirst(8)
        let plaintext: Data
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(counter), ciphertext: body.dropLast(16), tag: body.suffix(16))
            plaintext = try ChaChaPoly.open(box, using: receiveKey, authenticating: frame.prefix(8))
        } catch {
            throw BridgeError.decryptFailed
        }
        receiveCounter += 1
        return plaintext
    }
}
