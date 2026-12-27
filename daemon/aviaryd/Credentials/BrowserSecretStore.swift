import AviaryKit
import Foundation
import Security
import Synchronization

/// Where the real value of a password typed in the agent browser is kept: one Keychain item per scope, site and user. Nothing else on the Mac holds
/// it; it never goes to a log, the trace or a file.
public protocol BrowserSecretStoring: Sendable {
    /// Keeps `secret` for `user` on `site` in `scope` and returns the item's service name. A
    /// second value for the same scope, site and user replaces the first. The error names no
    /// value.
    @discardableResult
    func save(scope: String, site: String, user: String, secret: Secret) throws(AviaryError)
        -> String
    /// Removes every item of `scope`: when the person clears its sign-ins, or a run
    /// scope ends. Returns how many items went.
    @discardableResult
    func delete(scope: String) throws(AviaryError) -> Int
    /// Removes the items of one site of `scope` ("Remove" on a site). Returns how many
    /// items went.
    @discardableResult
    func delete(scope: String, site: String) throws(AviaryError) -> Int
    /// The items kept, without their values, for Settings > Browser.
    func items() throws(AviaryError) -> [BrowserSecretItem]
}

/// One kept password, without its value.
public struct BrowserSecretItem: Sendable, Equatable {
    public var scope: String
    public var site: String
    public var user: String

    public init(scope: String, site: String, user: String) {
        self.scope = scope
        self.site = site
        self.user = user
    }

    /// Reads `<prefix><scope>.<site>.<n>`; nil for a name of another shape.
    static func parse(service: String, prefix: String, user: String) -> BrowserSecretItem? {
        guard service.hasPrefix(prefix) else { return nil }
        let rest = service.dropFirst(prefix.count)
        guard let dot = rest.firstIndex(of: "."), let last = rest.lastIndex(of: "."), dot < last
        else { return nil }
        let scope = String(rest[..<dot])
        let site = String(rest[rest.index(after: dot)..<last])
        guard rest[rest.index(after: last)...].allSatisfy(\.isNumber), !site.isEmpty else {
            return nil
        }
        return BrowserSecretItem(scope: scope, site: site, user: user)
    }
}

/// The Keychain names. Scope and site are checked so a service name holds no dot or space from
/// a caller's text other than the site's own dots.
public enum BrowserSecretNames {
    /// The real root's prefix.
    public static let realPrefix = "com.iraven.aviary.browser.secret."

    /// The prefix for `scope`: the real one, or one under the root's own prefix so a test or
    /// Debug daemon never reaches the real root's items (as `KeychainScope`).
    public static func prefix(for keychain: KeychainScope) -> String {
        keychain.isReal ? realPrefix : keychain.servicePrefix + "browser.secret."
    }

    /// `<prefix><scope>.<site>.<n>`.
    public static func service(prefix: String, scope: String, site: String, index: Int) -> String {
        "\(prefix)\(scope).\(site).\(index)"
    }

    /// `Aviary browser: <site> <user>`.
    public static func label(site: String, user: String) -> String {
        "Aviary browser: \(site) \(user)"
    }

    /// Refuses a scope or site that could change the shape of a service name.
    public static func check(scope: String, site: String, user: String) throws(AviaryError) {
        let scopeChars = scope.utf8.allSatisfy {
            ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D
        }
        let siteChars = site.utf8.allSatisfy {
            ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D || $0 == 0x2E
                || $0 == 0x3A
        }
        guard !scope.isEmpty, scope.utf8.count <= 80, scopeChars, !site.isEmpty,
            site.utf8.count <= 253, siteChars, user.utf8.count <= 256,
            !user.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else {
            throw AviaryError(.invalidState, message: "The password's site or user is not valid.")
        }
    }

    /// The most items one scope, site pair holds.
    public static let maxPerSite = 64
}

/// The real store: the login Keychain, items not synchronised, readable only when the Mac is
/// unlocked and only on this device.
public struct KeychainBrowserSecretStore: BrowserSecretStoring {
    let prefix: String

    public init(scope: KeychainScope) {
        prefix = BrowserSecretNames.prefix(for: scope)
    }

    private func query(_ service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    private func account(of service: String) -> String?? {
        var q = query(service)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return .some(nil) }
        guard status == errSecSuccess, let item = result as? [String: Any] else { return nil }
        return .some(item[kSecAttrAccount as String] as? String ?? "")
    }

    @discardableResult
    public func save(scope: String, site: String, user: String, secret: Secret) throws(AviaryError)
        -> String
    {
        try BrowserSecretNames.check(scope: scope, site: site, user: user)
        let data = secret.withBytes { Data($0) }
        for index in 1...BrowserSecretNames.maxPerSite {
            let service = BrowserSecretNames.service(
                prefix: prefix, scope: scope, site: site, index: index)
            guard let held = account(of: service) else {
                throw AviaryError(.internal, message: "The Keychain could not be read.")
            }
            // A form-typed password has no user: it never replaces another item of the host
            // so only a free slot takes it.
            if let held, held != user || user.isEmpty { continue }
            if held == nil {
                var add = query(service)
                add[kSecAttrAccount as String] = user
                add[kSecAttrLabel as String] = BrowserSecretNames.label(site: site, user: user)
                add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                add[kSecValueData as String] = data
                let status = SecItemAdd(add as CFDictionary, nil)
                guard status == errSecSuccess else {
                    throw AviaryError(
                        .internal, message: "The Keychain did not keep the password (\(status)).")
                }
            } else {
                let status = SecItemUpdate(
                    query(service) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                guard status == errSecSuccess else {
                    throw AviaryError(
                        .internal, message: "The Keychain did not keep the password (\(status)).")
                }
            }
            return service
        }
        throw AviaryError(
            .invalidState, message: "This site has too many saved passwords in the Keychain.")
    }

    /// Every item under this store's prefix, by service and account. Values are not read.
    private func all() throws(AviaryError) -> [(service: String, user: String)] {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let list = result as? [[String: Any]] else {
            throw AviaryError(.internal, message: "The Keychain could not be read (\(status)).")
        }
        return list.compactMap { item in
            guard let service = item[kSecAttrService as String] as? String,
                service.hasPrefix(prefix)
            else { return nil }
            return (service, item[kSecAttrAccount as String] as? String ?? "")
        }
    }

    @discardableResult
    public func delete(scope: String) throws(AviaryError) -> Int {
        try BrowserSecretNames.check(scope: scope, site: "x", user: "")
        let start = prefix + scope + "."
        var count = 0
        for item in try all() where item.service.hasPrefix(start) {
            let status = SecItemDelete(query(item.service) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw AviaryError(
                    .internal, message: "The Keychain did not remove a password (\(status)).")
            }
            count += 1
        }
        return count
    }

    @discardableResult
    public func delete(scope: String, site: String) throws(AviaryError) -> Int {
        try BrowserSecretNames.check(scope: scope, site: site, user: "")
        let prefix = prefix
        var count = 0
        for item in try all() {
            guard
                let parsed = BrowserSecretItem.parse(
                    service: item.service, prefix: prefix, user: item.user),
                parsed.scope == scope, parsed.site == site
            else { continue }
            let status = SecItemDelete(query(item.service) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw AviaryError(
                    .internal, message: "The Keychain did not remove a password (\(status)).")
            }
            count += 1
        }
        return count
    }

    public func items() throws(AviaryError) -> [BrowserSecretItem] {
        try all().compactMap {
            BrowserSecretItem.parse(service: $0.service, prefix: prefix, user: $0.user)
        }
    }
}

/// A store in memory, for tests: it never touches a Keychain.
public final class MemoryBrowserSecretStore: BrowserSecretStoring {
    public struct Item: Sendable, Equatable {
        public var service: String
        public var user: String
        public var label: String
        public var value: [UInt8]
    }

    private let store = Mutex<[Item]>([])
    private let prefix: String

    public init(prefix: String = "test.browser.secret.") {
        self.prefix = prefix
    }

    public var saved: [Item] { store.withLock { $0 } }

    @discardableResult
    public func save(scope: String, site: String, user: String, secret: Secret) throws(AviaryError)
        -> String
    {
        try BrowserSecretNames.check(scope: scope, site: site, user: user)
        let value = secret.withBytes { Array($0) }
        let prefix = prefix
        return store.withLock { list in
            let start = BrowserSecretNames.service(
                prefix: prefix, scope: scope, site: site, index: 0
            )
            .dropLast(1)
            if !user.isEmpty,
                let i = list.firstIndex(where: { $0.service.hasPrefix(start) && $0.user == user })
            {
                list[i].value = value
                return list[i].service
            }
            var n = 1
            while list.contains(where: {
                $0.service
                    == BrowserSecretNames.service(
                        prefix: prefix, scope: scope, site: site, index: n)
            }) { n += 1 }
            let service = BrowserSecretNames.service(
                prefix: prefix, scope: scope, site: site, index: n)
            list.append(
                Item(
                    service: service, user: user,
                    label: BrowserSecretNames.label(site: site, user: user), value: value))
            return service
        }
    }

    @discardableResult
    public func delete(scope: String) throws(AviaryError) -> Int {
        let start = prefix + scope + "."
        return store.withLock { list in
            let before = list.count
            for i in list.indices where list[i].service.hasPrefix(start) {
                for j in list[i].value.indices { list[i].value[j] = 0 }
            }
            list.removeAll { $0.service.hasPrefix(start) }
            return before - list.count
        }
    }

    @discardableResult
    public func delete(scope: String, site: String) throws(AviaryError) -> Int {
        let prefix = prefix
        let matches: @Sendable (Item) -> Bool = {
            guard
                let parsed = BrowserSecretItem.parse(
                    service: $0.service, prefix: prefix, user: $0.user)
            else { return false }
            return parsed.scope == scope && parsed.site == site
        }
        return store.withLock { list in
            let before = list.count
            for i in list.indices where matches(list[i]) {
                for j in list[i].value.indices { list[i].value[j] = 0 }
            }
            list.removeAll(where: matches)
            return before - list.count
        }
    }

    public func items() throws(AviaryError) -> [BrowserSecretItem] {
        let prefix = prefix
        return store.withLock { list in
            list.compactMap {
                BrowserSecretItem.parse(service: $0.service, prefix: prefix, user: $0.user)
            }
        }
    }
}

/// The default until a daemon wires the Keychain: nothing is kept.
public struct UnavailableBrowserSecretStore: BrowserSecretStoring {
    public init() {}

    public func save(scope: String, site: String, user: String, secret: Secret) throws(AviaryError)
        -> String
    {
        throw AviaryError(
            .invalidState, message: "Secret typing is not available in this build.")
    }

    public func delete(scope: String) throws(AviaryError) -> Int { 0 }

    public func delete(scope: String, site: String) throws(AviaryError) -> Int { 0 }

    public func items() throws(AviaryError) -> [BrowserSecretItem] { [] }
}
