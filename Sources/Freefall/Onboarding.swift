import AppKit
import ApplicationServices
import AVFoundation
import Speech
import SwiftUI
import FreefallCore

/// Live permission state, re-checked every second while the guide is open so each tick
/// appears the moment the user flips the switch in System Settings.
@MainActor
final class SetupState: ObservableObject {
    enum Step: Int, CaseIterable { case welcome, model, accessibility, screen, voice, tryIt }

    @Published var step: Step = .welcome
    @Published var hasKey = Settings.shared.apiKey != nil
    @Published var accessibility = AXIsProcessTrusted()
    @Published var screen = CGPreflightScreenCaptureAccess()
    @Published var mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @Published var speech = SFSpeechRecognizer.authorizationStatus() == .authorized
    @Published var keyDraft = ""
    /// Screen Recording only takes effect after a relaunch; remember that it was granted mid-run.
    @Published var screenNeedsRestart = false

    private var timer: Timer?

    var allDone: Bool { hasKey && accessibility && screen && mic && speech }

    func startPolling() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stopPolling() { timer?.invalidate(); timer = nil }

    func refresh() {
        hasKey = Settings.shared.apiKey != nil
        accessibility = AXIsProcessTrusted()
        let s = CGPreflightScreenCaptureAccess()
        if s && !screen { screenNeedsRestart = true }
        screen = s
        mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        speech = SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    func isDone(_ s: Step) -> Bool {
        switch s {
        case .welcome: return step.rawValue > 0
        case .model: return hasKey
        case .accessibility: return accessibility
        case .screen: return screen
        case .voice: return mic && speech
        case .tryIt: return false
        }
    }

    func next() { if let n = Step(rawValue: step.rawValue + 1) { step = n } }
    func back() { if let p = Step(rawValue: step.rawValue - 1) { step = p } }
}

@MainActor
enum Onboarding {
    private static var window: NSWindow?
    private static let state = SetupState()
    static let seenKey = "onboardingCompleted"

    /// First launch, or whenever something Freefall needs is missing.
    static var isNeeded: Bool {
        !UserDefaults.standard.bool(forKey: seenKey) || Settings.shared.apiKey == nil
            || !AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess()
    }

    static func show() {
        state.refresh()
        // Jump to the first thing still missing, so returning users land where they left off.
        if UserDefaults.standard.bool(forKey: seenKey) || state.hasKey {
            state.step = SetupState.Step.allCases.first { $0 != .welcome && !state.isDone($0) } ?? .tryIt
        }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 620),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.backgroundColor = Brand.obsidian
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: OnboardingView(state: state, close: { close() }))
            window = w
        }
        state.startPolling()
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    static func close() {
        UserDefaults.standard.set(true, forKey: seenKey)
        state.stopPolling()
        window?.orderOut(nil)
    }

    static func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    /// Relaunches the app: Screen Recording permission only applies to a fresh process.
    static func restart() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }
}

// MARK: - Palette shortcuts

private extension Color {
    static let obsidian = Color(Brand.obsidian)
    static let carbon = Color(NSColor(hex: 0x13151A))
    static let graphite = Color(NSColor(hex: 0x1C1F26))
    static let elevated = Color(NSColor(hex: 0x272A33))
    static let border = Color(NSColor(hex: 0x30343E))
    static let periwinkle = Color(Brand.periwinkle)
    static let glacier = Color(Brand.glacier)
    static let frost = Color(Brand.frost)
    static let muted = Color(NSColor(hex: 0x9CA3AF))
    static let slate = Color(Brand.slate)
    static let success = Color(NSColor(hex: 0x34D399))
}

/// The logo mark as a SwiftUI shape, from the same geometry as the menu bar icon.
struct MarkShape: Shape {
    func path(in r: CGRect) -> Path {
        let s = min(r.width / 100, r.height / 115)
        var t = CGAffineTransform(translationX: r.midX - 50 * s, y: r.midY - 57.5 * s).scaledBy(x: s, y: s)
        return Path(Brand.mark.copy(using: &t)!)
    }
}

// MARK: - Window

struct OnboardingView: View {
    @ObservedObject var state: SetupState
    let close: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(Color.border).frame(width: 1)
            content
        }
        .frame(width: 920, height: 620)
        .background(Color.obsidian)
        .preferredColorScheme(.dark)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 26) {
            HStack(spacing: 12) {
                MarkShape().fill(Color.periwinkle).frame(width: 30, height: 34)
                (Text("freefall").foregroundColor(.frost) + Text(".").foregroundColor(.periwinkle))
                    .font(.system(size: 24, weight: .heavy))
            }
            .padding(.top, 20)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(SetupState.Step.allCases, id: \.self) { s in
                    stepRow(s)
                }
            }
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                Text("ONE APP, THREE MODES").font(.system(size: 10, weight: .semibold)).foregroundColor(.slate)
                HStack(spacing: 6) {
                    modeChip("Guide", active: true); modeChip("Live", active: false); modeChip("Agent", active: false)
                }
                Text("Switch any time. The conversation comes with you.")
                    .font(.system(size: 11)).foregroundColor(.slate)
            }
        }
        .padding(28)
        .frame(width: 290, alignment: .leading)
        .background(
            RadialGradient(colors: [Color(NSColor(hex: 0x1D2340)), .carbon], center: .topLeading, startRadius: 0, endRadius: 420)
        )
    }

    private func stepRow(_ s: SetupState.Step) -> some View {
        let current = s == state.step
        let done = state.isDone(s) && !current
        return Button { state.step = s } label: {
            HStack(spacing: 12) {
                ZStack {
                    if done {
                        Circle().fill(Color.periwinkle)
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy)).foregroundColor(.obsidian)
                    } else {
                        Circle().strokeBorder(current ? Color.periwinkle : Color.border, lineWidth: 1.5)
                        Text("\(s.rawValue + 1)").font(.system(size: 11, weight: .bold))
                            .foregroundColor(current ? .periwinkle : .slate)
                    }
                }
                .frame(width: 22, height: 22)
                Text(title(s)).font(.system(size: 13, weight: current ? .semibold : .regular))
                    .foregroundColor(current ? .frost : done ? .muted : .slate)
                Spacer()
            }
            .padding(.horizontal, 10).frame(height: 38)
            .background(RoundedRectangle(cornerRadius: 10).fill(current ? Color.periwinkle.opacity(0.10) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -10)
    }

    private func modeChip(_ t: String, active: Bool) -> some View {
        Text(t).font(.system(size: 12)).foregroundColor(active ? .glacier : .muted)
            .frame(maxWidth: .infinity).frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(active ? Color.periwinkle.opacity(0.14) : Color.graphite))
    }

    private func title(_ s: SetupState.Step) -> String {
        switch s {
        case .welcome: return "Welcome"
        case .model: return "Choose your intelligence"
        case .accessibility: return "Accessibility"
        case .screen: return "Screen Recording"
        case .voice: return "Microphone & Speech"
        case .tryIt: return "Try your first question"
        }
    }

    // MARK: Step content

    private var content: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("STEP \(state.step.rawValue + 1) OF \(SetupState.Step.allCases.count)")
                .font(.system(size: 11, design: .monospaced)).foregroundColor(.periwinkle)
                .padding(.top, 20)
            Group {
                switch state.step {
                case .welcome: welcome
                case .model: model
                case .accessibility:
                    permission(granted: state.accessibility,
                               title: "Let Freefall read what’s on screen",
                               why: "Accessibility lets Freefall read button and field names, so it can point at exactly the right thing. It never clicks in Guide mode.",
                               pane: "Privacy_Accessibility", section: "Accessibility")
                case .screen:
                    permission(granted: state.screen,
                               title: "Let Freefall see your screen",
                               why: "One screenshot of the display under your mouse, only when you ask a question. Never stored.",
                               pane: "Privacy_ScreenCapture", section: "Screen & System Audio Recording")
                case .voice: voice
                case .tryIt: tryIt
                }
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(.horizontal, 40).padding(.bottom, 32)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(_ t: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t).font(.system(size: 24, weight: .semibold)).foregroundColor(.frost)
            Text(sub).font(.system(size: 14)).foregroundColor(.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 22) {
            heading("See. Understand. Act.", "Freefall lives next to your cursor. Ask about anything on screen and it points at the answer.")
            VStack(spacing: 10) {
                feature("cursorarrow.rays", "Guide", "Points at buttons, menus and settings, step by step.")
                feature("waveform", "Live", "Hold right ⌥ and talk. It answers out loud.")
                feature("lock.shield", "Private by default", "Looks only when you ask. Your key stays in your Keychain. No Freefall server.")
            }
            Text("Setup takes about a minute: a model, then three macOS permissions.")
                .font(.system(size: 12)).foregroundColor(.slate)
        }
    }

    private func feature(_ icon: String, _ t: String, _ d: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 16)).foregroundColor(.periwinkle).frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.periwinkle.opacity(0.12)))
            VStack(alignment: .leading, spacing: 2) {
                Text(t).font(.system(size: 14, weight: .semibold)).foregroundColor(.frost)
                Text(d).font(.system(size: 12)).foregroundColor(.muted)
            }
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.carbon).overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.border)))
    }

    private var model: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading("Choose your intelligence", "Freefall uses your own Anthropic API key. Local models (Ollama, MLX) arrive in v0.4.")
            VStack(alignment: .leading, spacing: 8) {
                Text("ANTHROPIC API KEY").font(.system(size: 10, weight: .semibold)).foregroundColor(.slate)
                HStack(spacing: 8) {
                    SecureField(state.hasKey ? "Saved in your Keychain" : "sk-ant-…", text: $state.keyDraft)
                        .textFieldStyle(.plain).font(.system(size: 13, design: .monospaced))
                        .padding(.horizontal, 12).frame(height: 36)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.carbon).overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.border)))
                    Button(state.hasKey && state.keyDraft.isEmpty ? "Saved" : "Save") {
                        Settings.shared.apiKey = state.keyDraft
                        state.keyDraft = ""
                        state.refresh()
                    }
                    .buttonStyle(PillButton(primary: !state.keyDraft.isEmpty))
                    .disabled(state.keyDraft.isEmpty)
                }
                Text("Paste with ⌘V. Get a key at console.anthropic.com › API Keys. Each question sends one screenshot to Anthropic.")
                    .font(.system(size: 11)).foregroundColor(.slate)
            }
            statusLine(state.hasKey, yes: "Key saved in your Keychain", no: "No key yet")
        }
    }

    private func permission(granted: Bool, title: String, why: String, pane: String, section: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            heading(title, why)
            SettingsIllustration(section: section, granted: granted)
            HStack(spacing: 10) {
                statusLine(granted, yes: "Allowed", no: "Not allowed yet")
                Spacer()
                if !granted {
                    Button("Open System Settings") {
                        if pane == "Privacy_Accessibility" {
                            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                        } else {
                            CGRequestScreenCaptureAccess()
                        }
                        Onboarding.open(pane)
                    }
                    .buttonStyle(PillButton(primary: true))
                } else if pane == "Privacy_ScreenCapture" && state.screenNeedsRestart {
                    Button("Restart Freefall") { Onboarding.restart() }.buttonStyle(PillButton(primary: true))
                }
            }
            Text(granted
                 ? (pane == "Privacy_ScreenCapture" && state.screenNeedsRestart ? "macOS applies this after a restart." : "You can change this any time in System Settings.")
                 : "Find Freefall in the list and turn it on. If it isn’t listed, click + and choose Freefall from your Applications or dist folder.")
                .font(.system(size: 11)).foregroundColor(.slate).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var voice: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading("Talk to Freefall", "Optional. Speech is recognised on this Mac. Skip this to type questions instead (tap right ⌥).")
            VStack(spacing: 10) {
                voiceRow("mic.fill", "Microphone", "Only while you hold right ⌥.", state.mic)
                voiceRow("text.bubble.fill", "Speech Recognition", "Turns your words into text on this Mac.", state.speech)
            }
            if !(state.mic && state.speech) {
                HStack {
                    Spacer()
                    Button("Allow microphone & speech") {
                        Task { _ = await Listener.requestPermissions(); state.refresh() }
                    }
                    .buttonStyle(PillButton(primary: true))
                }
                Text("macOS shows two small prompts. If you said no before, open System Settings › Privacy & Security › Microphone.")
                    .font(.system(size: 11)).foregroundColor(.slate)
            }
        }
    }

    private func voiceRow(_ icon: String, _ t: String, _ d: String, _ ok: Bool) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 15)).foregroundColor(.glacier).frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.elevated))
            VStack(alignment: .leading, spacing: 2) {
                Text(t).font(.system(size: 14, weight: .semibold)).foregroundColor(.frost)
                Text(d).font(.system(size: 12)).foregroundColor(.muted)
            }
            Spacer()
            statusLine(ok, yes: "Allowed", no: "Not yet")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.carbon).overlay(RoundedRectangle(cornerRadius: 12).stroke(ok ? Color.border : Color.periwinkle.opacity(0.5))))
    }

    private var tryIt: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading("You’re ready to freefall.", state.allDone ? "Everything is set. Try your first question:" : "A few things are still off, so some features won’t work yet. You can finish them later from the menu bar.")
            TryItIllustration()
            VStack(alignment: .leading, spacing: 8) {
                tip("Hold right ⌥", "speak, then let go — “where is the Share button?”")
                tip("Tap right ⌥", "to type a question instead")
                tip("Esc", "stops speaking and clears the pointer")
            }
        }
    }

    private func tip(_ k: String, _ d: String) -> some View {
        HStack(spacing: 10) {
            Text(k).font(.system(size: 12, design: .monospaced)).foregroundColor(.periwinkle)
                .padding(.horizontal, 8).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6).stroke(Color.border))
            Text(d).font(.system(size: 13)).foregroundColor(.muted)
        }
    }

    private func statusLine(_ ok: Bool, yes: String, no: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundColor(ok ? .success : .slate)
            Text(ok ? yes : no).font(.system(size: 12, weight: .medium)).foregroundColor(ok ? .success : .muted)
        }
    }

    private var footer: some View {
        HStack {
            if state.step != .welcome {
                Button("Back") { state.back() }.buttonStyle(.plain).foregroundColor(.muted)
            }
            Spacer()
            if state.step == .voice && !(state.mic && state.speech) {
                Button("Skip") { state.next() }.buttonStyle(.plain).foregroundColor(.muted).padding(.trailing, 8)
            }
            if state.step == .tryIt {
                Button("Start using Freefall") { close() }.buttonStyle(PillButton(primary: true))
            } else {
                Button(state.step == .welcome ? "Get started" : "Continue") { state.next() }
                    .buttonStyle(PillButton(primary: state.step == .welcome || state.isDone(state.step)))
            }
        }
    }
}

struct PillButton: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(primary ? Color.obsidian : Color.frost)
            .padding(.horizontal, 16).frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 8).fill(primary ? Color.periwinkle : Color.elevated))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

// MARK: - Illustrations

/// A drawn miniature of System Settings › Privacy & Security › <section>, with Freefall's
/// switch circled and the companion chevron pointing at it. Shows exactly what to look for.
struct SettingsIllustration: View {
    let section: String
    let granted: Bool

    var body: some View {
        HStack(spacing: 0) {
            // sidebar
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle().fill(Color(NSColor(hex: 0xFF5F57))).frame(width: 9, height: 9)
                    Circle().fill(Color(NSColor(hex: 0xFEBC2E))).frame(width: 9, height: 9)
                    Circle().fill(Color(NSColor(hex: 0x28C840))).frame(width: 9, height: 9)
                }
                .padding(.bottom, 8)
                ForEach(["Wi-Fi", "Bluetooth", "Notifications", "Privacy & Security", "Desktop & Dock"], id: \.self) { item in
                    Text(item).font(.system(size: 11))
                        .foregroundColor(item == "Privacy & Security" ? .white : .muted)
                        .padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(item == "Privacy & Security" ? Color(NSColor(hex: 0x2F5FD0)) : .clear))
                }
                Spacer()
            }
            .padding(12)
            .frame(width: 160)
            .background(Color(NSColor(hex: 0x1E1F24)))

            // pane
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text("Privacy & Security").foregroundColor(.slate)
                    Image(systemName: "chevron.right").font(.system(size: 9)).foregroundColor(.slate)
                    Text(section).foregroundColor(.frost).fontWeight(.semibold)
                }
                .font(.system(size: 12))
                VStack(spacing: 0) {
                    appRow("Terminal", on: true, highlight: false)
                    Divider().background(Color.border)
                    appRow("Freefall", on: granted, highlight: true)
                    Divider().background(Color.border)
                    appRow("Zoom", on: false, highlight: false)
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(NSColor(hex: 0x2A2B31))))
                Spacer()
            }
            .padding(14)
            .frame(maxWidth: .infinity)
            .background(Color(NSColor(hex: 0x24252B)))
        }
        .frame(height: 196)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.border))
    }

    private func appRow(_ name: String, on: Bool, highlight: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                if name == "Freefall" {
                    RoundedRectangle(cornerRadius: 5).fill(Color.obsidian)
                        .overlay(MarkShape().fill(Color.periwinkle).padding(4))
                } else {
                    RoundedRectangle(cornerRadius: 5).fill(Color.elevated)
                }
            }
            .frame(width: 20, height: 20)
            Text(name).font(.system(size: 12, weight: highlight ? .semibold : .regular)).foregroundColor(.frost)
            Spacer()
            ZStack(alignment: on ? .trailing : .leading) {
                Capsule().fill(on ? Color(NSColor(hex: 0x2F7CF6)) : Color(NSColor(hex: 0x48494F)))
                Circle().fill(.white).padding(2)
            }
            .frame(width: 30, height: 18)
            .overlay(
                Group {
                    if highlight {
                        RoundedRectangle(cornerRadius: 12).stroke(Color.periwinkle, lineWidth: 2).padding(-5)
                            .shadow(color: Color.periwinkle.opacity(0.6), radius: 6)
                    }
                }
            )
            .overlay(alignment: .top) {
                if highlight && !on {
                    MarkPointer().offset(y: -26)
                }
            }
        }
        .padding(.horizontal, 12).frame(height: 36)
        .background(highlight ? Color.periwinkle.opacity(0.08) : .clear)
    }
}

/// The companion cursor: one outlined chevron, as drawn by the overlay.
struct MarkPointer: View {
    var body: some View {
        ChevronShape()
            .fill(Color.periwinkle)
            .overlay(ChevronShape().stroke(Color.white, lineWidth: 1.5))
            .frame(width: 20, height: 15)
            .shadow(color: Color.periwinkle.opacity(0.8), radius: 6)
    }
}

struct ChevronShape: Shape {
    func path(in r: CGRect) -> Path {
        var t = CGAffineTransform(scaleX: r.width / 20, y: r.height / 15).translatedBy(x: r.minX, y: r.minY)
        return Path(Brand.chevron(width: 20, thickness: 5).copy(using: &t)!)
    }
}

/// Mini scene for the last step: the user's question, the chevron landing on a Share button.
struct TryItIllustration: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12).fill(
                LinearGradient(colors: [Color(NSColor(hex: 0x1B2033)), .obsidian], startPoint: .top, endPoint: .bottom))
            // A toolbar with a Share button.
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 6).fill(Color.elevated).frame(width: 220, height: 26)
                Spacer()
                Text("Comment").font(.system(size: 11)).foregroundColor(.muted)
                    .padding(.horizontal, 10).frame(height: 26).background(RoundedRectangle(cornerRadius: 6).fill(Color.elevated))
                Text("Share").font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                    .padding(.horizontal, 12).frame(height: 26).background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor(hex: 0x2F6FEB))))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.periwinkle, lineWidth: 2).padding(-4))
                    .overlay(alignment: .top) { MarkPointer().offset(y: -24) }
            }
            .padding(.horizontal, 16).padding(.top, 44)
            // The spoken question, in the island style.
            HStack(spacing: 8) {
                Image(systemName: "waveform").foregroundColor(.periwinkle)
                Text("where is the share button?").font(.system(size: 12, design: .monospaced)).foregroundColor(.frost)
                Spacer()
                Text("GUIDING").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundColor(.glacier)
            }
            .padding(.horizontal, 14).frame(width: 330, height: 30)
            .background(UnevenRoundedRectangle(bottomLeadingRadius: 14, bottomTrailingRadius: 14).fill(.black))
            .padding(.leading, 120)
            // Caption.
            Text("Click Share, then add their email.")
                .font(.system(size: 12, weight: .medium)).foregroundColor(.frost)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.obsidian.opacity(0.95))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.periwinkle.opacity(0.35))))
                .padding(.top, 92).padding(.leading, 300)
        }
        .frame(height: 150)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.border))
    }
}
