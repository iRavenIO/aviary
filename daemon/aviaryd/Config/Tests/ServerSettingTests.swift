import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The server in force, the administrator's `managed.yaml` and a required sign-in (ADR 0015).
/// The file is in a fake file system; no test reads the real one.
@Suite struct ServerSettingTests {
    static let home = "/fake/home"
    static let folder = "/fake/Library/Application Support/Aviary"
    static let managedPath = folder + "/managed.yaml"
    static let globalPath = home + "/.aviary/config.yaml"
    static let company = "https://aviary.company.example"
    static let mine = "https://mine.example"

    static func managed(_ more: String = "  signInRequired: true\n") -> String {
        "schema: 1\nkind: Managed\nserver:\n  address: \(company)\n" + more
    }

    static func global(_ server: String) -> String {
        "schema: 1\nkind: Global\nserver:\n  address: \(server)\n  clientId: mine-1\n"
    }

    struct Box {
        let files = PolicySourceTests.FakeFileSystem()
        let server = ServerPolicyTests.Box()

        func put(_ text: String?, at path: String) {
            files.items[path] = text.map { .init(kind: .file, data: Data($0.utf8)) }
        }

        /// The administrator's file, owned as given.
        func manage(_ text: String?, owner: UInt32 = 0, mode: Int = 0o644) {
            files.items[ServerSettingTests.folder] = .init(kind: .directory, mode: 0o755)
            files.items[ServerSettingTests.managedPath] = text.map {
                .init(kind: .file, owner: owner, mode: mode, data: Data($0.utf8))
            }
        }

        var loader: ConfigLoader {
            ConfigLoader(
                homeDirectory: ServerSettingTests.home, fileSystem: files,
                physicalMemory: 64 << 30, clock: { Date() }, serverPolicy: server.store,
                managedPath: ServerSettingTests.managedPath)
        }

        func signIn(_ address: String, version: Int = 1) throws {
            try server.take(ServerPolicyTests.document("acme", version), from: address)
        }

        /// Why a new run is refused, or "".
        func refusal(overrides: ConfigNode? = nil) -> String {
            let loader = loader
            do {
                _ = try RunConfigResolver(loader: loader).resolve(
                    loader.load(), projectFolder: nil, runOverrides: overrides)
                return ""
            } catch {
                return (error as? AviaryError)?.message ?? "\(error)"
            }
        }
    }

    // MARK: Which server

    @Test func theAdministratorsThenThePersonsThenTheDefault() {
        let box = Box()
        defer { box.server.remove() }
        #expect(box.loader.load().server == ServerSetting())
        box.put(Self.global(Self.mine), at: Self.globalPath)
        let own = box.loader.load().server
        #expect(own.address == Self.mine && own.clientId == "mine-1" && own.source == .person)
        box.put("schema: 1\nkind: Global\nserver:\n  clientId: mine-1\n", at: Self.globalPath)
        #expect(box.loader.load().server.address == ServerDefaults.address)
        box.put(Self.global(Self.mine), at: Self.globalPath)
        box.manage(Self.managed())
        let set = box.loader.load().server
        #expect(set.address == Self.company && set.source == .managed && set.signInRequired)
        // The managed address never goes with the person's client id.
        #expect(set.clientId == nil)
    }

    @Test func theDefaultServerBringsItsClient() {
        #expect(ServerSetting().clientId == ServerDefaults.clientId)
        #expect(ServerSetting(address: Self.mine).clientId == nil)
        #expect(ServerSetting(clientId: "own").clientId == "own")
        #expect(ServerSettingSource.isClientId(ServerDefaults.clientId))
    }

    @Test(arguments: [(UInt32(501), 0o644), (UInt32(0), 0o664), (UInt32(0), 0o646)])
    func aFileThatIsNotRootsAloneIsIgnoredWithANotice(owner: UInt32, mode: Int) {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed(), owner: owner, mode: mode)
        let snapshot = box.loader.load()
        #expect(snapshot.server.source == .standard && !snapshot.server.signInRequired)
        #expect(snapshot.server.notices.count == 1)
        #expect(snapshot.startRefusal == nil)
    }

    @Test func aLinkedFileIsIgnored() {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed())
        box.files.items[Self.managedPath]?.kind = .symbolicLink
        #expect(box.loader.load().server.source == .standard)
        #expect(box.loader.load().server.notices.count == 1)
    }

    @Test(arguments: [
        "nonsense: [", "schema: 2\nkind: Managed\nserver:\n  address: https://a.example\n",
        "schema: 1\nkind: Managed\nserver:\n  address: http://a.example\n",
        "schema: 1\nkind: Managed\nserver:\n  signInRequired: true\n",
        "schema: 1\nkind: Managed\nserver:\n  address: https://a.example\n  clientId: a b\n",
        "schema: 1\nkind: Managed\nserver:\n  address: https://a.example\n  signInRequired: 1\n",
        "schema: 1\nkind: Managed\nmore: 1\nserver:\n  address: https://a.example\n",
    ])
    func aFileThatCountsAndIsNotValidStopsNewRuns(text: String) {
        let box = Box()
        defer { box.server.remove() }
        box.manage(text)
        #expect(box.refusal().contains(Self.managedPath), Comment(rawValue: box.refusal()))
        #expect(box.loader.load().server.address == nil)
    }

    // MARK: A required sign-in

    @Test func nothingStartsUntilSignedInToExactlyThatServer() throws {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed())
        #expect(box.refusal().contains("your administrator asks you to sign in"))
        try box.signIn(Self.mine)
        #expect(box.refusal().contains(Self.company))
        try box.signIn(Self.company)
        #expect(box.refusal() == "")
        try box.server.store.forget()
        #expect(box.refusal().contains("sign in"))
    }

    @Test func aServerThatOffersNoPolicyCountsAsSignedIn() throws {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed())
        _ = try box.server.store.take(address: Self.company, bytes: nil, fetchedAt: 1)
        #expect(box.refusal() == "")
    }

    @Test func nothingOfThePersonGetsAroundIt() throws {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed())
        try box.signIn(Self.mine)
        // The Global file.
        box.put(Self.global(Self.mine), at: Self.globalPath)
        #expect(box.refusal().contains(Self.company))
        // A project file cannot name a server at all.
        box.put(
            "schema: 1\nkind: Project\nproject: {id: p-abc123, path: /work/p}\n"
                + "server:\n  address: \(Self.mine)\n",
            at: Self.home + "/.aviary/projects/p-abc123/config.yaml")
        #expect(box.loader.load().server.address == Self.company)
        #expect(box.refusal().contains("sign in"))
        // A run's own values, as a flag gives them.
        let mark = SourceMark(file: "flag", line: 1, column: 1)
        let override = ConfigNode(
            .mapping([
                .init(
                    key: "server", keyMark: mark,
                    value: ConfigNode(.mapping([]), mark: mark))
            ]), mark: mark)
        #expect(box.refusal(overrides: override).contains("sign in"))
        // The person's own policy.
        box.put(
            "schema: 1\nkind: Policy\nid: mine\nversion: 1\nforce:\n  server:\n    address: "
                + Self.mine + "\n", at: Self.home + "/.aviary/policy.yaml")
        #expect(box.loader.load().server.address == Self.company)
        #expect(box.refusal() != "")
    }

    @Test func whatStartsNothingIsNotHeldBack() throws {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed())
        let loader = box.loader
        _ = try RunConfigResolver(loader: loader).resolve(
            loader.load(), projectFolder: nil, starting: false)
        #expect(try RunConfigResolver(loader: loader).daemonSettings(loader.load()).problem == nil)
        #expect(loader.load().policyInForce == nil)
    }

    // MARK: Fetches that fail

    @Test func aRefusedFirstDocumentStopsRunsThoughTheServerHadNone() throws {
        let box = Box()
        defer { box.server.remove() }
        let address = ServerDefaults.address
        _ = try box.server.store.take(address: address, bytes: nil, fetchedAt: 1)
        #expect(box.refusal() == "")
        let bad = Data("schema: 1\nkind: Policy\nid: acme\nversion: 1\nlater: 1\n".utf8)
        #expect(ServerPolicyTests.isRefused(try box.server.take(bad, from: address)))
        #expect(box.server.isUnreadable)
        #expect(box.refusal().contains("server's policy"))
        try box.signIn(address, version: 2)
        #expect(box.refusal() == "" && box.server.active?.document.version == 2)
    }

    @Test(arguments: ServerFetchFailure.allCases)
    func aFailedFetchSignsInAndWithoutADocumentStopsRuns(failure: ServerFetchFailure) throws {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed())
        try box.server.store.reportFailure(address: Self.company, reason: failure, at: 5)
        let refusal = box.refusal()
        // Signed in, so the administrator's demand is met: what stops the run is the policy.
        #expect(!refusal.contains("asks you to sign in"), Comment(rawValue: refusal))
        #expect(refusal.contains("no policy was fetched from " + Self.company))
        #expect(box.server.store.signedInAddress() == Self.company)
        #expect(box.server.store.status().lastFailure?.reason == failure)
        try box.signIn(Self.company)
        #expect(box.refusal() == "" && box.server.store.status().lastFailure == nil)
    }

    @Test func aDocumentFromBeforeHoldsWhenAFetchFailsAfterANewSignIn() throws {
        let box = Box()
        defer { box.server.remove() }
        let address = ServerDefaults.address
        try box.signIn(address, version: 3)
        try box.server.store.forget()
        try box.server.store.reportFailure(address: address, reason: .serverFault, at: 5)
        #expect(box.refusal() == "" && box.server.active?.document.version == 3)
    }

    @Test func aFailureNeitherAddsNorRemovesWhatTheServerHolds() throws {
        let box = Box()
        defer { box.server.remove() }
        let address = ServerDefaults.address
        _ = try box.server.store.take(address: address, bytes: nil, fetchedAt: 1)
        try box.server.store.forget()
        try box.server.store.reportFailure(address: address, reason: .notReachable, at: 5)
        #expect(box.refusal() == "" && box.server.store.status().offersNone)
    }

    @Test(arguments: ServerFetchFailure.allCases)
    func afterNoneOnlyAFailureThatShowsAPolicyStopsRuns(failure: ServerFetchFailure) throws {
        let box = Box()
        defer { box.server.remove() }
        let address = ServerDefaults.address
        _ = try box.server.store.take(address: address, bytes: nil, fetchedAt: 1)
        try box.server.store.reportFailure(address: address, reason: failure, at: 5)
        let shows = [.tooLarge, .refusedByServer, .noDocuments].contains(failure)
        #expect(box.server.isUnreadable == shows)
        #expect(box.refusal().isEmpty == !shows)
        // A new "none" ends it.
        _ = try box.server.store.take(address: address, bytes: nil, fetchedAt: 9)
        #expect(box.refusal() == "")
    }

    /// What the sentence promises: signing out helps, unless the administrator requires the account.
    @Test(arguments: [false, true])
    func signingOutOfAServerWithoutDocuments(required: Bool) throws {
        let box = Box()
        defer { box.server.remove() }
        if required { box.manage(Self.managed()) }
        let address = required ? Self.company : ServerDefaults.address
        try box.server.store.reportFailure(address: address, reason: .noDocuments, at: 5)
        let refusal = box.refusal()
        #expect(refusal.contains("It needs Odin 0.6.0. Sign out"), Comment(rawValue: refusal))
        try box.server.store.forget()
        let after = box.refusal()
        #expect(after.isEmpty == !required, Comment(rawValue: after))
        #expect(after.contains("sign in") == required, Comment(rawValue: after))
    }

    /// The message about the mark comes before the demand to sign in, which cannot help.
    @Test func aMarkThatCannotBeReadIsSaidFirst() throws {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed())
        try box.server.marks.write(Data("not a mark".utf8))
        let refusal = box.refusal()
        #expect(refusal.contains("mark in the Keychain"), Comment(rawValue: refusal))
    }

    // MARK: The mark

    /// A sign-in that lands right after the store was read changes nothing in that load.
    @Test func theLayerAndTheSignInAreOneReading() throws {
        struct Landing: ServerPolicyReading {
            let store: ServerPolicyStore
            func read(following address: String?) -> ServerPolicyRead {
                let read = store.read(following: address)
                _ = try? store.take(
                    address: ServerSettingTests.company, bytes: nil, fetchedAt: 1)
                return read
            }
        }
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed())
        let loader = ConfigLoader(
            homeDirectory: Self.home, fileSystem: box.files, physicalMemory: 64 << 30,
            clock: { Date() }, serverPolicy: Landing(store: box.server.store),
            managedPath: Self.managedPath)
        #expect(loader.load().startRefusal != nil)
    }

    @Test func aMarkThatIsNoMarkStopsRunsAndSaysHowToRemoveIt() throws {
        let box = Box()
        defer { box.server.remove() }
        try box.server.marks.write(Data("not a mark".utf8))
        let store = ServerPolicyStore(folder: box.server.folder, marks: box.server.marks)
        guard case .unreadable(_, let reason) = store.layer() else {
            Issue.record("readable")
            return
        }
        #expect(reason.contains("-s com.example.mark-of-a-test -a mark"))
        #expect(throws: AviaryError.self) {
            _ = try store.take(address: Self.mine, bytes: nil, fetchedAt: 1)
        }
        #expect(throws: AviaryError.self) { try store.forget() }
        #expect(throws: AviaryError.self) {
            try store.reportFailure(address: Self.mine, reason: .serverFault, at: 1)
        }
    }

    // MARK: An administrator's file that cannot be examined

    @Test(arguments: ["managed.yaml", "policy.yaml"])
    func whatCannotBeExaminedBelowRootsFolderStopsRuns(name: String) {
        let box = Box()
        defer { box.server.remove() }
        let path = Self.folder + "/" + name
        box.files.items[Self.folder] = .init(kind: .directory, mode: 0o700)
        box.files.items[path] = .init(kind: .other, examinable: false)
        let loader = ConfigLoader(
            homeDirectory: Self.home, fileSystem: box.files, physicalMemory: 64 << 30,
            clock: { Date() }, systemPolicyPath: Self.folder + "/policy.yaml",
            managedPath: Self.managedPath)
        let snapshot = loader.load()
        #expect(snapshot.policy.stopsRuns || snapshot.startRefusal != nil)
        // In a folder somebody else may write, the same file is left aside.
        box.files.items[Self.folder]?.mode = 0o777
        let other = loader.load()
        #expect(!other.policy.stopsRuns && other.startRefusal == nil)
        #expect(!(other.server.notices + other.policy.notices).isEmpty)
    }

    @Test func aFileThatChangedDuringOneReadIsReadAgain() {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed())
        let swapped = FileOwnership(
            ownerID: 0, permissions: 0o644, kind: .file,
            identity: FileIdentity(device: 1, inode: 99))
        box.files.items[Self.managedPath]?.opened = swapped
        box.files.items[Self.managedPath]?.swappedOnce = true
        #expect(box.loader.load().server.source == .managed)
        box.files.items[Self.managedPath]?.opened = swapped
        box.files.items[Self.managedPath]?.swappedOnce = false
        #expect(box.loader.load().startRefusal != nil)
        #expect(box.loader.load().server.address == nil)
    }

    // MARK: A change of the server

    @Test func aChangeOfTheServerForgetsTheSignInAndKeepsTheCount() throws {
        let box = Box()
        defer { box.server.remove() }
        box.put(Self.global(Self.mine), at: Self.globalPath)
        try box.signIn(Self.mine, version: 3)
        #expect(box.loader.load().policy.stopsRuns == false)
        #expect(box.server.store.signedInAddress() == Self.mine)
        // managed.yaml appears between two starts of the daemon.
        box.manage(Self.managed(""))
        #expect(box.loader.load().policy == .absent)
        #expect(box.server.store.signedInAddress() == nil)
        #expect(box.server.store.status().needsSignOut)
        box.manage(nil)
        _ = box.loader.load()
        #expect(
            ServerPolicyTests.isRefused(
                try box.server.take(
                    ServerPolicyTests.document("acme", 2), from: Self.mine)))
        #expect(box.server.active?.document.version == 3)
        #expect(!box.server.store.status().needsSignOut)
    }

    @Test func aSettingsFileThatCannotBeReadForgetsNothing() throws {
        let box = Box()
        defer { box.server.remove() }
        box.put(Self.global(Self.mine), at: Self.globalPath)
        try box.signIn(Self.mine)
        box.put("nonsense: [", at: Self.globalPath)
        _ = box.loader.load()
        #expect(box.server.store.signedInAddress() == Self.mine)
    }

    // MARK: The person's keys and what is closed

    @Test(arguments: [
        "server:\n  address: http://a.example\n", "server:\n  clientId: \"a b\"\n",
    ])
    func theGlobalFileRefusesABadAddressOrClientId(text: String) {
        let box = Box()
        defer { box.server.remove() }
        box.put("schema: 1\nkind: Global\n" + text, at: Self.globalPath)
        #expect(box.loader.load().global.isInvalid)
    }

    @Test func theAdministratorsFileClosesTheServersKeys() {
        let box = Box()
        defer { box.server.remove() }
        box.manage(Self.managed("  clientId: corp\n"))
        let loader = box.loader
        let rows = ConfigKeyRows.make(
            snapshot: loader.load(), resolver: RunConfigResolver(loader: loader)
        ).rows
        for (path, value) in [("server.address", Self.company), ("server.clientId", "corp")] {
            let row = rows.first { $0.path == path }
            #expect(row?.isClosed == true && row?.value == value)
            #expect(row?.policyId == "managed.yaml")
        }
    }

    @Test func aClosedKeyNamesTheDocumentThatClosesIt() throws {
        let box = Box()
        defer { box.server.remove() }
        box.put("schema: 1\nkind: Global\n", at: Self.globalPath)
        try box.signIn(ServerDefaults.address)
        box.put(
            "schema: 1\nkind: Policy\nid: mine\nversion: 2\nforce:\n  run:\n    vm:\n"
                + "      memory: 6GB\n", at: Self.home + "/.aviary/policy.yaml")
        let loader = box.loader
        let rows = ConfigKeyRows.make(
            snapshot: loader.load(), resolver: RunConfigResolver(loader: loader)
        ).rows
        let cpus = rows.first { $0.path == "run.vm.cpus" }
        #expect(cpus?.isClosed == true && cpus?.policyId == "acme" && cpus?.policyVersion == 1)
        let memory = rows.first { $0.path == "run.vm.memory" }
        #expect(memory?.policyId == "mine" && memory?.policyVersion == 2)
    }

    /// The default server is written in one place of the programs.
    @Test func theDefaultAddressIsWrittenOnce() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var found: [String] = []
        for folder in ["daemon", "cli", "shared", "apps", "schemas"] {
            let files = FileManager.default.enumerator(
                at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])
            while let file = files?.nextObject() as? URL {
                guard ["swift", "json", "yaml", "plist"].contains(file.pathExtension),
                    !file.pathComponents.contains("Tests"),
                    let text = try? String(contentsOf: file, encoding: .utf8)
                else { continue }
                if text.contains("//aviary.iraven.io") { found.append(file.lastPathComponent) }
            }
        }
        #expect(found == ["ServerSetting.swift"])
    }
}
