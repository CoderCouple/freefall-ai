import Foundation
import Network

/// The phone end of the bridge: one persistent encrypted TCP connection to the paired Mac,
/// reconnected with exponential backoff, kept alive with small pings. Messages are pushed by the
/// Mac as they happen; nothing polls.
public actor BridgeClient {
    public struct Configuration: Sendable {
        /// Try the Bonjour service first (survives DHCP changes), then host:port.
        public var useBonjour = true
        public var loopbackOnly = false
        public var handshakeTimeout: Double = 5
        /// Seconds between pings; the link is declared dead after `2 * pingInterval + 5` silent seconds.
        public var pingInterval: Double = 15
        public var minBackoff: Double = 0.25
        public var maxBackoff: Double = 8
        /// Mac → phone frames can carry a screen thumbnail.
        public var maxFrameSize = 8 * 1024 * 1024

        public init() {}
    }

    public enum ConnectionState: Equatable, Sendable {
        case connecting
        case connected
        case disconnected(reason: String?)
    }

    public enum Event: Equatable, Sendable {
        case state(ConnectionState)
        case message(MacMessage)
    }

    public nonisolated let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let identity: BridgeKey
    private let mac: PairedMac
    private let config: Configuration

    private var runTask: Task<Void, Never>?
    private var backoffTask: Task<Void, Error>?
    private var conn: FrameConnection?
    private var channel: SecureChannel?
    private var lastReceived = Date()
    public private(set) var state: ConnectionState = .disconnected(reason: nil)

    public init(identity: BridgeKey, mac: PairedMac, configuration: Configuration = Configuration()) {
        self.identity = identity
        self.mac = mac
        self.config = configuration
        (events, continuation) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .bufferingNewest(256))
    }

    // MARK: Pairing

    /// First contact: connects to the Mac in the QR, proves the shared code, and returns the
    /// record to save. Throws `pairingExpired`, `pairingCodeMismatch` or a network error.
    public static func pair(payload: PairingPayload, identity: BridgeKey, configuration: Configuration = Configuration(),
                            now: Date = Date()) async throws -> PairedMac {
        guard !payload.isExpired(now: now) else { throw BridgeError.pairingExpired }
        let mac = PairedMac(payload)
        var lastError: Error = BridgeError.closed
        for endpoint in endpoints(for: mac, configuration) {
            let conn = FrameConnection(NWConnection(to: endpoint, using: TCPTuning.parameters(loopbackOnly: configuration.loopbackOnly)),
                                       maxFrameSize: configuration.maxFrameSize)
            do {
                _ = try await handshake(conn, identity: identity, macKey: mac.macPublicKey, code: payload.code,
                                        timeout: configuration.handshakeTimeout)
                conn.close()
                return mac
            } catch BridgeError.pairingCodeMismatch {
                // Definitive: retrying another route would burn another of the Mac's attempts.
                conn.close()
                throw BridgeError.pairingCodeMismatch
            } catch {
                conn.close()
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: Lifecycle

    public func start() {
        guard runTask == nil else { return }
        runTask = Task { await run() }
    }

    public func stop() {
        runTask?.cancel()
        runTask = nil
        backoffTask?.cancel()
        conn?.close()
    }

    /// Skip the backoff wait (e.g. the app returned to the foreground or the network changed).
    public func reconnectNow() {
        backoffTask?.cancel()
    }

    /// Sends immediately if connected. Returns false when offline (the caller shows that state;
    /// commands are not queued, so a stale "approve" can never fire later).
    @discardableResult
    public func send(_ message: PhoneMessage) -> Bool {
        guard let conn, var channel, let plaintext = try? WireCodec.encode(message),
              let sealed = try? channel.seal(plaintext) else { return false }
        self.channel = channel
        conn.enqueue(sealed)
        return true
    }

    // MARK: Internals

    private static func endpoints(for mac: PairedMac, _ config: Configuration) -> [NWEndpoint] {
        var list: [NWEndpoint] = []
        if config.useBonjour {
            list.append(.service(name: mac.serviceName, type: BridgeProtocol.serviceType, domain: "local.", interface: nil))
        }
        if let port = NWEndpoint.Port(rawValue: mac.port), mac.port != 0 {
            list.append(.hostPort(host: NWEndpoint.Host(mac.host), port: port))
        }
        return list
    }

    private static func handshake(_ conn: FrameConnection, identity: BridgeKey, macKey: Data, code: String?,
                                  timeout: Double) async throws -> SecureChannel {
        let deadline = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            conn.close()
        }
        defer { deadline.cancel() }
        var hs = try PhoneHandshake(staticKey: identity, macPublicKey: macKey, pairingCode: code)
        try await conn.start()
        try await conn.send(try hs.hello())
        let confirm = try hs.receiveServerHello(try await conn.receiveFrame())
        try await conn.send(confirm)
        do {
            return try hs.finish(serverConfirm: try await conn.receiveFrame())
        } catch BridgeError.closed where code != nil {
            // The Mac drops the connection when our confirmation does not match its code.
            throw BridgeError.pairingCodeMismatch
        }
    }

    private func setState(_ s: ConnectionState) {
        guard s != state else { return }
        state = s
        continuation.yield(.state(s))
    }

    private func run() async {
        let endpoints = Self.endpoints(for: mac, config)
        var attempt = 0
        while !Task.isCancelled, !endpoints.isEmpty {
            setState(.connecting)
            let endpoint = endpoints[attempt % endpoints.count]
            let conn = FrameConnection(NWConnection(to: endpoint, using: TCPTuning.parameters(loopbackOnly: config.loopbackOnly)),
                                       maxFrameSize: config.maxFrameSize)
            var reason: String?
            do {
                let channel = try await Self.handshake(conn, identity: identity, macKey: mac.macPublicKey, code: nil,
                                                       timeout: config.handshakeTimeout)
                self.conn = conn
                self.channel = channel
                lastReceived = Date()
                attempt = 0
                setState(.connected)
                await session(conn)
            } catch {
                reason = String(describing: error)
            }
            conn.close()
            self.conn = nil
            self.channel = nil
            if Task.isCancelled { break }
            setState(.disconnected(reason: reason))
            let delay = min(config.maxBackoff, config.minBackoff * pow(2, Double(min(attempt, 10)))) * Double.random(in: 0.8...1.2)
            attempt += 1
            let sleeper = Task { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            backoffTask = sleeper
            _ = try? await sleeper.value
        }
        setState(.disconnected(reason: nil))
    }

    /// Reads until the connection ends; a sibling task pings and enforces liveness.
    private func session(_ conn: FrameConnection) async {
        let interval = config.pingInterval
        let keepalive = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                if await self.isStale(limit: interval * 2 + 5) { conn.close(); return }
                await self.send(.ping)
            }
        }
        defer { keepalive.cancel() }
        while !Task.isCancelled {
            do {
                let frame = try await conn.receiveFrame()
                guard var channel else { return }
                let plaintext = try channel.open(frame)
                self.channel = channel
                lastReceived = Date()
                switch try? WireCodec.decodeMac(plaintext) {
                case .pong?, nil: continue // unknown messages from a newer Mac are ignored
                case let message?: continuation.yield(.message(message))
                }
            } catch {
                return
            }
        }
    }

    private func isStale(limit: Double) -> Bool {
        Date().timeIntervalSince(lastReceived) > limit
    }
}
