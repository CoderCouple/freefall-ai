# Phone bridge (FFBridge)

How the iPhone companion, Freefall Remote, talks to the Mac. The code is in `Sources/FFBridge`, the tests are in `Tests/FFBridgeTests` (`swift build && .build/debug/FFBridgeTests`), and the app is in `ios/`. This implements section 11 of ARCHITECTURE.md.

## Shape

```text
iPhone (BridgeClient actor)  ── one TCP connection, LAN only ──  Mac (BridgeServer actor)
   AsyncStream<Event>            length-prefixed frames            AsyncStream<Event>
                                  ChaCha20-Poly1305                 → BridgeCommand → Session
```

- **Discovery:** the Mac advertises `_freefall._tcp` over Bonjour. The phone connects to the service by name. If that fails it falls back to the host and port in the QR code.
- **Speed:** there is one persistent connection, Nagle is off (`noDelay`) and nothing polls. The Mac pushes each status, transcript, answer and approval as soon as it happens. Messages are compact JSON of a few dozen bytes. Thumbnails are raw JPEG bytes with a 9-byte header, not base64. On loopback, an `ask` arrives in about 2 ms (see the test output).
- **Liveness:** TCP keepalive is on. The phone sends a ping every 15 s, and if it hears nothing for 35 s it drops the connection and reconnects. Reconnects use exponential backoff from 0.25 s to 8 s with jitter. `reconnectNow()` skips the wait, and the app calls it when it comes back to the foreground.

## Wire protocol (version 1)

Frame = `u32 big-endian length` + payload. After the handshake, payload = `u64 counter` + ciphertext + 16-byte tag. Plaintext = one tag byte + body: `0` is JSON `{"t": type, …}`, `1` is a thumbnail (`f64 takenAt` + JPEG).

| Mac → phone | Fields |
|---|---|
| `status` | `state` (listening, thinking, guiding, executing, approval, idle), `text` |
| `transcript` | `text`, `final` |
| `answer` | `speech` |
| `approvalRequest` | `id`, `summary`, `details`, `expires` (unix seconds) |
| `screenThumbnail` | binary; sent only after a `requestThumbnail` |
| `error` | `message` |
| `pong` | reply to `ping` |

| Phone → Mac | Fields |
|---|---|
| `ask` | `text` |
| `approve` | `id`, `scope` (only `once` exists) |
| `deny` | `id` |
| `stop`, `requestThumbnail`, `ping` | none |

Frame limits: phone to Mac 64 KiB, Mac to phone 8 MiB. A larger length drops the connection.

## Pairing and keys

Each device has a long-term X25519 key in the Keychain (`KeychainSecretStore`: this device only, readable after first unlock).

1. When the user starts pairing on the Mac, it opens a **pairing window**: a random 6-digit code, a 2-minute expiry and 5 attempts. It then shows `freefall://pair?v=1&n=<service>&h=<host>&p=<port>&k=<mac public key>&c=<code>&e=<expiry>` as a QR code and shows the code as text.
2. The phone scans the QR code, displays the code and asks the user to confirm it matches the Mac. Opening the link from the Camera app works too.
3. Handshake (pure functions in `Handshake.swift`):
   - P → M: `ClientHello {v, mode: pair|resume, phone static pub, phone ephemeral pub}`
   - M → P: `ServerHello {v, mac ephemeral pub}`
   - Both sides compute `ee ‖ es ‖ se ‖ ss` (four X25519 agreements), then HKDF-SHA256 with salt = SHA-256 of the transcript (label, mode and all four public keys). This produces a phone→Mac key, a Mac→phone key and a confirmation key. In pair mode the confirmation key's `info` includes the pairing code.
   - P → M: `HMAC(confirm, "phone")`. The Mac checks it and drops the connection if it is wrong. In pair mode a wrong code also burns one attempt.
   - M → P: `HMAC(confirm, "mac")`. The phone checks it, which proves the Mac holds the private key from the QR code (and, when pairing, the same code).
4. On success the Mac stores the phone's public key in its trusted list and closes the window. The phone stores the Mac record (`PairedMac`). Later connections use `resume` mode: no code, and the Mac accepts only keys in its trusted list.

**Properties.** Nothing is trusted on first use: pairing needs both the QR code (which authenticates the Mac's key) and the matching code (which authenticates the phone to the Mac). The ephemeral-ephemeral agreement gives forward secrecy. Each direction has its own key and a strictly increasing counter, and the receiver accepts only the exact next counter. Replayed, reordered, dropped or forged frames fail, and the connection is closed. The Mac sends nothing keyed before the phone proves the code, so an attacker cannot test codes offline. Online guessing is capped at 5 tries per window. The handshake must finish within 5 s.

## Safety on the Mac

The Mac treats every phone message as untrusted input. The app only receives `BridgeCommand`s that have passed `CommandGate`:

- **`stop`** is always allowed and must cancel the current turn tree (ARCHITECTURE §5).
- **`ask`** has control characters stripped, is trimmed, is capped at 2,000 characters, and empty asks are dropped. The app must run it through the normal session and the full safety pipeline (§6) like a typed question. A phone ask gets no extra privileges.
- **`approve`** is accepted only for an id that the Mac itself sent in an `approvalRequest`, only before that request's `expires`, and only once. The only scope is `once`, and any other scope fails to decode. A late, forged or replayed approval is dropped. When the Mac resolves a request itself (on screen, by voice or by timeout) it calls `withdrawApproval(id:)`. An expired request counts as denied.
- **`deny`** only applies to a pending id.
- **`requestThumbnail`** is limited to one per second. `BridgeServer` sends a `screenThumbnail` only to a phone that asked since the last one, so a bug on the Mac cannot stream the screen.
- Connections that are unpaired or use the wrong key are dropped during the handshake, before any command is read. `revoke(phoneKey:)` removes a phone and closes its connections.

## Wiring into the Mac app (not done yet)

```swift
let store = KeychainSecretStore()
let server = BridgeServer(identity: try BridgeIdentity.loadOrCreate(store), store: store)
try await server.start()
let payload = await server.startPairing()          // render payload.url as a QR (CIFilter.qrCodeGenerator), show payload.code
for await event in server.events {
    if case let .command(cmd, _) = event { /* .stop → cancel turn; .ask → session.ask; .approveOnce/.deny → approvals */ }
}
await server.send(.status(state: .thinking, text: "…"))   // from the event bus
```

`swift run FFBridgeDemo` runs a stand-in Mac that prints a pairing link and plays a scripted session, for working on the phone app.

## Limitations

- Local network only. Remote access (a relay or a VPN like Tailscale) is future work, and the end-to-end encryption above would carry over unchanged.
- iOS suspends the app soon after it goes to the background, which closes the connection. Approval notifications are local and only fire during the first moments in the background. Reliable background alerts would need push, and therefore a server, which Freefall deliberately does not have.
- The phone does not queue commands while offline, so a stale approve can never fire later.
- Pairing makes one extra connection: the pairing connection closes and the client reconnects in resume mode, which takes about 1 RTT.
- iOS asks for Local Network permission on first connect. macOS 15 may prompt the Mac app as well.
