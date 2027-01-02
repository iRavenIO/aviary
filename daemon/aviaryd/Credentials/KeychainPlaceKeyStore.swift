import AviaryKit
import Foundation
import LocalAuthentication
import Security

/// The keys of places and the lines of runs, in the login Keychain of this installation. Like the
/// seal keys they never make macOS ask: an item that would is an error.
public struct KeychainPlaceKeyStore: Sendable {
    /// The service of the real root.
    public static let realService = "com.iraven.aviary.place"

    public let scope: KeychainScope

    /// The service and the name in the Keychain. The key of the trace server has its own.
    private let service: String
    private let label: String

    public init(scope: KeychainScope) {
        self.scope = scope
        service = Self.realService
        label = "Aviary cluster key"
    }

    private init(scope: KeychainScope, service: String, label: String) {
        self.scope = scope
        self.service = service
        self.label = label
    }

    /// The key for the server that gets the trace of runs.
    public static func trace(scope: KeychainScope) -> KeychainPlaceKeyStore {
        KeychainPlaceKeyStore(
            scope: scope, service: "com.iraven.aviary.trace", label: "Aviary trace key")
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
                + KeychainSealKeyStore.serviceSuffix(for: scope),
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecUseAuthenticationContext as String: KeychainSealKeyStore.quietContext(),
        ]
    }

    public func read(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw Self.failure(status)
        }
        return data
    }

    public func write(_ account: String, _ value: Data) throws {
        let status = SecItemUpdate(
            query(account) as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Self.failure(status) }
        var new = query(account)
        new[kSecValueData as String] = value
        new[kSecAttrLabel as String] = label
        let added = SecItemAdd(new as CFDictionary, nil)
        guard added == errSecSuccess else { throw Self.failure(added) }
    }

    public func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Self.failure(status)
        }
    }

    private static func failure(_ status: OSStatus) -> AviaryError {
        AviaryError(
            .internal,
            message: "The Keychain did not give or keep the key of a cluster (status \(status)).")
    }
}
