import AppKit
import Combine
import CoreImage.CIFilterBuiltins
import FFBridge
import FreefallCore
import SwiftUI

/// Runs the encrypted phone bridge inside the Mac app: mirrors what Freefall is doing to the
/// paired iPhone, and hands the phone's commands (already checked by CommandGate) to the
/// normal session. A phone ask gets no more power than a typed question.
@MainActor
final class PhoneBridge: ObservableObject {
    static let shared = PhoneBridge()

    @Published private(set) var pairing: PairingPayload?
    @Published private(set) var connected: [String] = []
    @Published private(set) var justPaired: String?
    @Published private(set) var problem: String?

    var onAsk: ((String) -> Void)?
    var onStop: (() -> Void)?

    private var server: BridgeServer?
    private var watch: AnyCancellable?
    private var capturing = false

    func start() async {
        guard server == nil else { return }
        do {
            let store = KeychainSecretStore(service: "ai.freefall.bridge")
            let s = BridgeServer(identity: try BridgeIdentity.loadOrCreate(store), store: store)
            try await s.start()
            server = s
            Task { for await e in s.events { self.handle(e) } }
            mirrorActivity()
        } catch {
            problem = "Couldn’t start the phone bridge: \(error.localizedDescription)"
            Log.voiceError(problem!)
        }
    }

    func beginPairing() async {
        if server == nil { await start() }
        guard let server else { return }
        justPaired = nil
        pairing = await server.startPairing()
    }

    func cancelPairing() {
        pairing = nil
        Task { await server?.cancelPairing() }
    }

    /// Agent approvals also go to the phone; the gate only accepts an answer for this id before it expires.
    func requestApproval(id: String, summary: String, details: String, expires: Date) {
        send(.approvalRequest(ApprovalRequest(id: id, summary: summary, details: details, expires: expires)))
    }

    /// Answered on the Mac (or timed out): the phone can no longer answer it.
    func withdraw(approvalID: String) {
        Task { await server?.withdrawApproval(id: approvalID) }
    }

    func send(_ m: MacMessage) {
        guard let server, !connected.isEmpty else { return }
        Task { await server.send(m) }
    }

    private func handle(_ e: BridgeServer.Event) {
        switch e {
        case .paired(let device):
            justPaired = device
            pairing = nil
        case .connected(let device):
            if !connected.contains(device) { connected.append(device) }
            // Bring a newly connected phone up to date straight away.
            let a = Activity.shared
            send(.status(state: Self.state(a.state), text: a.text))
        case .disconnected(let device):
            connected.removeAll { $0 == device }
        case .command(let cmd, _):
            switch cmd {
            case .stop: onStop?()
            case .ask(let text): onAsk?(text)
            case .requestThumbnail: sendThumbnail()
            case .approveOnce(let id): AgentRunner.shared.phoneApproval(id: id, ok: true); AgentGuard.shared.resolve(id: id, allow: true)
            case .deny(let id): AgentRunner.shared.phoneApproval(id: id, ok: false); AgentGuard.shared.resolve(id: id, allow: false)
            }
        }
    }

    /// The island's state is the phone's state: one source of truth.
    private func mirrorActivity() {
        let a = Activity.shared
        watch = a.$state.combineLatest(a.$text)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .throttle(for: .milliseconds(80), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] state, text in
                self?.send(.status(state: Self.state(state), text: text))
                if case .error = state { self?.send(.error(message: text)) }
            }
    }

    static func state(_ s: Activity.State) -> BridgeState {
        switch s {
        case .idle, .error: return .idle
        case .listening: return .listening
        case .thinking: return .thinking
        case .guiding, .answering: return .guiding
        case .executing: return .executing
        case .approval: return .approval
        }
    }

    /// Only ever in reply to the phone asking; the bridge refuses to send unrequested screens.
    /// The phone's live view asks for each frame; one capture at a time, so a slow Mac drops
    /// frames instead of queueing them.
    private func sendThumbnail() {
        guard !capturing else { return }
        capturing = true
        Task {
            defer { capturing = false }
            guard let jpeg = try? await ScreenReader.frame() else { return }
            send(.screenThumbnail(jpeg: jpeg, takenAt: Date()))
        }
    }
}

// MARK: - Pair window

enum PairWindow {
    @MainActor private static var window: NSWindow?

    /// `copyLink` is for development (`--pair`): it puts the link on the clipboard so a
    /// simulator can be paired from the command line.
    @MainActor static func show(copyLink: Bool = false) {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 560),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.backgroundColor = Brand.obsidian
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: PairView(bridge: PhoneBridge.shared))
            window = w
        }
        window?.showInFront()
        Task {
            await PhoneBridge.shared.beginPairing()
            if copyLink, let url = PhoneBridge.shared.pairing?.url {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
            }
        }
    }
}

struct PairView: View {
    @ObservedObject var bridge: PhoneBridge
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 18) {
            Text("Pair your iPhone").font(.system(size: 22, weight: .semibold)).foregroundColor(Color(Brand.frost))
                .padding(.top, 34)
            if let device = bridge.justPaired {
                Spacer()
                Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundColor(Color(NSColor(hex: 0x34D399)))
                Text("Paired").font(.system(size: 18, weight: .semibold)).foregroundColor(Color(Brand.frost))
                Text("iPhone \(device.prefix(8)) can now ask, stop and see what Octopod is doing.")
                    .font(.system(size: 13)).foregroundColor(Color(NSColor(hex: 0x9CA3AF))).multilineTextAlignment(.center)
                Spacer()
            } else if let p = bridge.pairing {
                Text("Open Octopod Remote on your iPhone and scan this code.")
                    .font(.system(size: 13)).foregroundColor(Color(NSColor(hex: 0x9CA3AF))).multilineTextAlignment(.center)
                if let qr = Self.qr(p.url) {
                    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 230, height: 230)
                        .padding(14).background(RoundedRectangle(cornerRadius: 16).fill(Color.white))
                }
                VStack(spacing: 6) {
                    Text("Check that the phone shows this code").font(.system(size: 12)).foregroundColor(Color(Brand.slate))
                    Text(p.code.map(String.init).joined(separator: " "))
                        .font(.system(size: 30, weight: .semibold, design: .monospaced)).foregroundColor(Color(Brand.periwinkle))
                }
                let left = max(0, Int(p.expires.timeIntervalSince(now)))
                Text(left > 0 ? "Expires in \(left / 60):\(String(format: "%02d", left % 60))" : "Expired")
                    .font(.system(size: 12, design: .monospaced)).foregroundColor(Color(Brand.slate))
                if left == 0 {
                    Button("New code") { Task { await bridge.beginPairing() } }.buttonStyle(PillButton(primary: true))
                } else {
                    // For the iOS Simulator (no camera) or pairing by pasting the link.
                    Button("Copy link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(p.url, forType: .string)
                    }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundColor(Color(Brand.glacier))
                }
            } else if let problem = bridge.problem {
                Spacer()
                Text(problem).font(.system(size: 13)).foregroundColor(Color(NSColor(hex: 0xFBBF24))).multilineTextAlignment(.center)
                Spacer()
            } else {
                Spacer(); ProgressView(); Spacer()
            }
            Text("Your iPhone and Mac must be on the same Wi-Fi. The link is end-to-end encrypted and never leaves your network.")
                .font(.system(size: 11)).foregroundColor(Color(Brand.slate)).multilineTextAlignment(.center)
                .padding(.bottom, 24)
        }
        .padding(.horizontal, 32)
        .frame(width: 440, height: 560)
        .background(Color(Brand.obsidian))
        .preferredColorScheme(.dark)
        .onReceive(tick) { now = $0 }
    }

    static func qr(_ text: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
