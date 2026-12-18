import FFBridge
import Foundation
import Observation
import UIKit
import UserNotifications

/// App state. Owns the one `BridgeClient` and mirrors what the Mac pushes.
@MainActor
@Observable
final class RemoteModel {
    enum Link: Equatable {
        case unpaired, connecting, connected, offline(String?)
    }

    private(set) var paired: PairedMac?
    private(set) var link: Link = .unpaired
    private(set) var macState: BridgeState = .idle
    private(set) var statusText = ""
    private(set) var transcript = ""
    private(set) var lastAnswer = ""
    private(set) var approval: ApprovalRequest?
    private(set) var thumbnail: UIImage?
    private(set) var thumbnailTakenAt: Date?
    private(set) var awaitingThumbnail = false
    var lastError: String?
    /// Bumped when an approval arrives so the UI can switch to it.
    private(set) var approvalArrivals = 0

    private let store = KeychainSecretStore(service: "dev.freefall.remote")
    private var identity: BridgeKey?
    private var client: BridgeClient?
    private var listenTask: Task<Void, Never>?
    private var isActive = true

    init() {
        do { identity = try BridgeIdentity.loadOrCreate(store) } catch { lastError = "Keychain unavailable: \(error)" }
        paired = PairedMac.load(store)
        #if DEBUG
        // Development only: `xcrun simctl launch booted dev.freefall.remote -autoPair "freefall://pair?…"`
        // pairs with FFBridgeDemo without the camera or the confirm screen.
        if let url = UserDefaults.standard.string(forKey: "autoPair"), let payload = try? PairingPayload(url: url),
           payload.macPublicKey != paired?.macPublicKey {
            Task { do { try await pair(payload) } catch { lastError = "Auto-pair failed: \(error)" } }
            return
        }
        #endif
        if paired != nil { connect() }
    }

    // MARK: Pairing

    func pair(_ payload: PairingPayload) async throws {
        guard let identity else { throw BridgeError.notPaired }
        let mac = try await BridgeClient.pair(payload: payload, identity: identity)
        try mac.save(store)
        paired = mac
        connect()
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func unpair() {
        disconnect()
        try? PairedMac.forget(store)
        paired = nil
        link = .unpaired
        approval = nil
        thumbnail = nil
        lastAnswer = ""
    }

    // MARK: Connection

    private func connect() {
        guard let identity, let paired else { return }
        disconnect()
        let client = BridgeClient(identity: identity, mac: paired)
        self.client = client
        link = .connecting
        listenTask = Task { [weak self] in
            for await event in client.events {
                self?.handle(event)
            }
        }
        Task { await client.start() }
    }

    private func disconnect() {
        listenTask?.cancel()
        listenTask = nil
        if let client { Task { await client.stop() } }
        client = nil
    }

    func scenePhaseChanged(active: Bool) {
        isActive = active
        if active, let client { Task { await client.reconnectNow() } }
    }

    private func handle(_ event: BridgeClient.Event) {
        switch event {
        case .state(.connecting): link = .connecting
        case .state(.connected): link = .connected; lastError = nil
        case let .state(.disconnected(reason)): link = .offline(reason)
        case let .message(message): handle(message)
        }
    }

    private func handle(_ message: MacMessage) {
        switch message {
        case let .status(state, text):
            macState = state
            statusText = text
        case let .transcript(text, _):
            transcript = text
        case let .answer(speech):
            lastAnswer = speech
        case let .approvalRequest(request):
            approval = request
            approvalArrivals += 1
            if !isActive { notify(request) }
        case let .screenThumbnail(jpeg, takenAt):
            thumbnail = UIImage(data: jpeg)
            thumbnailTakenAt = takenAt
            awaitingThumbnail = false
        case let .error(message):
            lastError = message
        case .pong:
            break
        }
    }

    // MARK: Commands

    private func send(_ message: PhoneMessage) {
        guard let client else { lastError = "Not connected"; return }
        Task {
            let sent = await client.send(message)
            if !sent { self.lastError = "Not connected to your Mac" }
        }
    }

    func ask(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transcript = trimmed
        send(.ask(text: trimmed))
    }

    func stop() { send(.stop) }

    func approve() {
        guard let approval, approval.expires > Date() else { return }
        send(.approve(id: approval.id, scope: .once))
        self.approval = nil
    }

    func deny() {
        guard let approval else { return }
        send(.deny(id: approval.id))
        self.approval = nil
    }

    func requestThumbnail() {
        awaitingThumbnail = true
        send(.requestThumbnail)
    }

    // MARK: Notifications

    /// Local notification while the app is in the background but still connected. iOS suspends
    /// the app shortly after backgrounding, so this only covers the first moments; push would
    /// need a server, which Freefall deliberately does not have.
    private func notify(_ request: ApprovalRequest) {
        let content = UNMutableNotificationContent()
        content.title = "Freefall needs approval"
        content.body = request.summary
        content.sound = .default
        let note = UNNotificationRequest(identifier: "approval-\(request.id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(note)
    }
}
