import Foundation
import Network

/// TCP tuned for latency: Nagle off, keepalive on, short connect timeout.
enum TCPTuning {
    static func parameters(loopbackOnly: Bool = false) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 20
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = true
        if loopbackOnly { params.requiredInterfaceType = .loopback }
        return params
    }
}

/// Resumes a continuation at most once, from any thread.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}

/// An `NWConnection` carrying length-prefixed frames. One reader at a time.
final class FrameConnection: @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue
    private var decoder: FrameDecoder

    init(_ connection: NWConnection, maxFrameSize: Int, queue: DispatchQueue = DispatchQueue(label: "freefall.bridge.conn")) {
        self.connection = connection
        self.queue = queue
        self.decoder = FrameDecoder(maxFrameSize: maxFrameSize)
    }

    /// Starts the connection and waits until it is ready. `.waiting` counts as failure so the
    /// caller's backoff decides when to retry, instead of Network.framework waiting silently.
    func start() async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready: once.run { cont.resume() }
                case let .failed(error), let .waiting(error):
                    once.run { cont.resume(throwing: error) }
                    connection.cancel()
                case .cancelled: once.run { cont.resume(throwing: BridgeError.closed) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ payload: Data) async throws {
        let framed = Framing.frame(payload)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: framed, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// Queues a frame without waiting. Ordering is preserved by the connection.
    func enqueue(_ payload: Data) {
        connection.send(content: Framing.frame(payload), completion: .contentProcessed { _ in })
    }

    func receiveFrame() async throws -> Data {
        while true {
            if let frame = try decoder.next() { return frame }
            decoder.append(try await receiveChunk())
        }
    }

    private func receiveChunk() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                if let data, !data.isEmpty { cont.resume(returning: data) }
                else if let error { cont.resume(throwing: error) }
                else if isComplete { cont.resume(throwing: BridgeError.closed) }
                else { cont.resume(returning: Data()) }
            }
        }
    }

    func close() {
        connection.cancel()
    }
}

/// Runs `body`, cancelling `connection` if it takes longer than `seconds` (so a stalled peer
/// cannot hold a handshake open).
func withDeadline<T>(_ seconds: Double, closing connection: FrameConnection, _ body: () async throws -> T) async throws -> T {
    let timer = Task {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        connection.close()
    }
    defer { timer.cancel() }
    return try await body()
}
