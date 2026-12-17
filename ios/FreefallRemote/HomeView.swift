import FFBridge
import SwiftUI

/// Status island, last answer, ask box with hold-to-talk, and a big Stop.
struct HomeView: View {
    @Environment(RemoteModel.self) private var model
    @State private var speech = HoldToTalk()
    @State private var draft = ""
    @State private var confirmUnpair = false
    @FocusState private var typing: Bool

    var body: some View {
        ZStack {
            FF.obsidian.ignoresSafeArea()
            VStack(spacing: 16) {
                header
                StatusIsland(state: model.macState, text: model.statusText, link: model.link)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !model.transcript.isEmpty {
                            Label12(text: "You asked")
                            Text(model.transcript).font(FF.sans(15)).foregroundStyle(FF.muted)
                        }
                        Label12(text: "Answer")
                        Text(model.lastAnswer.isEmpty ? "Ask about anything on your Mac's screen." : model.lastAnswer)
                            .font(FF.sans(19))
                            .foregroundStyle(model.lastAnswer.isEmpty ? FF.slate : FF.frost)
                            .textSelection(.enabled)
                        if let error = model.lastError ?? speech.unavailableReason {
                            Text(error).font(FF.sans(13)).foregroundStyle(FF.error)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                askBar
                stopButton
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .confirmationDialog("Unpair this iPhone?", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) { model.unpair() }
        }
    }

    private var header: some View {
        HStack {
            Text("freefall.").font(FF.sans(20, .bold)).foregroundStyle(FF.frost)
            Spacer()
            Menu {
                if let mac = model.paired { Text(mac.serviceName) }
                Button("Unpair", role: .destructive) { confirmUnpair = true }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 20)).foregroundStyle(FF.muted)
            }
        }
    }

    private var askBar: some View {
        HStack(spacing: 10) {
            TextField("", text: $draft, prompt: Text(speech.isRecording ? "Listening…" : "Ask Freefall").foregroundStyle(FF.slate),
                      axis: .vertical)
                .lineLimit(1...4)
                .font(FF.sans(16))
                .foregroundStyle(FF.frost)
                .focused($typing)
                .submitLabel(.send)
                .onSubmit(sendDraft)
            if !draft.isEmpty {
                Button(action: sendDraft) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 30)).foregroundStyle(FF.periwinkle)
                }
                .accessibilityLabel("Send")
            }
            TalkButton(speech: speech) { text in model.ask(text) }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(FF.graphite, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(speech.isRecording ? FF.periwinkle : FF.border))
        .onChange(of: speech.transcript) { _, text in if speech.isRecording { draft = text } }
    }

    private var stopButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            model.stop()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "stop.fill")
                Text("STOP").font(FF.mono(18, .bold)).tracking(2)
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .foregroundStyle(FF.obsidian)
            .background(FF.error, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(model.link != .connected)
        .opacity(model.link == .connected ? 1 : 0.4)
        .accessibilityHint("Stops whatever Freefall is doing on your Mac")
    }

    private func sendDraft() {
        model.ask(draft)
        draft = ""
        typing = false
    }
}

/// Press and hold to talk; release to send.
struct TalkButton: View {
    let speech: HoldToTalk
    let onText: (String) -> Void
    @State private var pressed = false

    var body: some View {
        Image(systemName: speech.isRecording ? "waveform" : "mic.fill")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(speech.isRecording ? FF.obsidian : FF.periwinkle)
            .frame(width: 44, height: 44)
            .background(speech.isRecording ? FF.periwinkle : FF.elevated, in: Circle())
            .scaleEffect(pressed ? 1.12 : 1)
            .animation(.spring(duration: 0.2), value: pressed)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pressed else { return }
                        pressed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        Task {
                            // First use shows the permission prompts; afterwards this returns at once.
                            if await speech.authorize(), pressed { speech.start() }
                        }
                    }
                    .onEnded { _ in
                        pressed = false
                        Task {
                            let text = await speech.finish()
                            if !text.trimmingCharacters(in: .whitespaces).isEmpty { onText(text) }
                        }
                    }
            )
            .accessibilityLabel("Hold to talk")
    }
}

/// The Mac's state, mirrored: a dot and the state in mono caps.
struct StatusIsland: View {
    let state: BridgeState
    let text: String
    let link: RemoteModel.Link

    private var label: String {
        switch link {
        case .connected: return state.rawValue.uppercased()
        case .connecting: return "CONNECTING"
        case .offline: return "OFFLINE"
        case .unpaired: return "NOT PAIRED"
        }
    }

    private var color: Color {
        link == .connected ? FF.color(for: state) : (link == .connecting ? FF.muted : FF.error)
    }

    var body: some View {
        HStack(spacing: 12) {
            PulseDot(color: color, pulsing: link == .connected && state != .idle)
            Text(label).font(FF.mono(13, .bold)).tracking(1.6).foregroundStyle(FF.frost)
            if link == .connected, !text.isEmpty {
                Text(text).font(FF.sans(13)).foregroundStyle(FF.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .background(Color.black, in: Capsule())
        .overlay(Capsule().strokeBorder(FF.border))
        .animation(.easeOut(duration: 0.2), value: label)
        .accessibilityElement(children: .combine)
    }
}

struct PulseDot: View {
    let color: Color
    let pulsing: Bool
    @State private var on = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .shadow(color: color.opacity(0.8), radius: on ? 6 : 2)
            .opacity(pulsing && on ? 0.55 : 1)
            .onAppear { withAnimation(.easeInOut(duration: 0.8).repeatForever()) { on = true } }
    }
}
