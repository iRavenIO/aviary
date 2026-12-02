import AviaryKit
import Foundation
import Security

/// The product `SecretStore`: one generic password per slot in the login Keychain (spec 7.7,
/// amendment B13). Service `com.iraven.aviary.credential.<slot>` (ADR 0001), accessible when
/// unlocked on this device only, never synchronised through iCloud.
///
/// No test calls the Security functions of this type; tests check the queries it builds.
public struct KeychainSecretStore: SecretStore {
    /// The service name prefix (ADR 0001).
    public static let servicePrefix = "com.iraven.aviary.credential."
    /// The label Keychain Access shows. Spec is silent: the account attribute; it is the slot
    /// name.
    static let labelPrefix = "Aviary credential "

    public init() {}

    public static func serviceName(for slot: SlotName) -> String {
        servicePrefix + slot.rawValue
    }

    // MARK: Queries (pure, tested)

    /// Matches exactly the item of `slot` and never a synchronised one.
    static func baseQuery(for slot: SlotName) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName(for: slot),
            kSecAttrAccount as String: slot.rawValue,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    static func readQuery(for slot: SlotName) -> [String: Any] {
        var query = baseQuery(for: slot)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    /// The attributes a write sets, on add and on update.
    static func writeAttributes(for slot: SlotName, data: Data) -> [String: Any] {
        [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrLabel as String: labelPrefix + slot.rawValue,
        ]
    }

    static func addQuery(for slot: SlotName, data: Data) -> [String: Any] {
        baseQuery(for: slot).merging(writeAttributes(for: slot, data: data)) { _, new in new }
    }

    // MARK: SecretStore

    public func read(slot: SlotName) throws -> Secret? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(Self.readQuery(for: slot) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.failure("read", slot, status) }
        guard let data = result as? Data else {
            throw AviaryError(
                .internal, message: "The Keychain item of credential \(slot) holds no data.")
        }
        return try Secret(bytes: data)
    }

    public func write(slot: SlotName, secret: Secret) throws {
        let data = secret.withBytes { Data($0) }
        let attributes = Self.writeAttributes(for: slot, data: data)
        let update = SecItemUpdate(
            Self.baseQuery(for: slot) as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Self.failure("replace", slot, update) }
        let add = SecItemAdd(Self.addQuery(for: slot, data: data) as CFDictionary, nil)
        guard add == errSecSuccess else { throw Self.failure("store", slot, add) }
    }

    @discardableResult public func delete(slot: SlotName) throws -> Bool {
        let status = SecItemDelete(Self.baseQuery(for: slot) as CFDictionary)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw Self.failure("delete", slot, status) }
        return true
    }

    /// The error text names the operation, the slot and the status code, never a value.
    private static func failure(_ operation: String, _ slot: SlotName, _ status: OSStatus)
        -> AviaryError
    {
        AviaryError(
            .internal,
            message: "The Keychain could not \(operation) credential \(slot) (status \(status)).")
    }
}
