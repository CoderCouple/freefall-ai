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
    @Published public var voiceIdentifier: String { didSet { defaults.set(voiceIdentifier, forKey: "voiceIdentifier") } }

    public static let defaultModel = "claude-opus-5-5"

    private init() {
        model = defaults.string(forKey: "model") ?? Settings.defaultModel
        effort = defaults.string(forKey: "effort") ?? "low"
        speakReplies = defaults.object(forKey: "speakReplies") as? Bool ?? true
        voiceIdentifier = defaults.string(forKey: "voiceIdentifier") ?? ""
        elevenLabsVoiceID = defaults.string(forKey: "elevenLabsVoiceID") ?? ""
    }

    /// ElevenLabs key for the natural cloud voice; nil means use the Mac's own voice.
    public var elevenLabsKey: String? {
        get { Keychain.read("elevenlabs-api-key") ?? ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"] }
        set {
            if let v = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { Keychain.write("elevenlabs-api-key", v) }
            else { Keychain.delete("elevenlabs-api-key") }
            objectWillChange.send()
        }
    }
    @Published public var elevenLabsVoiceID: String { didSet { defaults.set(elevenLabsVoiceID, forKey: "elevenLabsVoiceID") } }

    /// The Anthropic key: Keychain first, then the environment (handy for `swift run`).
    public var apiKey: String? {
        get { Keychain.read("anthropic-api-key") ?? ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] }
        set {
            if let v = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { Keychain.write("anthropic-api-key", v) }
            else { Keychain.delete("anthropic-api-key") }
            objectWillChange.send()
        }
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
