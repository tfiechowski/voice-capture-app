import Foundation
import Security

/// Secrets for one destination. Stored as a single Keychain item, never in Core Data or UserDefaults.
public struct DestinationSecrets: Codable, Sendable, Equatable {
    public var bearerToken: String?
    public var basicPassword: String?
    /// Secret header values keyed by `HeaderEntry.id`.
    public var headerValues: [UUID: String]

    public init(bearerToken: String? = nil, basicPassword: String? = nil, headerValues: [UUID: String] = [:]) {
        self.bearerToken = bearerToken; self.basicPassword = basicPassword; self.headerValues = headerValues
    }
}

public protocol CredentialStoring: Sendable {
    func secrets(for destinationID: UUID) throws -> DestinationSecrets
    func save(_ secrets: DestinationSecrets, for destinationID: UUID) throws
    func delete(destinationID: UUID) throws
}

public struct KeychainError: Error, LocalizedError, Equatable {
    public let status: OSStatus
    public var errorDescription: String? { "Keychain error \(status)" }
}

public final class KeychainCredentialStore: CredentialStoring {
    private let service: String

    public init(service: String = "app.capture.destination-secrets") { self.service = service }

    private func baseQuery(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString.lowercased()]
    }

    public func secrets(for destinationID: UUID) throws -> DestinationSecrets {
        var query = baseQuery(destinationID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return DestinationSecrets() }
        guard status == errSecSuccess, let data = item as? Data else { throw KeychainError(status: status) }
        return try JSONDecoder().decode(DestinationSecrets.self, from: data)
    }

    public func save(_ secrets: DestinationSecrets, for destinationID: UUID) throws {
        let data = try JSONEncoder().encode(secrets)
        let query = baseQuery(destinationID)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            // AfterFirstUnlock: background uploads must be able to read credentials while the device is locked.
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func delete(destinationID: UUID) throws {
        let status = SecItemDelete(baseQuery(destinationID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// For tests and previews.
public final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UUID: DestinationSecrets] = [:]
    public init() {}
    public func secrets(for id: UUID) throws -> DestinationSecrets { lock.withLock { storage[id] ?? DestinationSecrets() } }
    public func save(_ secrets: DestinationSecrets, for id: UUID) throws { lock.withLock { storage[id] = secrets } }
    public func delete(destinationID id: UUID) throws { lock.withLock { _ = storage.removeValue(forKey: id) } }
}
