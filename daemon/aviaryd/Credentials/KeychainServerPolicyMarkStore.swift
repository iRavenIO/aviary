import AviaryConfig
import Foundation
import Security

// The Keychain store of the mark of the server policies (ADR 0015): one generic password for
// each scope, service `com.iraven.aviary.server-policy` with the scope's suffix. It is replaced,
// never removed by a sign-out.
//
// Every query carries the context of the seal keys, so the Keychain never shows a prompt.

public struct KeychainServerPolicyMarkStore: ServerPolicyMarkStore {
    /// The service of the real root.
    public static let realService = "com.iraven.aviary.server-policy"
    static let account = "mark"

    public let scope: KeychainScope

    public init(scope: KeychainScope) { self.scope = scope }

    public var service: String { Self.service(for: scope) }

    public static func service(for scope: KeychainScope) -> String {
        realService + KeychainSealKeyStore.serviceSuffix(for: scope)
    }

    static func baseQuery(scope: KeychainScope) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service(for: scope),
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecUseAuthenticationContext as String: KeychainSealKeyStore.quietContext(),
        ]
    }

    static func readQuery(scope: KeychainScope) -> [String: Any] {
        var query = baseQuery(scope: scope)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    static func addQuery(data: Data, scope: KeychainScope) -> [String: Any] {
        var query = baseQuery(scope: scope)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return query
    }

    /// Any answer but success and "not there" is a refusal, never "no mark".
    public func read() throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(Self.readQuery(scope: scope) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return data
    }

    public func write(_ data: Data) throws {
        let update = SecItemUpdate(
            Self.baseQuery(scope: scope) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(update))
        }
        let add = SecItemAdd(Self.addQuery(data: data, scope: scope) as CFDictionary, nil)
        guard add == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(add))
        }
    }
}
