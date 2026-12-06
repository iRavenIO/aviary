import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Security
import Testing

@testable import AviaryCredentials

/// Ruling G19 A-5 (orphan cleanup), G6 (placeholder prefix) and the listing of ruling G14. Only
/// the in-memory secret store is used; no test touches the Keychain.
@Suite struct CredentialCleanupTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase
        let secrets = InMemorySecretStore()
        let store: CredentialStore

        init() throws {
            home = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-cleanup-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            database = try AviaryDatabase(folder: DataFolder.open(home: home))
            store = CredentialStore(database: database, secrets: secrets)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func set(_ slot: String, prefix: String = Placeholder.defaultPrefix) async throws {
            try await store.set(
                slot: SlotName(slot), label: "Label \(slot)",
                kind: .header(name: "Authorization", format: "Bearer {secret}"),
                hosts: ["api.example.com"], placeholderPrefix: prefix,
                secret: Secret(text: "sk-\(slot)-value"))
        }
    }

    @Test func cleanupRemovesAnOrphanAndKeepsASlotWithARow() async throws {
        let fixture = try Fixture()
        try await fixture.set("kept")
        // An item with no row: what a crash between the Keychain write and the commit leaves.
        try fixture.secrets.write(slot: SlotName("orphan"), secret: Secret(text: "left-behind"))

        let removed = try await fixture.store.removeOrphanSecrets()
        #expect(removed.map(\.rawValue) == ["orphan"])
        #expect(fixture.secrets.slots.map(\.rawValue) == ["kept"])
        #expect(try await fixture.store.list().map(\.name.rawValue) == ["kept"])
        // A second run finds nothing more.
        #expect(try await fixture.store.removeOrphanSecrets().isEmpty)
        await fixture.remove()
    }

    @Test func aFailingListLeavesEveryItem() async throws {
        let fixture = try Fixture()
        try fixture.secrets.write(slot: SlotName("orphan"), secret: Secret(text: "left-behind"))
        fixture.secrets.failures = .init(list: true)
        await #expect(throws: AviaryError.self) { try await fixture.store.removeOrphanSecrets() }
        fixture.secrets.failures = .init()
        #expect(fixture.secrets.slots.map(\.rawValue) == ["orphan"])
        await fixture.remove()
    }

    @Test func listShowsKindPrefixAndWhetherASecretIsStored() async throws {
        let fixture = try Fixture()
        try await fixture.set("one", prefix: "sk-ant-")
        try await fixture.store.set(
            slot: SlotName("git"), label: "Git", kind: .basicAuth, hosts: ["github.com"],
            secret: Secret(text: "ghp-value"))
        // A row whose secret is gone.
        try fixture.secrets.delete(slot: SlotName("git"))

        let listed = try await fixture.store.listWithSecretState()
        #expect(listed.map(\.slot.name.rawValue) == ["git", "one"])
        #expect(listed[0].slot.kind == .basicAuth)
        #expect(listed[0].hasSecret == false)
        #expect(listed[0].slot.placeholderPrefix == Placeholder.defaultPrefix)
        #expect(listed[1].hasSecret)
        #expect(listed[1].slot.placeholderPrefix == "sk-ant-")
        #expect(listed[1].slot.kind == .header(name: "authorization", format: "Bearer {secret}"))
        #expect(listed[1].slot.kind.formatPrefix == "Bearer ")

        let (slot, secret) = try await fixture.store.readForRun(slot: SlotName("one"))
        #expect(slot.placeholderPrefix == "sk-ant-")
        #expect(secret.withBytes { Data($0) } == Data("sk-one-value".utf8))
        await fixture.remove()
    }

    /// Security negative test: a placeholder prefix outside `A-Z a-z 0-9 _ -` is refused before
    /// anything is stored.
    @Test func aBadPlaceholderPrefixIsRefused() async throws {
        let fixture = try Fixture()
        for prefix in ["", "has space", "new\nline", String(repeating: "a", count: 33), "{secret}"]
        {
            await #expect(throws: AviaryError.self) { try await fixture.set("one", prefix: prefix) }
        }
        #expect(fixture.secrets.slots.isEmpty)
        #expect(try await fixture.store.list().isEmpty)
        await fixture.remove()
    }

    /// The Keychain list keeps only Aviary's items, whose service and account agree, and never
    /// asks for the data.
    @Test func keychainListingReadsOnlyAviaryItems() {
        let prefix = KeychainSecretStore.servicePrefix
        let items: [[String: Any]] = [
            [kSecAttrService as String: prefix + "one", kSecAttrAccount as String: "one"],
            [kSecAttrService as String: prefix + "two", kSecAttrAccount as String: "other"],
            [kSecAttrService as String: "com.example.other", kSecAttrAccount as String: "x"],
            [
                kSecAttrService as String: prefix + "Bad Name",
                kSecAttrAccount as String: "Bad Name",
            ],
            [kSecAttrService as String: prefix + "one", kSecAttrAccount as String: "one"],
        ]
        #expect(KeychainSecretStore.slotNames(in: items).map(\.rawValue) == ["one"])
        let query = KeychainSecretStore.listQuery()
        #expect(query[kSecReturnData as String] == nil)
        #expect(query[kSecReturnAttributes as String] as? Bool == true)
    }

    // MARK: Keychain scopes

    @Test func theRealRootKeepsThePlainPrefix() {
        let scope = KeychainScope(root: "/Users/a/.aviary/", realRoot: "/Users/a/./.aviary")
        #expect(scope == .real)
        #expect(scope.servicePrefix == "com.iraven.aviary.credential.")
        #expect(
            KeychainSecretStore.serviceName(for: try! SlotName("gh"), scope: scope)
                == "com.iraven.aviary.credential.gh")
    }

    /// Security negative test: another root gets a prefix of its own, fixed by its path, and a
    /// label that says it is a test root.
    @Test func anotherRootGetsAScopedPrefix() throws {
        let scope = KeychainScope(root: "/tmp/sandbox/.aviary", realRoot: "/Users/a/.aviary")
        #expect(!scope.isReal)
        let prefix = scope.servicePrefix
        #expect(prefix.hasPrefix("com.iraven.aviary.credential.root-"))
        #expect(prefix.hasSuffix("."))
        let hex = prefix.dropFirst("com.iraven.aviary.credential.root-".count).dropLast()
        #expect(hex.count == 16 && hex.allSatisfy(\.isHexDigit))
        #expect(scope == KeychainScope(root: "/tmp/sandbox/x/../.aviary", realRoot: "/r"))
        #expect(scope != KeychainScope(root: "/tmp/other/.aviary", realRoot: "/Users/a/.aviary"))
        let slot = try SlotName("gh")
        #expect(
            KeychainSecretStore.baseQuery(for: slot, scope: scope)[kSecAttrService as String]
                as? String == prefix + "gh")
        let label = KeychainSecretStore.writeAttributes(for: slot, data: Data(), scope: scope)
        #expect((label[kSecAttrLabel as String] as? String)?.contains("test root") == true)
    }

    // MARK: Reading the sign-in of this Mac (C63)

    /// Resolves every path to itself: the folder exists and has no link on its path.
    private static func plainFolder(_ path: String) -> String? { path }

    @Test func theRealRootAndTheExactPreviewRootReadTheHostSignIn() {
        #expect(KeychainScope.real.readsHostSignIn)
        let real = KeychainScope(
            root: "/Users/a/.aviary", realRoot: "/Users/a/.aviary",
            previewRoot: "/Users/a/.aviary-preview", resolve: Self.plainFolder)
        #expect(real.readsHostSignIn)
        let preview = KeychainScope(
            root: "/Users/a/.aviary-preview", realRoot: "/Users/a/.aviary",
            previewRoot: "/Users/a/.aviary-preview", resolve: Self.plainFolder)
        #expect(preview.readsHostSignIn)
        #expect(!preview.isReal)
    }

    /// Security negative test: the preview fact never changes the service prefix or the label.
    @Test func thePreviewRootKeepsItsOwnPrefix() {
        let root = "/Users/a/.aviary-preview"
        let withFact = KeychainScope(
            root: root, realRoot: "/Users/a/.aviary", previewRoot: root,
            resolve: Self.plainFolder)
        let without = KeychainScope(root: root, realRoot: "/Users/a/.aviary")
        #expect(withFact.readsHostSignIn && !without.readsHostSignIn)
        #expect(withFact.servicePrefix == without.servicePrefix)
        #expect(withFact.labelPrefix == without.labelPrefix)
        #expect(withFact.servicePrefix.hasPrefix("com.iraven.aviary.credential.root-"))
        #expect(withFact.servicePrefix != KeychainScope.real.servicePrefix)
    }

    /// Security negative test: an `AVIARY_ROOT` that names another folder, a temporary root and
    /// any root without a preview root never read the sign-in of this Mac.
    @Test func otherRootsNeverReadTheHostSignIn() {
        let previewRoot = "/Users/a/.aviary-preview"
        for root in [
            "/tmp/sandbox/.aviary", "/tmp/sandbox/.aviary-preview",
            "/private/var/folders/x/T/.aviary-preview", "/Users/b/.aviary-preview",
            "/Users/a/.aviary-preview/inner", "/Users/a/.aviary-preview2", "/Users/a",
        ] {
            let scope = KeychainScope(
                root: root, realRoot: "/Users/a/.aviary", previewRoot: previewRoot,
                resolve: Self.plainFolder)
            #expect(!scope.readsHostSignIn, "root \(root)")
        }
        let noPreview = KeychainScope(
            root: previewRoot, realRoot: "/Users/a/.aviary", resolve: Self.plainFolder)
        #expect(!noPreview.readsHostSignIn)
    }

    /// Security negative test: a path with `.`, `..`, a double or trailing slash never qualifies,
    /// even where it names the preview folder after standardising, and even when the preview
    /// root itself is given in that form.
    @Test func anUnusualPathNeverReadsTheHostSignIn() {
        let previewRoot = "/Users/a/.aviary-preview"
        for root in [
            "/Users/a/x/../.aviary-preview", "/Users/a/./.aviary-preview",
            "/Users//a/.aviary-preview", "/Users/a/.aviary-preview/", "Users/a/.aviary-preview",
        ] {
            #expect(KeychainScope.standardised(root).hasSuffix(".aviary-preview"))
            let given = KeychainScope(
                root: root, realRoot: "/Users/a/.aviary", previewRoot: previewRoot,
                resolve: Self.plainFolder)
            #expect(!given.readsHostSignIn, "root \(root)")
            let both = KeychainScope(
                root: root, realRoot: "/Users/a/.aviary", previewRoot: root,
                resolve: Self.plainFolder)
            #expect(!both.readsHostSignIn, "root and preview root \(root)")
        }
    }

    /// Security negative test: a preview root that is a symlink, or under a linked folder, or
    /// that does not exist, never qualifies. Real folders in a temporary directory.
    @Test func aLinkedOrMissingPreviewRootNeverReadsTheHostSignIn() throws {
        let manager = FileManager.default
        let made = manager.temporaryDirectory.appendingPathComponent(
            "scope-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: made) }
        let base = try #require(KeychainScope.resolvedPath(made.path))
        let home = base + "/home"
        let target = home + "/.aviary-preview"
        try manager.createDirectory(atPath: target, withIntermediateDirectories: true)
        func scope(_ root: String) -> KeychainScope {
            KeychainScope(root: root, realRoot: home + "/.aviary", previewRoot: root)
        }
        #expect(scope(target).readsHostSignIn, "the plain folder qualifies")

        let other = base + "/other"
        try manager.createDirectory(atPath: other, withIntermediateDirectories: true)
        try manager.createSymbolicLink(
            atPath: other + "/.aviary-preview", withDestinationPath: target)
        #expect(!scope(other + "/.aviary-preview").readsHostSignIn, "a link to the folder")

        try manager.createSymbolicLink(atPath: base + "/linked-home", withDestinationPath: home)
        #expect(!scope(base + "/linked-home/.aviary-preview").readsHostSignIn, "a linked home")

        #expect(!scope(base + "/missing/.aviary-preview").readsHostSignIn, "a missing folder")
    }

    /// Security negative test: a listing sees only its own scope's items. The real scope skips
    /// a test root's items and any `root-` name; a test scope skips the real items.
    @Test func eachScopeListsOnlyItsOwnItems() {
        let test = KeychainScope(root: "/tmp/sandbox/.aviary", realRoot: "/Users/a/.aviary")
        let real = KeychainScope.real.servicePrefix
        func item(_ service: String, _ account: String) -> [String: Any] {
            [kSecAttrService as String: service, kSecAttrAccount as String: account]
        }
        let items = [
            item(real + "gh", "gh"),
            item(real + "root-abc", "root-abc"),
            item(test.servicePrefix + "gh", "gh"),
            item(test.servicePrefix + "npm", "npm"),
        ]
        #expect(KeychainSecretStore.slotNames(in: items).map(\.rawValue) == ["gh"])
        #expect(
            KeychainSecretStore.slotNames(in: items, scope: test).map(\.rawValue) == ["gh", "npm"])
        #expect(!KeychainScope.real.holds("root-abc"))
        #expect(test.holds("root-abc"))
        #expect(SlotName.isValid("root-abc"))
    }

    /// Security negative test: the real scope refuses a `root-` slot before any Keychain call.
    @Test func theRealScopeRefusesARootSlotName() throws {
        let store = KeychainSecretStore(scope: .real)
        let slot = try SlotName("root-0123456789abcdef")
        #expect(throws: AviaryError.self) { try store.write(slot: slot, secret: Secret(text: "x")) }
        #expect(throws: AviaryError.self) { _ = try store.read(slot: slot) }
        #expect(throws: AviaryError.self) { try store.delete(slot: slot) }
    }
}
