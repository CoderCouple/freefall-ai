import CoreGraphics
import FFBridge
import Foundation
import ImageIO
import UniformTypeIdentifiers

// A stand-in Mac for developing the iPhone app before the bridge is wired into Freefall:
//   swift run FFBridgeDemo [--host 127.0.0.1] [--port 52000]
// Prints a pairing link (open it on the phone or paste it), then plays a short scripted session:
// status changes, an answer, an approval request, and a thumbnail whenever the phone asks.
// Keys live in memory only, so every run needs a fresh pairing.

let args = CommandLine.arguments
func option(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }

var config = BridgeServer.Configuration()
config.hostName = option("--host")
config.port = option("--port").flatMap(UInt16.init) ?? 0
let store = InMemorySecretStore()
let server = BridgeServer(identity: try BridgeIdentity.loadOrCreate(store), store: store, configuration: config)
try await server.start()
let payload = await server.startPairing(ttl: 600)
print("Freefall bridge demo listening on port \(await server.port) as \(server.serviceName)")
print("Pairing code: \(payload.code)")
print("PAIR_URL \(payload.url)")
fflush(stdout)

func thumbnail() -> Data {
    let w = 640, h = 400
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: 0.04, green: 0.05, blue: 0.06, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.12, blue: 0.15, alpha: 1))
    ctx.fill(CGRect(x: 40, y: 40, width: 560, height: 300))
    ctx.setFillColor(CGColor(srgbRed: 0.55, green: 0.60, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 380, y: 260, width: 120, height: 36))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
    CGImageDestinationFinalize(dest)
    return out as Data
}

func script() async {
    func step(_ seconds: Double, _ message: MacMessage) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        await server.send(message)
    }
    await step(0.5, .status(state: .listening, text: "Hold ⌥ to ask"))
    await step(1, .transcript(text: "how do I share this document?", isFinal: true))
    await step(0.3, .status(state: .thinking, text: "Reading the window"))
    await step(1, .status(state: .guiding, text: "Pointing at Share"))
    await step(0.2, .answer(speech: "Click the Share button at the top right, then choose Copy Link."))
    await step(4, .status(state: .approval, text: "Waiting for you"))
    await server.send(.approvalRequest(ApprovalRequest(id: UUID().uuidString, summary: "Send the link to Bob in Messages",
                                                       details: "Messages › Bob › type link › Return", expires: Date().addingTimeInterval(90))))
}

for await event in server.events {
    print("event: \(event)")
    fflush(stdout)
    switch event {
    case .connected: Task { await script() }
    case .command(.requestThumbnail, _): await server.send(.screenThumbnail(jpeg: thumbnail(), takenAt: Date()))
    case let .command(.ask(text), _):
        await server.send(.status(state: .thinking, text: "Thinking"))
        await server.send(.answer(speech: "You asked: \(text)"))
        await server.send(.status(state: .idle, text: ""))
    case let .command(.approveOnce(id), _), let .command(.deny(id), _):
        await server.withdrawApproval(id: id)
        await server.send(.status(state: .executing, text: "Sending"))
    case .command(.stop, _): await server.send(.status(state: .idle, text: "Stopped"))
    default: break
    }
}
