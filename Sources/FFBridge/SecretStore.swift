import CryptoKit
import Foundation
import Security

/// Where long-term bridge secrets live. Keychain on device; in-memory in tests.
public protocol SecretStore: Sendable {
    func read(_ account: String) throws -> Data?
    func write(_ data: Data, for account: String) throws
    func remove(_ account: String) throws
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private var items: [String: Data] = [:]
    private let lock = NSLock()

    public init() {}

    public func read(_ account: String) throws -> Data? { lock.withLock { items[account] } }
    public func write(_ data: Data, for account: String) throws { lock.withLock { items[account] = data } }
    public func remove(_ account: String) throws { _ = lock.withLock { items.removeValue(forKey: account) } }
}

public struct KeychainError: Error, Equatable { public let status: OSStatus }

/// Generic-password Keychain items, this device only, readable after first unlock (so the phone
/// can reconnect in the background). Same code on macOS and iOS.
public struct KeychainSecretStore: SecretStore {
    public let service: String

    public init(service: String = "dev.freefall.bridge") {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func read(_ account: String) throws -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return out as? Data
    }

    public func write(_ data: Data, for account: String) throws {
        let update = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError(status: update) }
        var q = query(account)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func remove(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// This device's long-term X25519 key, created on first use.
public enum BridgeIdentity {
    public static func loadOrCreate(_ store: SecretStore, account: String = "identity") throws -> BridgeKey {
        if let raw = try store.read(account), let key = try? BridgeKey(rawRepresentation: raw) { return key }
        let key = BridgeKey()
        try store.write(key.rawRepresentation, for: account)
        return key
    }
}

/// Mac side: the phones that completed pairing, by public key.
public struct TrustedPhones: Sendable {
    public let store: SecretStore
    public let account: String

    public init(store: SecretStore, account: String = "trusted-phones") {
        self.store = store
        self.account = account
    }

    public func all() -> [Data] {
        guard let data = try? store.read(account), let keys = try? JSONDecoder().decode([Data].self, from: data) else { return [] }
        return keys
    }

    public func contains(_ key: Data) -> Bool { all().contains(key) }

    public func add(_ key: Data) throws {
        var keys = all()
        guard !keys.contains(key) else { return }
        keys.append(key)
        try store.write(JSONEncoder().encode(keys), for: account)
    }

    public func remove(_ key: Data) throws {
        try store.write(JSONEncoder().encode(all().filter { $0 != key }), for: account)
    }
}

/// Phone side: the Mac this phone is paired with.
public struct PairedMac: Codable, Equatable, Sendable {
    public var serviceName: String
    public var host: String
    public var port: UInt16
    public var macPublicKey: Data

    public init(serviceName: String, host: String, port: UInt16, macPublicKey: Data) {
        self.serviceName = serviceName
        self.host = host
        self.port = port
        self.macPublicKey = macPublicKey
    }

    public init(_ payload: PairingPayload) {
        self.init(serviceName: payload.serviceName, host: payload.host, port: payload.port, macPublicKey: payload.macPublicKey)
    }

    static let account = "paired-mac"

    public static func load(_ store: SecretStore) -> PairedMac? {
        guard let data = try? store.read(account) else { return nil }
        return try? JSONDecoder().decode(PairedMac.self, from: data)
    }

    public func save(_ store: SecretStore) throws { try store.write(JSONEncoder().encode(self), for: Self.account) }

    public static func forget(_ store: SecretStore) throws { try store.remove(account) }
}
