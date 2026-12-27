import CryptoKit
import Foundation

/// The items a scenario's own daemon left in the login Keychain: the browser data
/// key, the two seal keys, the marks of the sealed log and the sign-ins of the bundled agents.
///
/// Every name is computed from the path of a scenario root, as `KeychainScope` does it. The only
/// way to a value of this type is a path of the form
/// `<home>/Library/Caches/aviary-m2-<scenario>-<token>/root`, so the items of the real root and of
/// the installed app cannot be named. The Keychain is never listed: a login that a page saved in
/// the browser has a name that cannot be computed, and no scenario saves one.
struct TestRootKeys: Sendable, Equatable {
    struct Item: Sendable, Equatable {
        let service: String
        /// Nil for the browser data key, which has none, and for the marks, where it is not known.
        let account: String?
    }

    /// The hash part of the installed app's items on the development Mac. Refused by name too,
    /// so a fault in the path rule alone cannot reach them.
    static let installedHash = "07ee7d93bae7c13e"

    /// The sign-in slots `<slot>-<choice>` of the bundled agent definitions. A self-test holds
    /// the list equal to them.
    static let slots = [
        "anthropic-api-key", "anthropic-claude-code-mac", "anthropic-subscription",
        "openai-api-key", "openai-chatgpt-chatgpt-mac",
    ]

    let hash: String

    /// The keys of the scenario root `root` below the home folder `home`. Throws for any other
    /// path.
    init(root: URL, home: URL) throws {
        let path = root.standardizedFileURL.path
        let folder = root.standardizedFileURL.deletingLastPathComponent().lastPathComponent
        let expected = home.standardizedFileURL.path + "/Library/Caches/\(folder)/root"
        try require(
            path == expected && root.path == path
                && folder.wholeMatch(of: /aviary-m2-[a-z0-9-]+-[0-9a-f]{8}/) != nil,
            "\(root.path) is not the root of a scenario, so its Keychain items are left alone.")
        hash = Self.hash(of: path)
        let kept = [".aviary", ".aviary-preview"].map {
            Self.hash(of: home.standardizedFileURL.appendingPathComponent($0).path)
        }
        try Self.refuse(hash: hash, kept: kept)
    }

    /// The first 16 hex digits of the SHA-256 of the path, as in `KeychainScope`.
    static func hash(of path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
            .prefix(16).description
    }

    static func refuse(hash: String, kept: [String]) throws {
        try require(
            hash != installedHash && !kept.contains(hash)
                && hash.wholeMatch(of: /[0-9a-f]{16}/) != nil,
            "The Keychain items of root-\(hash) are not a test's.")
    }

    /// The item of one sign-in slot.
    func signIn(_ slot: String) -> Item {
        Item(service: "com.iraven.aviary.credential.root-\(hash).\(slot)", account: slot)
    }

    /// Every item the daemon of this root can have made by itself or for a sign-in.
    var items: [Item] {
        [
            Item(
                service: "com.iraven.aviary.credential.root-\(hash).browser.key", account: nil),
            // The marks of the sealed log. The account is the folder's device id, which
            // the path does not give; the service holds one item for each folder.
            Item(service: "com.iraven.aviary.seal-mark.root-\(hash)", account: nil),
        ]
            + ["mldsa87", "p384"].map {
                Item(service: "com.iraven.aviary.seal.root-\(hash)", account: $0)
            }
            + Self.slots.map(signIn)
    }

    /// Runs `/usr/bin/security`. A test passes a fake one, so no test touches the Keychain.
    typealias Security = @Sendable ([String]) throws -> CommandResult
    static let systemSecurity: Security = { try runCommand("/usr/bin/security", $0) }

    /// Deletes the items by their exact names. An item that is not there is fine (44 is
    /// `errSecItemNotFound`). Returns what failed.
    func remove(security: Security = TestRootKeys.systemSecurity) -> [String] {
        var failed: [String] = []
        for item in items {
            let account = item.account.map { ["-a", $0] } ?? []
            do {
                let done = try security(
                    ["delete-generic-password", "-s", item.service] + account)
                if done.status != 0 && done.status != 44 {
                    failed.append("\(item.service): security ended with \(done.status)")
                }
            } catch { failed.append("\(item.service): \(error)") }
        }
        return failed
    }
}
