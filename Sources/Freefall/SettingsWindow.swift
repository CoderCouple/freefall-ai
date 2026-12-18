import AppKit
import SwiftUI
import FreefallCore

/// View state for the form. (The @State macro isn't available with Command Line Tools alone.)
final class SettingsForm: ObservableObject {
    @Published var key: String = ""
    @Published var saved = false
    @Published var elevenKey: String = ""
    @Published var grants: [String] = AgentRunner.alwaysGrants
    @Published var grantsShown = false
    @Published var memUser: [String] = []
    @Published var memNotes: [String] = []
    @Published var memPending: [Memory.Suggestion] = []

    func refreshMemory() {
        memUser = Memory.shared.entries(.user)
        memNotes = Memory.shared.entries(.notes)
        memPending = Memory.shared.pending
    }
    @Published var elevenSaved = false
}

struct SettingsView: View {
    @ObservedObject var settings = Settings.shared
    @ObservedObject var form: SettingsForm

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Octopod AI").foregroundColor(Color(Brand.frost))
                .font(.system(size: 26, weight: .heavy))
            Text("See. Understand. Act.").font(.system(size: 13)).foregroundColor(Color(Brand.slate))

            group("Answers from") {
                Picker("", selection: $settings.answerSource) {
                    Text("Claude (cloud)").tag(Settings.AnswerSource.claude)
                    Text("On this Mac (Ollama)").tag(Settings.AnswerSource.local)
                }
                .pickerStyle(.segmented).labelsHidden()
                if settings.answerSource == .local {
                    TextField("Ollama vision model", text: $settings.localModel).textFieldStyle(.roundedBorder)
                    Text("Nothing leaves your Mac and it’s free. Needs Ollama running with a vision model (ollama pull qwen3-vl:8b). Less precise than Claude at pointing.")
                        .font(.system(size: 11)).foregroundColor(Color(Brand.slate)).fixedSize(horizontal: false, vertical: true)
                }
            }

            group("Anthropic API key") {
                HStack {
                    SecureField(settings.apiKey == nil ? "sk-ant-…" : "Saved in your Keychain", text: $form.key)
                        .textFieldStyle(.roundedBorder)
                    Button(form.saved ? "Saved" : "Save") {
                        settings.apiKey = form.key
                        form.key = ""
                        form.saved = true
                    }.disabled(form.key.isEmpty)
                }
                Text("Your key stays on this Mac. Each question sends one screenshot of the display under your mouse to Anthropic.")
                    .font(.system(size: 11)).foregroundColor(Color(Brand.slate)).fixedSize(horizontal: false, vertical: true)
            }

            group("Model") {
                TextField("Model", text: $settings.model).textFieldStyle(.roundedBorder)
                Picker("Thinking", selection: $settings.effort) {
                    Text("Quick").tag("low")
                    Text("Balanced").tag("medium")
                    Text("Thorough").tag("high")
                }.pickerStyle(.segmented)
            }

            group("Natural voice (ElevenLabs)") {
                HStack {
                    SecureField(settings.elevenLabsKey == nil ? "ElevenLabs API key (optional)" : "Saved in your Keychain", text: $form.elevenKey)
                        .textFieldStyle(.roundedBorder)
                    Button(form.elevenSaved ? "Saved" : "Save") {
                        settings.elevenLabsKey = form.elevenKey
                        form.elevenKey = ""
                        form.elevenSaved = true
                    }.disabled(form.elevenKey.isEmpty)
                    if settings.elevenLabsKey != nil {
                        Button("Remove") { settings.elevenLabsKey = nil; form.elevenSaved = false }
                    }
                }
                Text(settings.elevenLabsKey == nil
                     ? "Optional. With a key, replies are spoken by a human-sounding voice (Flash v2.5). Only the reply text is sent to ElevenLabs, never your screen. Get a key at elevenlabs.io › Developers › API Keys."
                     : "On. Replies use ElevenLabs; if it fails, Octopod falls back to the Mac voice.")
                    .font(.system(size: 11)).foregroundColor(Color(Brand.slate)).fixedSize(horizontal: false, vertical: true)
            }

            if !AgentRunner.alwaysGrants.isEmpty || form.grantsShown {
                group("Agent: always allowed") {
                    ForEach(form.grants, id: \.self) { g in
                        HStack {
                            Text(g).font(.system(size: 11)).foregroundColor(Color(Brand.frost)).lineLimit(2)
                            Spacer()
                            Button("Remove") {
                                AgentRunner.alwaysGrants.removeAll { $0 == g }
                                form.grants = AgentRunner.alwaysGrants
                            }
                        }
                    }
                    if form.grants.isEmpty {
                        Text("Nothing is always allowed. The agent asks every time.").font(.system(size: 11)).foregroundColor(Color(Brand.slate))
                    }
                }
                .onAppear { form.grants = AgentRunner.alwaysGrants; form.grantsShown = true }
            }

            group("Memory") {
                if !form.memPending.isEmpty {
                    Text("SUGGESTED — keep only what’s right").font(.system(size: 10, weight: .semibold)).foregroundColor(Color(NSColor(hex: 0xFBBF24)))
                    ForEach(form.memPending) { s in
                        HStack(alignment: .top) {
                            Text(s.text).font(.system(size: 11.5)).foregroundColor(Color(Brand.frost)).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("Keep") { Memory.shared.keep(s); form.refreshMemory() }
                            Button("Dismiss") { Memory.shared.dismiss(s); form.refreshMemory() }
                        }
                    }
                }
                ForEach(form.memUser + form.memNotes, id: \.self) { e in
                    HStack(alignment: .top) {
                        Text(e).font(.system(size: 11.5)).foregroundColor(Color(Brand.frost)).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Forget") {
                            Memory.shared.remove(form.memUser.contains(e) ? .user : .notes, e)
                            form.refreshMemory()
                        }
                    }
                }
                if form.memUser.isEmpty && form.memNotes.isEmpty {
                    Text("Nothing remembered yet. Say “remember that I prefer Safari” or “remember that invoices go in Documents/Finance”.")
                        .font(.system(size: 11)).foregroundColor(Color(Brand.slate)).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Open memory files") { NSWorkspace.shared.open(Memory.shared.dir) }
                    Spacer()
                    Button("Forget everything") { Memory.shared.forgetEverything(); Conversation.shared.clear(); form.refreshMemory() }
                }
                .font(.system(size: 11))
                Text("Plain text files on this Mac. Octopod never stores passwords, keys or card numbers.")
                    .font(.system(size: 11)).foregroundColor(Color(Brand.slate))
            }
            .onAppear { form.refreshMemory() }

            group("Voice") {
                Toggle("Speak answers aloud", isOn: $settings.speakReplies)
                Toggle("Wake up when I say “Octo”", isOn: $settings.wakeWord)
                Toggle("Listen while the agent works (say “stop”, “yes”, or change the plan)", isOn: $settings.listenWhileWorking)
                Text("Say “Octo, open Chrome”, or just “Octo” and then your question. Heard on this Mac only; the microphone light stays on while it waits.")
                    .font(.system(size: 11)).foregroundColor(Color(Brand.slate))
                HStack {
                    Text("Voice: \(Speaker.bestVoice.map { "\($0.name)\($0.quality == .premium ? " (Premium)" : $0.quality == .enhanced ? " (Enhanced)" : "")" } ?? "System")")
                        .font(.system(size: 12)).foregroundColor(Color(Brand.frost))
                    Spacer()
                    Button(Speaker.onlyBasicVoices ? "Get a natural voice…" : "Change voice…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.universalaccess?SpokenContent")!)
                    }
                }
                if Speaker.onlyBasicVoices {
                    Text("Only basic voices are installed, so replies sound robotic. In Spoken Content › System Voice › Manage Voices, download a Premium English voice (for example Zoe or Ava). Octopod switches to it automatically.")
                        .font(.system(size: 11)).foregroundColor(Color(Brand.slate)).fixedSize(horizontal: false, vertical: true)
                }
                Text("Hold the right ⌥ Option key and speak. Tap it to type instead. Esc stops.")
                    .font(.system(size: 11)).foregroundColor(Color(Brand.slate))
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(Color(Brand.obsidian))
        .preferredColorScheme(.dark)
        .tint(Color(Brand.periwinkle))
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundColor(Color(Brand.slate))
            content()
        }
    }
}

enum SettingsWindow {
    private static var window: NSWindow?

    static func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(form: SettingsForm())))
            w.title = "Octopod AI Settings"
            w.titlebarAppearsTransparent = true
            w.backgroundColor = Brand.obsidian
            w.styleMask.remove(.resizable)
            w.isReleasedWhenClosed = false
            window = w
        }
        window?.showInFront()
    }
}
