import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryConfig

/// The policy of a server (ADR 0015): the judge, the store and what a run meets.
@Suite struct ServerPolicyTests {
    static let server = ServerDefaults.address
    static let spelled = "https://aviary.example.com"
    static let other = "https://policy.other.example"

    static func document(_ id: String, _ version: Int, cpus: Int = 8, more: String = "") -> Data {
        Data(
            """
            schema: 1
            kind: Policy
            id: \(id)
            version: \(version)
            force:
              run:
                vm:
                  cpus: \(cpus)
            \(more)
            """.utf8)
    }

    /// The Keychain, in memory.
    final class Marks: ServerPolicyMarkStore {
        let service = "com.example.mark-of-a-test"
        struct State {
            var data: Data?
            var failsRead = false
            var failsWrite = false
        }
        struct Refused: Error {}
        let state = Mutex(State())

        func read() throws -> Data? {
            try state.withLock {
                if $0.failsRead { throw Refused() }
                return $0.data
            }
        }

        func write(_ data: Data) throws {
            try state.withLock {
                if $0.failsWrite { throw Refused() }
                $0.data = data
            }
        }
    }

    struct Box {
        let folder: String
        let marks = Marks()
        let store: ServerPolicyStore

        init() {
            folder = NSTemporaryDirectory() + "server-policy-" + UUID().uuidString
            store = ServerPolicyStore(folder: folder, marks: marks)
        }

        @discardableResult
        func take(
            _ bytes: Data, from address: String = ServerPolicyTests.server, at: Int64 = 1000
        ) throws -> ServerPolicyVerdict {
            try store.take(address: address, bytes: bytes, fetchedAt: at)
        }

        var active: ActivePolicy? {
            if case .active(let active, _) = store.layer() { return active }
            return nil
        }

        var isUnreadable: Bool {
            if case .unreadable = store.layer() { return true }
            return false
        }

        /// The same folder and Keychain, as a daemon started again meets them.
        var again: ServerPolicyStore { ServerPolicyStore(folder: folder, marks: marks) }

        func remove() { try? FileManager.default.removeItem(atPath: folder) }
    }

    static func isRefused(_ verdict: ServerPolicyVerdict) -> Bool {
        if case .refused = verdict { return true }
        return false
    }

    // MARK: The judge and the store

    @Test func aValidDocumentIsTakenAndKeptByteForByte() throws {
        let box = Box()
        defer { box.remove() }
        let bytes = Self.document("acme", 3)
        #expect(box.store.layer() == .none)
        try box.take(bytes, at: 42)
        let active = try #require(box.active)
        #expect(active.source == .server)
        #expect(active.fetchedAt == 42)
        #expect(FileManager.default.contents(atPath: active.path) == bytes)
        let mode = try FileManager.default.attributesOfItem(atPath: active.path)[.posixPermissions]
        #expect(mode as? Int == 0o600)
    }

    @Test func theSameBytesOnlyMoveTheTimeOfTheFetch() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3), at: 1)
        let verdict = try box.take(Self.document("acme", 3), at: 2)
        guard case .unchanged = verdict else {
            Issue.record("\(verdict)")
            return
        }
        #expect(box.active?.fetchedAt == 2)
    }

    @Test func aLowerVersionIsRefusedAndTheLastGoodOneHolds() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3))
        #expect(Self.isRefused(try box.take(Self.document("acme", 2, cpus: 16))))
        #expect(box.active?.document.version == 3)
        #expect(box.store.status().lastRefusal?.contains("lower") == true)
    }

    @Test func theSameVersionWithOtherBytesIsRefused() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3))
        let held = box.active?.sha384
        #expect(Self.isRefused(try box.take(Self.document("acme", 3, cpus: 16))))
        #expect(box.active?.sha384 == held)
    }

    @Test func anotherIdDoesNotStartTheCountAnew() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3))
        #expect(Self.isRefused(try box.take(Self.document("fresh", 1, cpus: 16))))
        #expect(box.active?.document.id == "acme")
    }

    @Test func anotherSpellingOfTheAddressDoesNotStartTheCountAnew() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3), from: Self.spelled)
        for spelling in [
            "https://AVIARY.example.com/", "HTTPS://aviary.example.com:443",
            "https://aviary.example.com./",
        ] {
            #expect(
                Self.isRefused(try box.take(Self.document("acme", 2), from: spelling)),
                Comment(rawValue: spelling))
        }
        #expect(throws: AviaryError.self) {
            try box.take(Self.document("acme", 4), from: "http://aviary.example.com")
        }
    }

    @Test func anInvalidOrTooLargeDocumentKeepsTheLastGoodOne() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3))
        let bad = try box.take(Data("kind: Policy\nnonsense: [".utf8))
        guard case .refused(_, let diagnostics) = bad else {
            Issue.record("\(bad)")
            return
        }
        #expect(!diagnostics.isEmpty)
        var large = Self.document("acme", 4)
        large.append(Data(("\n# " + String(repeating: "a", count: 1_048_576)).utf8))
        #expect(Self.isRefused(try box.take(large)))
        #expect(box.active?.document.version == 3)
    }

    @Test func changedOrMissingBytesAreUnreadableUntilTheNextFetch() throws {
        let box = Box()
        defer { box.remove() }
        let bytes = Self.document("acme", 3)
        try box.take(bytes)
        let path = try #require(box.active?.path)
        try Self.document("acme", 3, cpus: 16).write(to: URL(fileURLWithPath: path))
        #expect(box.isUnreadable)
        try FileManager.default.removeItem(atPath: path)
        #expect(box.isUnreadable)
        try FileManager.default.removeItem(atPath: box.folder)
        #expect(box.isUnreadable)
        #expect(box.store.status().unreadable)
        try box.take(bytes)
        #expect(box.active?.document.version == 3)
    }

    @Test func theMarkStaysAfterASignOut() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3))
        try box.store.forget()
        #expect(box.store.layer() == .none)
        #expect(box.again.layer() == .none)
        // Signed in again to a server that went back: the last good one holds, never nothing.
        #expect(Self.isRefused(try box.take(Self.document("acme", 2))))
        #expect(box.active?.document.version == 3)
    }

    @Test func aSignInWhoseFirstDocumentIsRefusedStopsRuns() throws {
        let box = Box()
        defer { box.remove() }
        #expect(Self.isRefused(try box.take(Data("not: a policy".utf8))))
        #expect(box.isUnreadable)
        try box.store.forget()
        #expect(box.store.layer() == .none)
    }

    @Test func aServerWithoutAPolicySignsInWithNoLayer() throws {
        let box = Box()
        defer { box.remove() }
        let verdict = try box.store.take(address: Self.server, bytes: nil, fetchedAt: 1)
        #expect(verdict == .noPolicy)
        #expect(box.store.layer() == .none)
        #expect(box.again.layer() == .none)
        let status = box.store.status()
        #expect(status.address == Self.server && status.offersNone && !status.unreadable)
        try box.take(Self.document("acme", 3))
        #expect(box.active != nil && !box.store.status().offersNone)
    }

    @Test func aServerThatNoLongerOffersOneDoesNotWithdrawIt() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3))
        _ = try box.store.take(address: Self.server, bytes: nil, fetchedAt: 2)
        #expect(box.active?.document.version == 3)
        #expect(box.store.status().offersNone)
        try box.store.forget()
        _ = try box.store.take(address: Self.server, bytes: nil, fetchedAt: 3)
        #expect(box.active?.document.version == 3)
        #expect(Self.isRefused(try box.take(Self.document("acme", 2))))
    }

    @Test func aKeychainThatCannotAnswerIsNeverNoPolicy() throws {
        let box = Box()
        defer { box.remove() }
        box.marks.state.withLock { $0.failsRead = true }
        #expect(box.isUnreadable)
        box.marks.state.withLock { $0.failsRead = false }
        try box.take(Self.document("acme", 3))
        box.marks.state.withLock { $0.failsRead = true }
        if case .unreadable = box.again.layer() {} else { Issue.record("not unreadable") }
        #expect(throws: AviaryError.self) { try box.again.forget() }
    }

    @Test func aWriteThatStopsBeforeTheMarkLeavesTheOldDocument() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3))
        box.marks.state.withLock { $0.failsWrite = true }
        #expect(throws: AviaryError.self) { try box.take(Self.document("acme", 4, cpus: 2)) }
        #expect(box.active?.document.version == 3)
        #expect(box.again.layer() == box.store.layer())
    }

    // MARK: What a run meets

    static let home = "/fake/home"
    static let system = "/fake/Library/Application Support/Aviary/policy.yaml"

    static func loader(
        own: Data? = nil, system: Data? = nil, server: (any ServerPolicyReading)?
    ) -> ConfigLoader {
        let files = PolicySourceTests.FakeFileSystem()
        if let own {
            files.items[home + "/.aviary/policy.yaml"] = .init(kind: .file, data: own)
        }
        if let system {
            files.items[Self.system] = .init(kind: .file, data: system)
            files.items[(Self.system as NSString).deletingLastPathComponent] =
                .init(kind: .directory, mode: 0o755)
        }
        return ConfigLoader(
            homeDirectory: home, fileSystem: files, physicalMemory: 64 << 30, clock: { Date() },
            systemPolicyPath: Self.system, serverPolicy: server)
    }

    private static func resolve(_ loader: ConfigLoader) throws -> RunConfigResolver.Resolved {
        try RunConfigResolver(loader: loader).resolve(loader.load(), projectFolder: nil)
    }

    private static func refusal(_ loader: ConfigLoader) -> String {
        do {
            _ = try resolve(loader)
            return ""
        } catch {
            return (error as? AviaryError)?.message ?? "\(error)"
        }
    }

    @Test func theSystemsPolicyAndTheServersBothHoldAndTheStricterWins() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3, cpus: 8), at: 7)
        for (cpus, expected) in [(2, 2), (16, 8)] {
            let resolved = try Self.resolve(
                Self.loader(
                    system: Self.document("admin", 1, cpus: cpus), server: box.store))
            let tree = resolved.output.config.tree
            #expect(tree["run"]?["vm"]?["cpus"]?.int == expected)
            let stamp = try #require(resolved.policyStamp)
            #expect(stamp.source == .server)
            #expect(stamp.id == "acme" && stamp.version == 3 && stamp.fetchedAt == 7)
            #expect(stamp.layers?.map(\.source) == [.server, .system])
            #expect(stamp.layers?.map(\.id) == ["acme", "admin"])
            #expect(stamp.layers?.map(\.fetchedAt) == [7, nil])
        }
    }

    @Test func theServerAloneNamesOneDocument() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3))
        let resolved = try Self.resolve(Self.loader(server: box.store))
        let stamp = try #require(resolved.policyStamp)
        #expect(stamp.source == .server && stamp.layers == nil)
    }

    @Test func policiesThatCannotHoldTogetherRefuseTheRun() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3, cpus: 8))
        let own = Data(
            "schema: 1\nkind: Policy\nid: mine\nversion: 1\nallow:\n  run.vm.cpus: {max: 4}\n".utf8)
        let message = Self.refusal(Self.loader(own: own, server: box.store))
        #expect(message.contains("cannot hold together"), Comment(rawValue: message))
        #expect(message.contains("acme") && message.contains("mine"))
        let snapshot = Self.loader(own: own, server: box.store).load()
        #expect(snapshot.policy.stopsRuns)
        #expect(snapshot.policyInForce?.isClosed == true)
    }

    @Test func bytesThatDoNotFitTheMarkRefuseTheRun() throws {
        let box = Box()
        defer { box.remove() }
        try box.take(Self.document("acme", 3))
        let loader = Self.loader(server: box.store)
        let path = try #require(box.active?.path)
        #expect(try Self.resolve(loader).policyStamp != nil)
        try Self.document("acme", 9, cpus: 16).write(to: URL(fileURLWithPath: path))
        #expect(Self.refusal(loader).contains("server's policy cannot be read"))
        #expect(loader.load().policyInForce?.isClosed == true)
        try FileManager.default.removeItem(atPath: path)
        #expect(Self.refusal(loader).contains("missing"))
    }

    @Test func anInvalidFileOfThisMacNeverLeavesAPolicyWithoutTheServers() throws {
        let box = Box()
        defer { box.remove() }
        let files = PolicySourceTests.FakeFileSystem()
        let path = Self.home + "/.aviary/policy.yaml"
        files.items[path] = .init(kind: .file, data: Self.document("mine", 1, cpus: 16))
        let loader = ConfigLoader(
            homeDirectory: Self.home, fileSystem: files, physicalMemory: 64 << 30,
            clock: { Date() }, serverPolicy: box.store)
        _ = loader.load()
        try box.take(Self.document("acme", 3))
        files.items[path] = .init(kind: .file, data: Data("nonsense".utf8))
        #expect(loader.load().policyInForce?.isClosed == true)
    }

    @Test func withNobodySignedInNothingChanges() throws {
        let box = Box()
        defer { box.remove() }
        let own = Self.document("mine", 1, cpus: 2)
        let plain = Self.loader(own: own, server: nil).load()
        let signedOut = Self.loader(own: own, server: box.store).load()
        #expect(plain.policy == signedOut.policy)
        #expect(plain.policyInForce == signedOut.policyInForce)
    }
}

/// Rule 3 of ADR 0014 at the server's layer: who may put the server's document away.
@Suite struct ServerPolicyRuleThreeTests {
    private func combined(system: Bool, _ own: Data) throws -> (ServerPolicyTests.Box, PolicyState)
    {
        let box = ServerPolicyTests.Box()
        try box.take(ServerPolicyTests.document("acme", 3, cpus: 8))
        let state = ServerPolicyTests.loader(
            own: system ? nil : own, system: system ? own : nil, server: box.store
        ).load().policy
        return (box, state)
    }

    private static func free(_ version: Int) -> Data {
        Data("schema: 1\nkind: Policy\nid: acme\nversion: \(version)\n".utf8)
    }

    @Test func theOwnFileWithTheServersIdAndAHigherVersionPutsNothingAway() throws {
        let (box, state) = try combined(system: false, Self.free(999))
        defer { box.remove() }
        guard case .active(let active) = state else {
            Issue.record("\(state)")
            return
        }
        #expect(active.document.force["run"]?["vm"]?["cpus"]?.int == 8)
        #expect(active.source == .server)
        #expect(active.documents.map(\.source) == [.server, .person])
    }

    @Test func theSystemFileWithTheServersIdAndAHigherVersionHoldsAlone() throws {
        let (box, state) = try combined(system: true, Self.free(999))
        defer { box.remove() }
        guard case .active(let active) = state else {
            Issue.record("\(state)")
            return
        }
        #expect(active.source == .system && active.document.version == 999)
        #expect(active.document.force["run"] == nil)
        #expect(active.documents.isEmpty)
    }

    @Test func theOwnFileWithTheServersIdAndVersionAndOtherBytesRefuses() throws {
        let (box, state) = try combined(system: false, Self.free(3))
        defer { box.remove() }
        guard case .refused(_, let message, _) = state else {
            Issue.record("\(state)")
            return
        }
        #expect(message.contains("same id and version"))
    }
}
