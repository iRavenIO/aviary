import AviaryKit
import CryptoKit
import Foundation
import Security

/// Which configuration root a `KeychainSecretStore` serves. The Keychain is one per user while
/// a data folder is one per root, so each root that is not the real one gets its own service
/// prefix: a Debug or test daemon on another root can neither see, overwrite nor delete a slot
/// of the real root (M3 task 16 review).
public struct KeychainScope: Sendable, Equatable {
    /// The service prefix of the real root (ADR 0001).
    public static let realPrefix = "com.iraven.aviary.credential."
    /// The first part of a slot name the real scope does not hold, since another scope's
    /// service names start with `realPrefix` and then `root-`.
    public static let reservedSlotPrefix = "root-"

    /// The prefix of every service name of this scope.
    public let servicePrefix: String
    /// The start of the label Keychain Access shows.
    public let labelPrefix: String
    /// True for the real root.
    public let isReal: Bool
    /// True when a daemon on this root may read the sign-in another program keeps in the
    /// Keychain of this Mac (C63): the real root, or exactly the preview root. This fact never
    /// changes the service prefix.
    public let readsHostSignIn: Bool

    /// The scope of the real root: `~/.aviary` of the process user.
    public static let real = KeychainScope(
        servicePrefix: realPrefix, labelPrefix: "Aviary credential ", isReal: true,
        readsHostSignIn: true)

    private init(
        servicePrefix: String, labelPrefix: String, isReal: Bool, readsHostSignIn: Bool
    ) {
        self.servicePrefix = servicePrefix
        self.labelPrefix = labelPrefix
        self.isReal = isReal
        self.readsHostSignIn = readsHostSignIn
    }

    /// The scope of the configuration root `root`. `realRoot` is the root under the real home
    /// folder of the process user (from the user database, not `HOME`). Both are compared in
    /// standardised form.
    ///
    /// `previewRoot` is `<real home>/.aviary-preview`, from the same user database, or nil. Only
    /// when `root` is exactly that string, with no `.` or `..` part, no double or trailing slash,
    /// and the folder resolves to itself (no symlink anywhere on the path), does the scope read
    /// the sign-in of this Mac. Any other root, an `AVIARY_ROOT` that names another folder, a
    /// temporary root or a link to the preview folder, does not. `resolve` returns the path with
    /// every link resolved, or nil when it does not exist; tests inject it.
    public init(
        root: String, realRoot: String, previewRoot: String? = nil,
        resolve: (String) -> String? = KeychainScope.resolvedPath
    ) {
        let standard = Self.standardised(root)
        if standard == Self.standardised(realRoot) {
            self = .real
            return
        }
        let digest = SHA256.hash(data: Data(standard.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined().prefix(16)
        let preview =
            previewRoot.map {
                Self.isExactPreviewRoot(root, previewRoot: $0, resolve: resolve)
            } ?? false
        self.init(
            servicePrefix: Self.realPrefix + Self.reservedSlotPrefix + hex + ".",
            labelPrefix: "Aviary test root \(hex) credential ", isReal: false,
            readsHostSignIn: preview)
    }

    /// The exact-path rule of the preview root (C63). Fails closed on anything unusual.
    static func isExactPreviewRoot(
        _ root: String, previewRoot: String, resolve: (String) -> String?
    ) -> Bool {
        guard root == previewRoot, root.hasPrefix("/"), root.count > 1, !root.hasSuffix("/"),
            !root.contains("//"), !root.contains("\0")
        else { return false }
        let parts = root.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
            parts.last == ".aviary-preview"
        else { return false }
        guard let resolved = resolve(root), resolved == root else { return false }
        return true
    }

    /// The path with every symlink resolved (`realpath(3)`), or nil when it does not exist.
    public static func resolvedPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func standardised(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    /// True when this scope may hold `slot`: the real scope refuses a `root-` name.
    public func holds(_ slot: String) -> Bool {
        !(isReal && slot.hasPrefix(Self.reservedSlotPrefix))
    }
}

/// The product `SecretStore`: one generic password per slot in the login Keychain (spec 7.7,
/// amendment B13). Service `<scope prefix><slot>` (ADR 0001; the real root's prefix is
/// `com.iraven.aviary.credential.`), accessible when unlocked on this device only, never
/// synchronised through iCloud.
///
/// No test calls the Security functions of this type; tests check the queries it builds.
public struct KeychainSecretStore: SecretStore {
    /// The service name prefix of the real root (ADR 0001).
    public static let servicePrefix = KeychainScope.realPrefix

    public let scope: KeychainScope

    public init(scope: KeychainScope) { self.scope = scope }

    public static func serviceName(for slot: SlotName, scope: KeychainScope = .real) -> String {
        scope.servicePrefix + slot.rawValue
    }

    // MARK: Queries (pure, tested)

    /// Matches exactly the item of `slot` and never a synchronised one.
    static func baseQuery(for slot: SlotName, scope: KeychainScope = .real) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName(for: slot, scope: scope),
            kSecAttrAccount as String: slot.rawValue,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    static func readQuery(for slot: SlotName, scope: KeychainScope = .real) -> [String: Any] {
        var query = baseQuery(for: slot, scope: scope)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    /// The attributes a write sets, on add and on update.
    static func writeAttributes(
        for slot: SlotName, data: Data, scope: KeychainScope = .real
    ) -> [String: Any] {
        [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrLabel as String: scope.labelPrefix + slot.rawValue,
        ]
    }

    static func addQuery(for slot: SlotName, data: Data, scope: KeychainScope = .real)
        -> [String: Any]
    {
        baseQuery(for: slot, scope: scope).merging(
            writeAttributes(for: slot, data: data, scope: scope)
        ) { _, new in new }
    }

    /// Every generic password item of this device that is not synchronised, as attributes
    /// only: never the data (ruling G19, A-5). The Keychain has no query by service prefix, so
    /// the prefix is checked in `slotNames(in:)`.
    static func listQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
    }

    /// The slots of the items in `items` that are this scope's: service `<prefix><slot>` and
    /// account `<slot>`, with a valid slot name the scope holds. Anything else (another
    /// program's item, another scope's item) is ignored.
    static func slotNames(in items: [[String: Any]], scope: KeychainScope = .real) -> [SlotName] {
        var names: Set<String> = []
        for item in items {
            guard let service = item[kSecAttrService as String] as? String,
                service.hasPrefix(scope.servicePrefix),
                let account = item[kSecAttrAccount as String] as? String
            else { continue }
            let slot = String(service.dropFirst(scope.servicePrefix.count))
            guard slot == account, SlotName.isValid(slot), scope.holds(slot) else { continue }
            names.insert(slot)
        }
        return names.sorted().compactMap { try? SlotName($0) }
    }

    // MARK: SecretStore

    public func storedSlots() throws -> [SlotName] {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(Self.listQuery() as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else {
            throw AviaryError(
                .internal, message: "The Keychain could not list credentials (status \(status)).")
        }
        return Self.slotNames(in: result as? [[String: Any]] ?? [], scope: scope)
    }

    public func read(slot: SlotName) throws -> Secret? {
        try check(slot)
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            Self.readQuery(for: slot, scope: scope) as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.failure("read", slot, status) }
        guard let data = result as? Data else {
            throw AviaryError(
                .internal, message: "The Keychain item of credential \(slot) holds no data.")
        }
        return try Secret(bytes: data)
    }

    public func write(slot: SlotName, secret: Secret) throws {
        try check(slot)
        let data = secret.withBytes { Data($0) }
        let attributes = Self.writeAttributes(for: slot, data: data, scope: scope)
        let update = SecItemUpdate(
            Self.baseQuery(for: slot, scope: scope) as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw Self.failure("replace", slot, update) }
        let add = SecItemAdd(
            Self.addQuery(for: slot, data: data, scope: scope) as CFDictionary, nil)
        guard add == errSecSuccess else { throw Self.failure("store", slot, add) }
    }

    @discardableResult public func delete(slot: SlotName) throws -> Bool {
        try check(slot)
        let status = SecItemDelete(Self.baseQuery(for: slot, scope: scope) as CFDictionary)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw Self.failure("delete", slot, status) }
        return true
    }

    /// Refuses a slot this scope does not hold, before any Keychain call.
    private func check(_ slot: SlotName) throws {
        guard scope.holds(slot.rawValue) else { throw Self.reserved }
    }

    public static let reserved = AviaryError(
        .invalidState,
        message: "A credential slot name may not start with "
            + "\(KeychainScope.reservedSlotPrefix).")

    /// The error text names the operation, the slot and the status code, never a value.
    private static func failure(_ operation: String, _ slot: SlotName, _ status: OSStatus)
        -> AviaryError
    {
        AviaryError(
            .internal,
            message: "The Keychain could not \(operation) credential \(slot) (status \(status)).")
    }
}
