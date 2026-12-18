import FFBridge
import SwiftUI

/// Scan the QR on the Mac, check the 6-digit code matches, pair.
struct PairView: View {
    @Environment(RemoteModel.self) private var model
    var initialPayload: PairingPayload?

    @State private var payload: PairingPayload?
    @State private var pasted = ""
    @State private var error: String?
    @State private var pairing = false

    var body: some View {
        ZStack {
            FF.obsidian.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("freefall.").font(FF.sans(28, .bold)).foregroundStyle(FF.frost)
                    Text("Pair with your Mac").font(FF.sans(17)).foregroundStyle(FF.muted)
                }
                if let payload {
                    confirm(payload)
                } else {
                    scan
                }
                if let message = error ?? model.lastError {
                    Text(message).font(FF.sans(14)).foregroundStyle(FF.error)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
        }
        .onAppear { if payload == nil { payload = initialPayload } }
        .onChange(of: initialPayload) { _, new in if let new { payload = new } }
    }

    private var scan: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label12(text: "Step 1 · Scan")
            Group {
                if QRScanner.isAvailable {
                    QRScanner { code in accept(code) }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "camera").font(.system(size: 28)).foregroundStyle(FF.slate)
                        Text("No camera. Paste the pairing link below.").font(FF.sans(14)).foregroundStyle(FF.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(FF.carbon)
                }
            }
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(FF.border))

            Text("On your Mac, start phone pairing in Freefall and scan the QR code it shows.")
                .font(FF.sans(14)).foregroundStyle(FF.muted)

            HStack {
                TextField("", text: $pasted, prompt: Text("freefall://pair?…").foregroundStyle(FF.slate))
                    .font(FF.mono(13))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(FF.frost)
                Button("Use") { accept(pasted) }
                    .font(FF.sans(15, .semibold))
                    .disabled(pasted.isEmpty)
            }
            .padding(12)
            .background(FF.graphite, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func confirm(_ payload: PairingPayload) -> some View {
        Card {
            Label12(text: "Step 2 · Confirm the code")
            Text(spaced(payload.code))
                .font(FF.mono(40, .bold))
                .foregroundStyle(FF.glacier)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            Text("Does your Mac show the same code? Only pair if it does.")
                .font(FF.sans(15)).foregroundStyle(FF.frost)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = Int(payload.expires.timeIntervalSince(context.date))
                Text(left > 0 ? "Expires in \(left / 60):\(String(format: "%02d", left % 60))" : "Expired. Show a new code on your Mac.")
                    .font(FF.mono(12)).foregroundStyle(left > 15 ? FF.slate : FF.warning)
            }
            HStack(spacing: 12) {
                Button {
                    self.payload = nil
                    error = nil
                } label: {
                    Text("Cancel").frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.plain)
                .foregroundStyle(FF.frost)
                .background(FF.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                Button {
                    Task { await pair(payload) }
                } label: {
                    Group {
                        if pairing { ProgressView().tint(FF.obsidian) } else { Text("Codes match · Pair") }
                    }
                    .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.plain)
                .foregroundStyle(FF.obsidian)
                .background(FF.periwinkle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .disabled(pairing)
            }
            .font(FF.sans(16, .semibold))
        }
    }

    private func spaced(_ code: String) -> String {
        "\(code.prefix(3)) \(code.suffix(3))"
    }

    private func accept(_ string: String) {
        do {
            let p = try PairingPayload(url: string)
            guard !p.isExpired() else { error = "That code has expired. Show a new one on your Mac."; return }
            payload = p
            error = nil
        } catch {
            self.error = "That isn't a Freefall pairing code."
        }
    }

    private func pair(_ payload: PairingPayload) async {
        pairing = true
        defer { pairing = false }
        do {
            try await model.pair(payload)
        } catch BridgeError.pairingCodeMismatch {
            error = "The Mac rejected the code. Start pairing again on your Mac."
            self.payload = nil
        } catch BridgeError.pairingExpired {
            error = "The code expired. Show a new one on your Mac."
            self.payload = nil
        } catch {
            self.error = "Couldn't reach your Mac. Same Wi-Fi? Local Network access allowed?"
        }
    }
}
