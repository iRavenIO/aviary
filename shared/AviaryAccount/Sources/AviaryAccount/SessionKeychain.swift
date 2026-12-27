import Foundation
import LocalAuthentication
import Odin
import Security

/// The Keychain did not give or take the session: no answer, locked, or refused. It never means that
/// nothing is kept.
public struct SessionStoreProblem: Error, Sendable, Equatable {
    public let status: OSStatus
}

/// The session of the app in the login keychain (ADR 0015). The library's own store uses the data
/// protection keychain, which an app without a keychain access group cannot write (-34018).
///
/// The library names each item "<client id>@<server address>", so two servers never share a session.
/// Every query carries a context that allows no question to the person.
public final class SessionKeychain: TokenStore {
    /// The functions of the system, so that a test can look at what they are given.
    struct Calls: Sendable {
        var copy: @Sendable (CFDictionary) -> (OSStatus, Data?)
        var add: @Sendable (CFDictionary) -> OSStatus
        var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
        var delete: @Sendable (CFDictionary) -> OSStatus

        static let system = Calls(
            copy: { query in
                var found: CFTypeRef?
                let status = SecItemCopyMatching(query, &found)
                return (status, found as? Data)
            },
            add: { SecItemAdd($0, nil) },
            update: { SecItemUpdate($0, $1) },
            delete: { SecItemDelete($0) })
    }

    public static let realService = "com.iraven.aviary.account"

    public let service: String
    private let calls: Calls

    public convenience init(service: String) { self.init(service: service, calls: .system) }

    init(service: String, calls: Calls) {
        self.service = service
        self.calls = calls
    }

    /// Only the app on the real folder has the plain name, so that a trial never reads or removes the
    /// real session. The build configuration says nothing: releases are built as Debug.
    public static func service(bundleID: String, realRoot: Bool) -> String {
        if bundleID != "com.iraven.aviary" {
            return realService + "."
                + (bundleID.split(separator: ".").last.map(String.init) ?? "other")
        }
        return realRoot ? realService : realService + ".preview"
    }

    func query(_ name: String) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: context,
        ]
    }

    public func read(_ name: String) throws -> Secret? {
        var query = query(name)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, data) = calls.copy(query as CFDictionary)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data else { throw SessionStoreProblem(status: status) }
        return Secret(String(decoding: data, as: UTF8.self))
    }

    public func write(_ value: Secret, as name: String) throws {
        let data = Data(value.reveal().utf8)
        let status = calls.update(
            query(name) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw SessionStoreProblem(status: status) }
        var item = query(name)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = calls.add(item as CFDictionary)
        guard added == errSecSuccess else { throw SessionStoreProblem(status: added) }
    }

    public func remove(_ name: String) throws {
        let status = calls.delete(query(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SessionStoreProblem(status: status)
        }
    }
}
