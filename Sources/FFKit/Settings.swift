import Foundation
import Security

/// User preferences. Secrets live in the Keychain, everything else in UserDefaults.
public final class Settings: ObservableObject {
    public static let shared = Settings()
    private let defaults = UserDefaults.standard

    @Published public var model: String { didSet { defaults.set(model, forKey: "model") } }
    /// How hard the model thinks. Pointing questions want a fast answer, so the default is low.
    @Published public var effort: String { didSet { defaults.set(effort, forKey: "effort") } }
    @Published public var speakReplies: Bool { didSet { defaults.set(speakReplies, forKey: "speakReplies") } }
    /// Say "Octo…" to start without a key. Listens on-device only.
    @Published public var wakeWord: Bool { didSet { defaults.set(wakeWord, forKey: "wakeWord") } }
    /// While the agent works, keep listening so the user can steer or stop it by talking.
    @Published public var listenWhileWorking: Bool { didSet { defaults.set(listenWhileWorking, forKey: "listenWhileWorking") } }
    @Published public var voiceIdentifier: String { didSet { defaults.set(voiceIdentifier, forKey: "voiceIdentifier") } }

    public static let defaultModel = "claude-opus-5-5"

    public enum AnswerSource: String { case claude, local }
    /// Claude in the cloud, or a vision model on this Mac through Ollama.
    @Published public var answerSource: AnswerSource { didSet { defaults.set(answerSource.rawValue, forKey: "answerSource") } }
    @Published public var localModel: String { didSet { defaults.set(localModel, forKey: "localModel") } }

    private init() {
        model = defaults.string(forKey: "model") ?? Settings.defaultModel
        effort = defaults.string(forKey: "effort") ?? "low"
        speakReplies = defaults.object(forKey: "speakReplies") as? Bool ?? true
        wakeWord = defaults.object(forKey: "wakeWord") as? Bool ?? true
        listenWhileWorking = defaults.object(forKey: "listenWhileWorking") as? Bool ?? true
        voiceIdentifier = defaults.string(forKey: "voiceIdentifier") ?? ""
        elevenLabsVoiceID = defaults.string(forKey: "elevenLabsVoiceID") ?? ""
        kokoroVoice = defaults.string(forKey: "kokoroVoice") ?? "bm_daniel"
        answerSource = AnswerSource(rawValue: defaults.string(forKey: "answerSource") ?? "") ?? .claude
        localModel = defaults.string(forKey: "localModel") ?? "qwen3-vl:8b"
    }

    /// ElevenLabs key for the natural cloud voice; nil means use the Mac's own voice.
    public var elevenLabsKey: String? {
        get { cached("elevenlabs-api-key", env: "ELEVENLABS_API_KEY") }
        set { store("elevenlabs-api-key", newValue) }
    }
    @Published public var elevenLabsVoiceID: String { didSet { defaults.set(elevenLabsVoiceID, forKey: "elevenLabsVoiceID") } }
    /// Kokoro voice name, e.g. bm_daniel (British male) or am_michael (American male).
    @Published public var kokoroVoice: String { didSet { defaults.set(kokoroVoice, forKey: "kokoroVoice") } }

    /// The Anthropic key: Keychain first, then the environment (handy for `swift run`).
    public var apiKey: String? {
        get { cached("anthropic-api-key", env: "ANTHROPIC_API_KEY") }
        set { store("anthropic-api-key", newValue) }
    }

    /// Secrets are read from the Keychain once per launch and kept in memory. Every Keychain
    /// read can trigger a macOS access prompt, and keys are needed on every question.
    private var secrets: [String: String?] = [:]
    private let secretsLock = NSLock()

    private func cached(_ account: String, env: String) -> String? {
        secretsLock.lock(); defer { secretsLock.unlock() }
        if let hit = secrets[account] { return hit }
        let value = Keychain.read(account) ?? ProcessInfo.processInfo.environment[env]
        secrets[account] = .some(value)
        return value
    }

    private func store(_ account: String, _ newValue: String?) {
        let v = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let v, !v.isEmpty { Keychain.write(account, v) } else { Keychain.delete(account) }
        secretsLock.lock(); secrets[account] = .some(v?.isEmpty == false ? v : nil); secretsLock.unlock()
        objectWillChange.send()
    }
}

enum Keychain {
    private static let service = "ai.freefall.app"

    static func read(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func write(_ account: String, _ value: String) {
        delete(account)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecValueData as String: Data(value.utf8),
                                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete(_ account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
    }
}
