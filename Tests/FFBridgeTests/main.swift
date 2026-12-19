import CryptoKit
import FFBridge
import Foundation

// Minimal test runner (Command Line Tools ship no XCTest). Exit code 1 on any failure.

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failed = 0

func expect(_ condition: @autoclosure () throws -> Bool, _ label: String, file: StaticString = #fileID, line: UInt = #line) {
    do {
        if try condition() { return }
        print("  FAIL \(label) (\(file):\(line))")
    } catch {
        print("  FAIL \(label): threw \(error) (\(file):\(line))")
    }
    failed += 1
    currentTestFailed = true
}

func expectThrows<E: Error & Equatable>(_ expected: E, _ label: String, line: UInt = #line, _ body: () throws -> Void) {
    do {
        try body()
        print("  FAIL \(label): did not throw (line \(line))")
    } catch let e as E where e == expected {
        return
    } catch {
        print("  FAIL \(label): threw \(error), expected \(expected) (line \(line))")
    }
    failed += 1
    currentTestFailed = true
}

nonisolated(unsafe) var currentTestFailed = false

func expectAsync(_ condition: Bool, _ label: String, line: UInt = #line) async {
    expect(condition, label, line: line)
}

func test(_ name: String, _ body: () async throws -> Void) async {
    currentTestFailed = false
    do { try await body() } catch {
        print("  FAIL \(name): unexpected error \(error)")
        failed += 1
        currentTestFailed = true
    }
    if currentTestFailed { print("✗ \(name)") } else { passed += 1; print("✓ \(name)") }
}

/// Drains an AsyncStream on one task (AsyncStream allows a single consumer, and cancelling a
/// waiting consumer would finish the stream), so tests can wait for events with a timeout.
final class Inbox<T: Sendable>: @unchecked Sendable {
    private var items: [T] = []
    private let lock = NSLock()

    init(_ stream: AsyncStream<T>) {
        Task { for await e in stream { self.lock.withLock { self.items.append(e) } } }
    }

    /// The next event matching `predicate` (earlier non-matching events are discarded), or nil
    /// after `timeout` seconds.
    func next(timeout: Double = 5, where predicate: (T) -> Bool) async -> T? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let hit: T? = lock.withLock {
                guard let i = items.firstIndex(where: predicate) else { return nil }
                let e = items[i]
                items.removeFirst(i + 1)
                return e
            }
            if let hit { return hit }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return nil
    }
}

/// Runs a handshake in memory. Returns (phone channel, mac channel).
func handshake(phone: BridgeKey, mac: BridgeKey, macKeySeenByPhone: Data? = nil, phoneCode: String?,
               macCode: String?) throws -> (SecureChannel, SecureChannel) {
    var p = try PhoneHandshake(staticKey: phone, macPublicKey: macKeySeenByPhone ?? mac.publicKey.rawRepresentation,
                               pairingCode: phoneCode)
    var m = MacHandshake(staticKey: mac)
    try m.receiveClientHello(try p.hello())
    let serverHello = try m.reply(code: macCode)
    let phoneConfirm = try p.receiveServerHello(serverHello)
    let (macConfirm, macChannel) = try m.verifyClientConfirm(phoneConfirm)
    let phoneChannel = try p.finish(serverConfirm: macConfirm)
    return (phoneChannel, macChannel)
}

// MARK: - Framing

await test("framing: round trip across arbitrary chunk boundaries") {
    let payloads = [Data(), Data("hi".utf8), Data((0..<70_000).map { UInt8($0 & 0xFF) })]
    var stream = Data()
    for p in payloads { stream.append(Framing.frame(p)) }
    for chunk in [1, 3, 7, 4096, stream.count] {
        var decoder = FrameDecoder(maxFrameSize: 1 << 20)
        var out: [Data] = []
        var i = 0
        while i < stream.count {
            out += try decoder.feed(stream.subdata(in: i..<min(stream.count, i + chunk)))
            i += chunk
        }
        expect(out == payloads, "chunk size \(chunk)")
    }
}

await test("framing: header is 4-byte big-endian length") {
    expect(Framing.frame(Data([9, 9, 9])) == Data([0, 0, 0, 3, 9, 9, 9]), "header bytes")
}

await test("framing: oversized length is rejected") {
    var decoder = FrameDecoder(maxFrameSize: 1024)
    expectThrows(BridgeError.frameTooLarge(5000), "oversize") { _ = try decoder.feed(Framing.frame(Data(count: 5000))) }
}

// MARK: - Codec

await test("codec: every Mac message round-trips") {
    let messages: [MacMessage] = [
        .status(state: .thinking, text: "Reading the page"),
        .status(state: .idle, text: ""),
        .transcript(text: "what's this button", isFinal: true),
        .answer(speech: "That's the share button. \"Quoted\" & ünïcode ✓"),
        .approvalRequest(ApprovalRequest(id: "a1", summary: "Send email", details: "To: bob@example.com",
                                         expires: Date(timeIntervalSince1970: 1_800_000_000.5))),
        .screenThumbnail(jpeg: Data([0xFF, 0xD8, 0xFF, 0x00, 0x01]), takenAt: Date(timeIntervalSince1970: 1_800_000_123.25)),
        .error(message: "boom"),
        .pong,
    ]
    for m in messages {
        expect(try WireCodec.decodeMac(WireCodec.encode(m)) == m, "\(m)")
    }
}

await test("codec: every phone message round-trips") {
    let messages: [PhoneMessage] = [.ask(text: "what is this?"), .approve(id: "a1", scope: .once), .deny(id: "a1"),
                                    .stop, .requestThumbnail, .ping]
    for m in messages { expect(try WireCodec.decodePhone(WireCodec.encode(m)) == m, "\(m)") }
}

await test("codec: messages are small; thumbnails are binary, not base64") {
    expect(try WireCodec.encode(PhoneMessage.stop).count < 16, "stop is tiny")
    let jpeg = Data(repeating: 0xAB, count: 50_000)
    let encoded = try WireCodec.encode(MacMessage.screenThumbnail(jpeg: jpeg, takenAt: Date()))
    expect(encoded.count == 1 + 8 + jpeg.count, "thumbnail overhead is 9 bytes")
}

await test("codec: unknown or malformed input is rejected") {
    expectThrows(BridgeError.unknownMessage("launch"), "unknown type") {
        _ = try WireCodec.decodePhone(Data([0]) + Data(#"{"t":"launch"}"#.utf8))
    }
    expectThrows(BridgeError.malformed("missing field"), "approve without id") {
        _ = try WireCodec.decodePhone(Data([0]) + Data(#"{"t":"approve","scope":"once"}"#.utf8))
    }
    expectThrows(BridgeError.malformed("bad json"), "approve with broader scope") {
        _ = try WireCodec.decodePhone(Data([0]) + Data(#"{"t":"approve","id":"a","scope":"always"}"#.utf8))
    }
    expectThrows(BridgeError.malformed("empty message"), "empty") { _ = try WireCodec.decodePhone(Data()) }
}

// MARK: - Pairing payload

await test("pairing: QR URL round-trips and validates") {
    let key = BridgeKey().publicKey.rawRepresentation
    let p = PairingPayload(serviceName: "Freefall-ab12", host: "Studio.local", port: 52011, macPublicKey: key,
                           code: "042917", expires: Date(timeIntervalSince1970: 1_900_000_000))
    expect(p.url.hasPrefix("freefall://pair?"), "scheme")
    expect(try PairingPayload(url: p.url) == p, "round trip")
    expectThrows(BridgeError.invalidPairingURL, "bad scheme") { _ = try PairingPayload(url: "https://pair?v=1") }
    expectThrows(BridgeError.invalidPairingURL, "bad code") {
        _ = try PairingPayload(url: p.url.replacingOccurrences(of: "c=042917", with: "c=42917"))
    }
    expect(PairingCode.isWellFormed(PairingCode.generate()), "generated code is 6 digits")
}

await test("pairing: expiry") {
    let now = Date()
    let p = PairingPayload(serviceName: "x", host: "h", port: 1, macPublicKey: Data(count: 32), code: "000000",
                           expires: now.addingTimeInterval(60))
    expect(!p.isExpired(now: now), "fresh")
    expect(p.isExpired(now: now.addingTimeInterval(61)), "expired")
    var w = PairingWindow(code: "123456", expires: now.addingTimeInterval(60), attempts: 2)
    expect(w.isOpen(now: now), "window open")
    expect(!w.isOpen(now: now.addingTimeInterval(60)), "window closed at expiry")
    w.recordFailure(); w.recordFailure()
    expect(!w.isOpen(now: now), "window closed after attempts")
}

// MARK: - Crypto

await test("crypto: pair handshake agrees and messages flow both ways") {
    var (phone, mac) = try handshake(phone: BridgeKey(), mac: BridgeKey(), phoneCode: "123456", macCode: "123456")
    expect(try mac.open(phone.seal(Data("ask".utf8))) == Data("ask".utf8), "phone → mac")
    expect(try phone.open(mac.seal(Data("answer".utf8))) == Data("answer".utf8), "mac → phone")
    expect(try mac.open(phone.seal(Data("second".utf8))) == Data("second".utf8), "counter advances")
}

await test("crypto: resume handshake with known keys") {
    let pk = BridgeKey(), mk = BridgeKey()
    var (phone, mac) = try handshake(phone: pk, mac: mk, phoneCode: nil, macCode: nil)
    expect(try mac.open(phone.seal(Data([1]))) == Data([1]), "works")
}

await test("crypto: pairing code mismatch is rejected by the Mac") {
    expectThrows(BridgeError.pairingCodeMismatch, "mismatch") {
        _ = try handshake(phone: BridgeKey(), mac: BridgeKey(), phoneCode: "111111", macCode: "222222")
    }
}

await test("crypto: wrong Mac key (impostor) is rejected") {
    // The phone expects one Mac's key; a different Mac answers.
    expectThrows(BridgeError.handshakeFailed("phone key mismatch"), "impostor mac") {
        _ = try handshake(phone: BridgeKey(), mac: BridgeKey(), macKeySeenByPhone: BridgeKey().publicKey.rawRepresentation,
                          phoneCode: nil, macCode: nil)
    }
}

await test("crypto: replay, reorder and tampering are rejected") {
    var (phone, mac) = try handshake(phone: BridgeKey(), mac: BridgeKey(), phoneCode: nil, macCode: nil)
    let f0 = try phone.seal(Data("approve".utf8))
    let f1 = try phone.seal(Data("stop".utf8))
    expectThrows(BridgeError.replay, "out of order") { _ = try mac.open(f1) }
    expect(try mac.open(f0) == Data("approve".utf8), "in order")
    expectThrows(BridgeError.replay, "replayed frame") { _ = try mac.open(f0) }
    var tampered = f1
    tampered[tampered.count - 1] ^= 1
    expectThrows(BridgeError.decryptFailed, "tampered") { _ = try mac.open(tampered) }
    expect(try mac.open(f1) == Data("stop".utf8), "forgery did not advance the counter")
    let reflected = try mac.seal(Data("x".utf8))
    var (_, otherMac) = try handshake(phone: BridgeKey(), mac: BridgeKey(), phoneCode: nil, macCode: nil)
    expectThrows(BridgeError.decryptFailed, "frame from another session") { _ = try otherMac.open(reflected) }
}

// MARK: - Command gate

await test("gate: stop always allowed, ask sanitised") {
    var g = CommandGate()
    expect(g.admit(.stop) == .stop, "stop")
    expect(g.admit(.ask(text: "  hi\u{0007}\n ")) == .ask("hi"), "control chars stripped, trimmed")
    expect(g.admit(.ask(text: "   ")) == nil, "empty ask dropped")
    expect(g.admit(.ask(text: String(repeating: "a", count: 5000))) == .ask(String(repeating: "a", count: 2000)), "capped")
    expect(g.admit(.ping) == nil, "ping handled by transport")
}

await test("gate: approvals only for a pending id, once, before expiry") {
    let now = Date()
    var g = CommandGate()
    expect(g.admit(.approve(id: "x", scope: .once), now: now) == nil, "unknown id")
    g.register(ApprovalRequest(id: "a", summary: "s", details: "", expires: now.addingTimeInterval(30)))
    expect(g.admit(.approve(id: "a", scope: .once), now: now) == .approveOnce(id: "a"), "valid")
    expect(g.admit(.approve(id: "a", scope: .once), now: now) == nil, "second use rejected")
    g.register(ApprovalRequest(id: "b", summary: "s", details: "", expires: now.addingTimeInterval(30)))
    expect(g.admit(.approve(id: "b", scope: .once), now: now.addingTimeInterval(31)) == nil, "expired")
    g.register(ApprovalRequest(id: "c", summary: "s", details: "", expires: now.addingTimeInterval(30)))
    g.withdraw(id: "c")
    expect(g.admit(.approve(id: "c", scope: .once), now: now) == nil, "withdrawn")
    g.register(ApprovalRequest(id: "d", summary: "s", details: "", expires: now.addingTimeInterval(30)))
    expect(g.admit(.deny(id: "d"), now: now) == .deny(id: "d"), "deny")
    expect(g.admit(.approve(id: "d", scope: .once), now: now) == nil, "approve after deny")
}

await test("gate: thumbnail requests are rate limited") {
    let now = Date()
    var g = CommandGate()
    expect(g.admit(.requestThumbnail, now: now) == .requestThumbnail, "first")
    expect(g.admit(.requestThumbnail, now: now.addingTimeInterval(0.05)) == nil, "too soon")
    expect(g.admit(.requestThumbnail, now: now.addingTimeInterval(1.5)) == .requestThumbnail, "later")
}

// MARK: - Stores

await test("stores: identity and trusted phones persist") {
    let store = InMemorySecretStore()
    let a = try BridgeIdentity.loadOrCreate(store)
    let b = try BridgeIdentity.loadOrCreate(store)
    expect(a.rawRepresentation == b.rawRepresentation, "identity stable")
    let t = TrustedPhones(store: store)
    try t.add(Data([1])); try t.add(Data([1])); try t.add(Data([2]))
    expect(t.all() == [Data([1]), Data([2])], "deduped")
    try t.remove(Data([1]))
    expect(!t.contains(Data([1])) && t.contains(Data([2])), "removed")
}

// MARK: - Loopback

func loopbackServer(_ store: SecretStore = InMemorySecretStore()) async throws -> BridgeServer {
    var config = BridgeServer.Configuration()
    config.advertise = false
    config.loopbackOnly = true
    config.hostName = "127.0.0.1"
    let server = BridgeServer(identity: try BridgeIdentity.loadOrCreate(store), store: store, configuration: config)
    try await server.start()
    return server
}

var clientConfig: BridgeClient.Configuration {
    var c = BridgeClient.Configuration()
    c.useBonjour = false
    c.loopbackOnly = true
    c.minBackoff = 0.05
    c.maxBackoff = 0.2
    return c
}

await test("loopback: pair, connect, exchange commands and messages on 127.0.0.1") {
    let server = try await loopbackServer()
    let sIn = Inbox(server.events)
    let payload = await server.startPairing(ttl: 30)
    expect(payload.port != 0, "listening port")
    let parsed = try PairingPayload(url: payload.url)
    let phoneKey = BridgeKey()
    let started = Date()
    let mac = try await BridgeClient.pair(payload: parsed, identity: phoneKey, configuration: clientConfig)
    await expectAsync(await sIn.next(where: { if case .paired = $0 { return true }; return false }) != nil, "server saw pairing")

    let client = BridgeClient(identity: phoneKey, mac: mac, configuration: clientConfig)
    let cIn = Inbox(client.events)
    await client.start()
    await expectAsync(await cIn.next(where: { $0 == .state(.connected) }) != nil, "client connected")
    await expectAsync(await sIn.next(where: { if case .connected = $0 { return true }; return false }) != nil, "server connected")
    print("    pair + connect took \(Int(Date().timeIntervalSince(started) * 1000)) ms")

    // Phone → Mac.
    let t0 = Date()
    await expectAsync(await client.send(.ask(text: "what's on screen?")), "send ask")
    let ask = await sIn.next(where: { if case .command = $0 { return true }; return false })
    if case let .command(cmd, _)? = ask { expect(cmd == .ask("what's on screen?"), "ask delivered") } else { expect(false, "ask delivered") }
    print("    ask round trip \(String(format: "%.1f", Date().timeIntervalSince(t0) * 1000)) ms")

    // Mac → phone.
    await server.send(.status(state: .thinking, text: "Looking"))
    await expectAsync(await cIn.next(where: { $0 == .message(.status(state: .thinking, text: "Looking")) }) != nil, "status delivered")

    // Approval flow: phone may approve only the pending id.
    // Whole seconds: Date ↔ unix-seconds conversion can be off by one ulp, which breaks `==`.
    let req = ApprovalRequest(id: "ap-1", summary: "Send message", details: "to Bob",
                              expires: Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 30).rounded()))
    await server.send(.approvalRequest(req))
    await expectAsync(await cIn.next(where: { $0 == .message(.approvalRequest(req)) }) != nil, "approval delivered")
    await client.send(.approve(id: "forged", scope: .once))
    await client.send(.approve(id: "ap-1", scope: .once))
    let approval = await sIn.next(where: { if case .command = $0 { return true }; return false })
    if case let .command(cmd, _)? = approval { expect(cmd == .approveOnce(id: "ap-1"), "only the pending id approved") } else { expect(false, "approval") }

    // Thumbnail only after a request.
    await server.send(.screenThumbnail(jpeg: Data([1, 2, 3]), takenAt: Date()))
    await client.send(.requestThumbnail)
    await expectAsync(await sIn.next(where: { $0 == .command(.requestThumbnail, device: fingerprint(phoneKey.publicKey.rawRepresentation)) }) != nil, "thumbnail requested")
    let shot = MacMessage.screenThumbnail(jpeg: Data(repeating: 7, count: 100_000), takenAt: Date(timeIntervalSince1970: 1_800_000_000))
    await server.send(shot)
    let received = await cIn.next(where: { if case .message(.screenThumbnail) = $0 { return true }; return false })
    expect(received == .message(shot), "only the requested thumbnail arrives (unrequested one was withheld)")

    // Stop.
    await client.send(.stop)
    await expectAsync(await sIn.next(where: { if case .command(.stop, _) = $0 { return true }; return false }) != nil, "stop delivered")

    await client.stop()
    await server.stop()
}

await test("loopback: client reconnects after the connection drops") {
    let store = InMemorySecretStore()
    let server = try await loopbackServer(store)
    let sIn = Inbox(server.events)
    let payload = await server.startPairing()
    let phoneKey = BridgeKey()
    let mac = try await BridgeClient.pair(payload: payload, identity: phoneKey, configuration: clientConfig)
    let client = BridgeClient(identity: phoneKey, mac: mac, configuration: clientConfig)
    let cIn = Inbox(client.events)
    await client.start()
    await expectAsync(await cIn.next(where: { $0 == .state(.connected) }) != nil, "connected")
    try await server.revoke(phoneKey: Data()) // no-op revoke of unknown key keeps the phone
    // Drop every connection server-side by revoking and re-trusting the phone.
    try await server.revoke(phoneKey: phoneKey.publicKey.rawRepresentation)
    await expectAsync(await cIn.next(where: { if case .state(.disconnected) = $0 { return true }; return false }) != nil, "dropped")
    try TrustedPhones(store: store).add(phoneKey.publicKey.rawRepresentation)
    await expectAsync(await cIn.next(where: { $0 == .state(.connected) }) != nil, "reconnected with backoff")
    await client.send(.stop)
    await expectAsync(await sIn.next(where: { if case .command(.stop, _) = $0 { return true }; return false }) != nil, "works after reconnect")
    await client.stop()
    await server.stop()
}

await test("loopback: wrong code is refused and unpaired phones are dropped") {
    let server = try await loopbackServer()
    var payload = await server.startPairing()
    let real = payload.code
    payload.code = real == "000000" ? "000001" : "000000"
    do {
        _ = try await BridgeClient.pair(payload: payload, identity: BridgeKey(), configuration: clientConfig)
        expect(false, "pairing with wrong code should fail")
    } catch {
        expect(error as? BridgeError == .pairingCodeMismatch, "wrong code → pairingCodeMismatch (got \(error))")
    }

    // A stranger who never paired tries to resume: dropped, never connected.
    let stranger = BridgeClient(identity: BridgeKey(), mac: PairedMac(payload), configuration: clientConfig)
    let stIn = Inbox(stranger.events)
    await stranger.start()
    let event = await stIn.next(timeout: 1, where: { $0 == .state(.connected) || { if case .state(.disconnected) = $0 { return true }; return false }($0) })
    expect(event != nil && event != .state(.connected), "stranger dropped")
    await stranger.stop()
    let devices = await server.connectedDevices
    expect(devices.isEmpty, "no connected devices")

    // An expired payload is refused locally before connecting.
    var expired = payload
    expired.expires = Date().addingTimeInterval(-1)
    do {
        _ = try await BridgeClient.pair(payload: expired, identity: BridgeKey(), configuration: clientConfig)
        expect(false, "expired should fail")
    } catch { expect(error as? BridgeError == .pairingExpired, "expired payload") }

    // The Mac's window closes after too many wrong codes, even for the right code afterwards.
    let server2 = try await loopbackServer()
    var p2 = await server2.startPairing()
    let right = p2.code
    for _ in 0..<5 {
        p2.code = right == "999999" ? "999998" : "999999"
        _ = try? await BridgeClient.pair(payload: p2, identity: BridgeKey(), configuration: clientConfig)
    }
    p2.code = right
    do {
        _ = try await BridgeClient.pair(payload: p2, identity: BridgeKey(), configuration: clientConfig)
        expect(false, "window should be closed")
    } catch { expect(true, "closed") }
    await server.stop()
    await server2.stop()
}

print("\n\(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
