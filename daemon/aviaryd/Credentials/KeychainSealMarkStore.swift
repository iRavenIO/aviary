import AviaryStorage
import Foundation
import Security

// The Keychain store of the marks (record contract). One generic
// password for each data folder in the login Keychain: service `com.iraven.aviary.seal-mark` with
// the scope's suffix, account the folder's device id. Unlike a seal key a mark is replaced.
//
// Every query carries the context of the seal keys, so the Keychain never shows a prompt.

public struct KeychainSealMarkStore: SealMarkStore {
    /// The service of the real root.
    public static let realService = "com.iraven.aviary.seal-mark"

    public let scope: KeychainScope

    public init(scope: KeychainScope) { self.scope = scope }

    /// The service of `scope`, as for the seal keys: a root that is not the real one never reads
    /// or replaces a mark of the real root.
    public static func service(for scope: KeychainScope) -> String {
        realService + KeychainSealKeyStore.serviceSuffix(for: scope)
    }

    static func baseQuery(device: String, scope: KeychainScope) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service(for: scope),
            kSecAttrAccount as String: device,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecUseAuthenticationContext as String: KeychainSealKeyStore.quietContext(),
        ]
    }

    static func readQuery(device: String, scope: KeychainScope) -> [String: Any] {
        var query = baseQuery(device: device, scope: scope)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    static func addQuery(device: String, data: Data, scope: KeychainScope) -> [String: Any] {
        var query = baseQuery(device: device, scope: scope)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecAttrLabel as String] = "Aviary mark of the sealed log"
        return query
    }

    /// Any answer but success and "not there" is a refusal, never "no mark".
    public func read(device: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            Self.readQuery(device: device, scope: scope) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw SealMarkError.unavailable(status)
        }
        return data
    }

    public func write(device: String, _ data: Data) throws {
        let update = SecItemUpdate(
            Self.baseQuery(device: device, scope: scope) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw SealMarkError.unavailable(update) }
        let add = SecItemAdd(
            Self.addQuery(device: device, data: data, scope: scope) as CFDictionary, nil)
        guard add == errSecSuccess else { throw SealMarkError.unavailable(add) }
    }
}
