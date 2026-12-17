import Foundation
import Network

/// The Mac end of the bridge: listens on TCP, advertises `_freefall._tcp` over Bonjour, pairs
/// phones, and turns their encrypted frames into validated `BridgeCommand`s.
///
/// Security model (see docs/BRIDGE.md): a connection that does not complete the handshake with a
/// trusted phone key, or with the open pairing window's code, is dropped before any command is
/// read. Every decrypted command then passes through `CommandGate`.
public actor BridgeServer {
    public struct Configuration: Sendable {
        /// 0 = any free port.
        public var port: UInt16 = 0
        /// Bonjour service name; default `Freefall-<key fingerprint>`.
        public var serviceName: String?
        /// Host name put in the pairing QR as a fallback to Bonjour. Default: this Mac's host name.
        public var hostName: String?
        public var advertise = true
        /// Tests: accept only on the loopback interface.
        public var loopbackOnly = false
        public var handshakeTimeout: Double = 5
        /// Phone → Mac messages are tiny; anything bigger is hostile.
        public var maxFrameSize = 64 * 1024

        public init() {}
    }

    public enum Event: Sendable, Equatable {
        case paired(device: String)
        case connected(device: String)
        case disconnected(device: String)
        case command(BridgeCommand, device: String)
    }

    private struct Peer {
        let conn: FrameConnection
        var channel: SecureChannel
        let phoneKey: Data
        var wantsThumbnail = false
        var device: String { fingerprint(phoneKey) }
    }

    public nonisolated let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let identity: BridgeKey
    private let trusted: TrustedPhones
    private let config: Configuration
    private let queue = DispatchQueue(label: "freefall.bridge.server")
    private var listener: NWListener?
    private var window: PairingWindow?
    private var gate = CommandGate()
    private var peers: [ObjectIdentifier: Peer] = [:]
    public private(set) var port: UInt16 = 0

    public init(identity: BridgeKey, store: SecretStore, configuration: Configuration = Configuration()) {
        self.identity = identity
        self.trusted = TrustedPhones(store: store)
        self.config = configuration
        (events, continuation) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .unbounded)
    }

    public nonisolated var publicKey: Data { identity.publicKey.rawRepresentation }

    public nonisolated var serviceName: String {
        config.serviceName ?? "Freefall-" + fingerprint(publicKey).prefix(8)
    }

    public var connectedDevices: [String] { peers.values.map(\.device) }

    // MARK: Lifecycle

    public func start() async throws {
        let params = TCPTuning.parameters(loopbackOnly: config.loopbackOnly)
        let listener = try NWListener(using: params, on: config.port == 0 ? .any : NWEndpoint.Port(rawValue: config.port) ?? .any)
        if config.advertise { listener.service = NWListener.Service(name: serviceName, type: BridgeProtocol.serviceType) }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            Task { await self.accept(conn) }
        }
        self.listener = listener
        let once = Once()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { cont.resume() }
                case let .failed(error), let .waiting(error): once.run { cont.resume(throwing: error) }
                case .cancelled: once.run { cont.resume(throwing: BridgeError.closed) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
        port = listener.port?.rawValue ?? 0
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        for peer in peers.values { peer.conn.close() }
        peers.removeAll()
    }

    // MARK: Pairing

    /// Opens a pairing window and returns what to show as a QR code (`payload.url`) plus the code.
    public func startPairing(ttl: TimeInterval = 120, now: Date = Date()) -> PairingPayload {
        let w = PairingWindow(expires: now.addingTimeInterval(ttl))
        window = w
        return PairingPayload(serviceName: serviceName, host: config.hostName ?? ProcessInfo.processInfo.hostName,
                              port: port, macPublicKey: publicKey, code: w.code, expires: w.expires)
    }

    public func cancelPairing() { window = nil }

    /// Forget a phone and drop its connections.
    public func revoke(phoneKey: Data) throws {
        try trusted.remove(phoneKey)
        for (id, peer) in peers where peer.phoneKey == phoneKey { drop(id) }
    }

    // MARK: Sending

    /// Sends to every connected phone. Thumbnails go only to phones that asked for one since the
    /// last thumbnail. Approval requests are registered with the gate so a phone can answer them.
    public func send(_ message: MacMessage) {
        if case let .approvalRequest(r) = message { gate.register(r) }
        guard let plaintext = try? WireCodec.encode(message) else { return }
        let isThumbnail: Bool
        if case .screenThumbnail = message { isThumbnail = true } else { isThumbnail = false }
        for (id, var peer) in peers {
            if isThumbnail {
                guard peer.wantsThumbnail else { continue }
                peer.wantsThumbnail = false
            }
            guard let sealed = try? peer.channel.seal(plaintext) else { continue }
            peers[id] = peer
            peer.conn.enqueue(sealed)
        }
    }

    /// The Mac resolved an approval itself (on screen, by voice, or timeout): the phone can no
    /// longer answer it.
    public func withdrawApproval(id: String) { gate.withdraw(id: id) }

    // MARK: Connections

    private func accept(_ nw: NWConnection) async {
        let conn = FrameConnection(nw, maxFrameSize: config.maxFrameSize)
        let deadline = Task {
            try await Task.sleep(nanoseconds: UInt64(config.handshakeTimeout * 1_000_000_000))
            conn.close()
        }
        defer { deadline.cancel() }
        do {
            let (channel, phoneKey, paired) = try await handshake(conn)
            deadline.cancel()
            // One live connection per phone: a reconnect replaces the old one.
            for (id, peer) in peers where peer.phoneKey == phoneKey { drop(id, emit: false) }
            let id = ObjectIdentifier(conn)
            peers[id] = Peer(conn: conn, channel: channel, phoneKey: phoneKey)
            if paired { continuation.yield(.paired(device: fingerprint(phoneKey))) }
            continuation.yield(.connected(device: fingerprint(phoneKey)))
            Task { await self.readLoop(conn, id: id) }
        } catch {
            conn.close()
        }
    }

    private func handshake(_ conn: FrameConnection) async throws -> (SecureChannel, Data, Bool) {
        try await conn.start()
        var hs = MacHandshake(staticKey: identity)
        try hs.receiveClientHello(try await conn.receiveFrame())
        let code: String?
        switch hs.mode {
        case .resume:
            guard trusted.contains(hs.phonePublicKey) else { throw BridgeError.notPaired }
            code = nil
        case .pair:
            guard let w = window, w.isOpen() else { throw BridgeError.pairingExpired }
            code = w.code
        }
        try await conn.send(try hs.reply(code: code))
        let confirm = try await conn.receiveFrame()
        let result: (reply: Data, channel: SecureChannel)
        do { result = try hs.verifyClientConfirm(confirm) } catch {
            if hs.mode == .pair, window?.code == code { window?.recordFailure() }
            throw error
        }
        if hs.mode == .pair {
            // Re-check after the awaits: the window may have closed or been replaced meanwhile.
            guard let w = window, w.code == code, w.isOpen() else { throw BridgeError.pairingExpired }
            try trusted.add(hs.phonePublicKey)
            window = nil
        }
        try await conn.send(result.reply)
        return (result.channel, hs.phonePublicKey, hs.mode == .pair)
    }

    private func readLoop(_ conn: FrameConnection, id: ObjectIdentifier) async {
        while peers[id] != nil {
            do {
                let frame = try await conn.receiveFrame()
                try handle(frame, from: id)
            } catch {
                break
            }
        }
        drop(id)
    }

    private func handle(_ frame: Data, from id: ObjectIdentifier) throws {
        guard var peer = peers[id] else { throw BridgeError.closed }
        let plaintext = try peer.channel.open(frame) // replay / forgery → throws → connection dropped
        peers[id] = peer
        let message: PhoneMessage
        do { message = try WireCodec.decodePhone(plaintext) } catch {
            reply(.error(message: "unsupported message"), to: id)
            return
        }
        if message == .ping { reply(.pong, to: id); return }
        guard let command = gate.admit(message) else { return }
        if command == .requestThumbnail { peers[id]?.wantsThumbnail = true }
        continuation.yield(.command(command, device: peer.device))
    }

    private func reply(_ message: MacMessage, to id: ObjectIdentifier) {
        guard var peer = peers[id], let plaintext = try? WireCodec.encode(message),
              let sealed = try? peer.channel.seal(plaintext) else { return }
        peers[id] = peer
        peer.conn.enqueue(sealed)
    }

    private func drop(_ id: ObjectIdentifier, emit: Bool = true) {
        guard let peer = peers.removeValue(forKey: id) else { return }
        peer.conn.close()
        if emit { continuation.yield(.disconnected(device: peer.device)) }
    }
}
