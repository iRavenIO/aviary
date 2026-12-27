import AviaryKit
import AviaryStorage
import Foundation
import LocalAuthentication
import Security

// The Keychain store of the seal keys. Generic-password
// items in the login Keychain, service `com.iraven.aviary.seal` with the scope's suffix, accounts
// `mldsa87` and `p384`. Never synchronised, never replaced. It lives here and not in
// AviaryStorage because `KeychainScope` is in this package, which imports AviaryStorage.
//
// Every query carries an `LAContext` that does not allow
// interaction, so the Keychain never shows a prompt that the daemon would wait on. A refused or
// prompting item is "unavailable", never "not found", so no new key is made over it.

public struct KeychainSealKeyStore: SealKeyStore {
    /// The service of the real root.
    public static let realService = "com.iraven.aviary.seal"

    public let scope: KeychainScope

    public init(scope: KeychainScope) { self.scope = scope }

    /// The service of `scope`: the real service, or the real service followed by `.root-<hex>`
    /// for any other root, so a test or preview root never reads the real keys.
    public static func service(for scope: KeychainScope) -> String {
        realService + serviceSuffix(for: scope)
    }

    /// Nothing for the real root, `.root-<hex>` for any other.
    static func serviceSuffix(for scope: KeychainScope) -> String {
        if scope.isReal { return "" }
        var suffix = scope.servicePrefix.dropFirst(KeychainScope.realPrefix.count)
        if suffix.hasSuffix(".") { suffix = suffix.dropLast() }
        return "." + suffix
    }

    /// kSecUseAuthenticationUI is deprecated; this is its replacement.
    static func quietContext() -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    static func baseQuery(_ account: SealKeyAccount, scope: KeychainScope) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service(for: scope),
            kSecAttrAccount as String: account.rawValue,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecUseAuthenticationContext as String: quietContext(),
        ]
    }

    static func readQuery(_ account: SealKeyAccount, scope: KeychainScope) -> [String: Any] {
        var query = baseQuery(account, scope: scope)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    /// The accessibility. After first unlock, this device only., fault
    /// 4: these items live in the file-based login keychain (the daemon has no keychain access
    /// group entitlement for the data protection keychain), where macOS ignores this attribute.
    /// So "this device only" does not hold: `login.keychain-db` goes into backups, encrypted
    /// with the login password. The attribute is kept for a later move to the data protection
    /// keychain.
    static func addQuery(_ account: SealKeyAccount, data: Data, scope: KeychainScope)
        -> [String: Any]
    {
        var query = baseQuery(account, scope: scope)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        query[kSecAttrLabel as String] = "Aviary seal key " + account.rawValue
        return query
    }

    public func read(_ account: SealKeyAccount) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            Self.readQuery(account, scope: scope) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.failure("read", account, status) }
        guard let data = result as? Data else { throw SealKeyError.corrupt(account) }
        return data
    }

    public func add(_ account: SealKeyAccount, _ data: Data) throws {
        let status = SecItemAdd(
            Self.addQuery(account, data: data, scope: scope) as CFDictionary, nil)
        if status == errSecDuplicateItem { throw SealKeyError.exists(account) }
        guard status == errSecSuccess else { throw Self.failure("store", account, status) }
    }

    /// The error of a status other than success and not-found. A status that means the
    /// Keychain wants the person (a prompt, a refused ACL) is `SealKeyError.unavailable`. The
    /// error text names the operation, the account and the status code, never a value.
    static func failure(_ operation: String, _ account: SealKeyAccount, _ status: OSStatus)
        -> any Error
    {
        if status == errSecInteractionNotAllowed || status == errSecAuthFailed
            || status == errSecUserCanceled
        {
            return SealKeyError.unavailable(account, status)
        }
        return AviaryError(
            .internal,
            message:
                "The Keychain could not \(operation) seal key \(account.rawValue) "
                + "(status \(status)).")
    }
}
