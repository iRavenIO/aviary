import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import Synchronization
import Testing

@testable import aviaryd

// The run tab's rows carry the policy's lock and limits,
// and `configKeys` lists every policy or preference key with its folded value. The policy is the
// person's file in the sandbox root; no test reads the real `~/.aviary` or `/Library`.

private func raw(_ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void) async
    -> (Data?, Data?)
{
    await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
}

final class ServerMarks: ServerPolicyMarkStore {
    let service = "com.example.mark-of-a-test"
    private struct Unreadable: Error {}
    private let data = Mutex<Data?>(nil)
    let unreadable = Mutex(false)
    func read() throws -> Data? {
        if unreadable.withLock({ $0 }) { throw Unreadable() }
        return data.withLock { $0 }
    }
    let unwritable = Mutex(false)
    func write(_ bytes: Data) throws {
        if unwritable.withLock({ $0 }) { throw Unreadable() }
        data.withLock { $0 = bytes }
    }
}

/// ADR 0015: the three calls, over a fake Keychain and a temporary folder.
@Suite struct ServerPolicyAPITests {
    private func answer(_ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void) async throws
        -> ServerPolicyReply
    {
        let made = await raw(call)
        return try XPCEnvelope.decodeReply(
            ServerPolicyReply.self, payload: made.0, error: made.1)
    }

    @Test func aFailedFetchAndWhatIsNotKeptAreAnswered() async throws {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        var services = fixture.services
        let folder = NSTemporaryDirectory() + "server-api-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let marks = ServerMarks()
        services.serverPolicy = ServerPolicyStore(folder: folder, marks: marks)
        let loader = services.config.loader
        services.config = ConfigStore(
            homeDirectory: loader.homeDirectory, root: loader.root,
            fileSystem: LocalConfigStoreFileSystem(), physicalMemory: 16 << 30, clock: { Date() },
            serverPolicy: services.serverPolicy)
        let api = DaemonAPI(services: services, state: ServeState())
        func report(_ server: String) async throws -> ServerPolicyReply {
            let request = try XPCEnvelope.encode(
                ReportFetchFailureRequest(server: server, reason: .refusedByServer, at: 7))
            return try await answer { api.reportFetchFailure(request: request, reply: $0) }
        }
        func take(_ bytes: Int, _ version: Int) async throws -> ServerPolicyReply {
            var text = "schema: 1\nkind: Policy\nid: acme\nversion: \(version)\n#"
            text += String(repeating: "x", count: bytes - text.utf8.count)
            let request = try XPCEnvelope.encode(
                TakeServerPolicyRequest(
                    server: ServerDefaults.address, document: Data(text.utf8), fetchedAt: 9))
            return try await answer { api.takeServerPolicy(request: request, reply: $0) }
        }
        await #expect(throws: AviaryError.self) { _ = try await report("https://a.example") }
        marks.unwritable.withLock { $0 = true }
        #expect(try await report(ServerDefaults.address).kept == false)
        #expect(try await take(100, 1).kept == false)
        marks.unwritable.withLock { $0 = false }
        let failed = try await report(ServerDefaults.address)
        #expect(failed.kept && failed.server == ServerDefaults.address && failed.unreadable)
        #expect(failed.lastFailure == ServerFetchFailureRecord(reason: .refusedByServer, at: 7))
        #expect(failed.refusal?.contains("refused your account") == true)
        // A reason this daemon does not know stops new runs like a refusal. It is never dropped.
        #expect(try await answer { api.forgetServerPolicy(reply: $0) }.kept)
        let unknown = Data(
            #"{"server":"\#(ServerDefaults.address)","reason":"ofALaterApp","at":8}"#.utf8)
        let later: ServerPolicyReply = try await answer {
            api.reportFetchFailure(request: unknown, reply: $0)
        }
        #expect(later.kept && later.unreadable && later.refusal != nil)
        #expect(later.lastFailure == ServerFetchFailureRecord(reason: .refusedByServer, at: 8))
        // One limit of size, the judge's: 1 MiB comes through the call.
        for (size, version) in [(300 << 10, 2), (ServerPolicyJudge.largestDocument, 3)] {
            let taken = try await take(size, version)
            #expect(taken.outcome == .taken && taken.version == version)
            #expect(taken.kept && taken.lastFailure == nil)
        }
        marks.unwritable.withLock { $0 = true }
        #expect(try await answer { api.forgetServerPolicy(reply: $0) }.kept == false)
    }

    @Test func theReplyNamesAnAdministratorsFileThatIsIgnored() async throws {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        var services = fixture.services
        let folder = NSTemporaryDirectory() + "server-api-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(
            atPath: folder, withIntermediateDirectories: true)
        // A file of this person's: never the administrator's.
        let managed = folder + "/managed.yaml"
        try Data("schema: 1\n".utf8).write(to: URL(fileURLWithPath: managed))
        services.serverPolicy = ServerPolicyStore(folder: folder, marks: ServerMarks())
        let loader = services.config.loader
        services.config = ConfigStore(
            homeDirectory: loader.homeDirectory, root: loader.root,
            fileSystem: LocalConfigStoreFileSystem(), physicalMemory: 16 << 30, clock: { Date() },
            serverPolicy: services.serverPolicy, managedPath: managed)
        let api = DaemonAPI(services: services, state: ServeState())
        let reply = try await answer { api.serverPolicy(reply: $0) }
        #expect(reply.notices.count == 1)
        #expect(reply.notices.first?.hasPrefix(managed + ": this file is ignored") == true)
    }

    @Test func aDocumentIsTakenRefusedAndForgotten() async throws {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        var services = fixture.services
        let folder = NSTemporaryDirectory() + "server-api-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: folder) }
        services.serverPolicy = ServerPolicyStore(folder: folder, marks: ServerMarks())
        let api = DaemonAPI(services: services, state: ServeState())
        func take(_ version: Int, _ server: String = ServerDefaults.address) async throws
            -> ServerPolicyReply
        {
            let request = try XPCEnvelope.encode(
                TakeServerPolicyRequest(
                    server: server,
                    document: Data(
                        "schema: 1\nkind: Policy\nid: acme\nversion: \(version)\n".utf8),
                    fetchedAt: 9))
            return try await answer { api.takeServerPolicy(request: request, reply: $0) }
        }
        let taken = try await take(3)
        #expect(taken.outcome == .taken && taken.version == 3 && taken.fetchedAt == 9)
        let lower = try await take(2)
        #expect(lower.outcome == .refused && lower.version == 3 && lower.lastRefusal != nil)
        await #expect(throws: AviaryError.self) { _ = try await take(4, "http://a.example") }
        // A document of another server than the one in force is not taken.
        await #expect(throws: AviaryError.self) { _ = try await take(4, "https://a.example") }
        let request = try XPCEnvelope.encode(
            TakeServerPolicyRequest(server: ServerDefaults.address, document: nil, fetchedAt: 10))
        let none = try await answer { api.takeServerPolicy(request: request, reply: $0) }
        #expect(none.outcome == .noPolicy && none.offersNone && none.version == 3)
        let gone = try await answer { api.forgetServerPolicy(reply: $0) }
        #expect(gone.server == nil && gone.version == nil)
        #expect(try await answer { api.serverPolicy(reply: $0) } == gone)
    }
}

private final class QuietGateway: RunGatewayPushing {
    func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {}
    func push(removeRule id: String, run: RunID) async throws(AviaryError) {}
    func push(setMode: GatewayMode, run: RunID) async throws(AviaryError) -> GatewayMode {
        .allowlist
    }
    func livePolicy(run: RunID) -> RunGateway.LivePolicy? { nil }
}

@Suite struct PolicyRowsTests {
    static let policyText = """
        schema: 1
        kind: Policy
        id: acme
        version: 7
        force:
          run:
            network:
              mode: allowlist
        defaults:
          run:
            vm:
              memory: 6GB
            agent:
              model: sonnet
        allow:
          run.vm.cpus: {min: 2, max: 8}
          run.agent.effort: [low, medium]
        """

    private struct Setup {
        let fixture: ServeFixture
        let api: DaemonAPI
        let run: Run
        var policyPath: String { fixture.box.sandbox.root + "/" + ConfigRoot.policyFileName }
    }

    private func setup(policy: Bool, text: String? = nil, global: String? = nil) throws -> Setup {
        let runs = FakeRuns(order: Shared([]))
        let id = FakeRuns.newID()
        runs.active.withLock { $0 = [id] }
        let stored = FakeReader.run(id, state: .running)
        let fixture = try ServeFixture(runs: runs, stored: [stored])
        var services = fixture.services
        services.allow = LiveAllowRules(
            store: services.config, root: ConfigRoot(path: fixture.box.sandbox.root),
            gateways: QuietGateway())
        let s = Setup(
            fixture: fixture, api: DaemonAPI(services: services, state: ServeState()), run: stored)
        if policy {
            try (text ?? Self.policyText).write(
                toFile: s.policyPath, atomically: true, encoding: .utf8)
        }
        if let global {
            try global.write(
                toFile: s.fixture.box.sandbox.globalPath, atomically: true, encoding: .utf8)
        }
        return s
    }

    private func rows(_ s: Setup) async throws -> [RunSettingRow] {
        let body = try XPCEnvelope.encode(RunSettingsRequest(runId: s.run.id.rawValue))
        let reply = await raw { s.api.runSettings(request: body, reply: $0) }
        return try XPCEnvelope.decodeReply(
            RunSettingsReply.self, payload: reply.0, error: reply.1
        ).rows
    }

    private func keys(_ s: Setup) async throws -> [ConfigKeyRow] {
        let reply = await raw { s.api.configKeys(reply: $0) }
        return try XPCEnvelope.decodeReply(
            ConfigKeysReply.self, payload: reply.0, error: reply.1
        ).rows
    }

    // MARK: Run tab

    @Test func aForcedKeyIsLockedAndNotSavable() async throws {
        let s = try setup(policy: true)
        defer { s.fixture.remove() }
        let row = try #require(try await rows(s).first { $0.key == "run.network.mode" })
        #expect(row.locked && !row.savable)
        #expect(row.level == .policy)
        #expect(row.policyId == "acme" && row.policyVersion == 7)
        let free = try #require(try await rows(s).first { $0.key == "run.ports" })
        #expect(!free.locked)
    }

    @Test func theLevelOfAnOriginReadsPolicyAndPolicyDefault() {
        let origins = RecordJSON.object([
            "run.network.mode": .object(["level": .string("policy")]),
            "run.vm.memory": .object(["level": .string("policyDefault")]),
        ])
        #expect(ProjectSettingRows.level(origins, path: "run.network.mode") == .policy)
        #expect(ProjectSettingRows.level(origins, path: "run.vm.memory") == .policyDefault)
        #expect(ProjectSettingRows.level(origins, path: "run.vm.cpus") == .default)
    }

    @Test func anAllowedRangeAndSetShowOnlyTheirValues() async throws {
        let s = try setup(policy: true)
        defer { s.fixture.remove() }
        let all = try await rows(s)
        let cpus = try #require(all.first { $0.key == "run.vm.cpus" })
        #expect(cpus.limits?.minimum == 2 && cpus.limits?.maximum == 8)
        #expect(!cpus.locked)
        let effort = try #require(all.first { $0.key == "run.agent.effort" })
        #expect(effort.limits?.choices == ["low", "medium"])
        let unavailable = effort.limits?.unavailable ?? []
        #expect(unavailable.allSatisfy { ["low", "medium"].contains($0) })
    }

    @Test func withoutAPolicyTheRowsAreToday() async throws {
        let s = try setup(policy: false)
        defer { s.fixture.remove() }
        for row in try await rows(s) {
            #expect(!row.locked && row.policyId == nil && row.policyVersion == nil)
        }
    }

    @Test func aRowFromAnOlderDaemonDecodes() throws {
        let old = #"{"key":"run.vm.cpus","level":"default","savable":true}"#
        let row = try JSONDecoder().decode(RunSettingRow.self, from: Data(old.utf8))
        #expect(!row.locked && row.policyId == nil)
    }

    // MARK: configKeys

    @Test func configKeysListsEveryPolicyAndPreferenceKey() async throws {
        let s = try setup(policy: false)
        defer { s.fixture.remove() }
        let listed = try await keys(s)
        var expected = Set<String>()
        for info in ConfigKeyTable.keys(for: .global) + ConfigKeyTable.keys(for: .project)
        where info.policyClass != nil && !info.path.hasPrefix("agents.*.run.") {
            expected.insert(info.path)
        }
        #expect(Set(listed.map(\.path)) == expected)
        #expect(listed.count == expected.count)
        #expect(listed.allSatisfy { !$0.locked && $0.policyId == nil })
        let known = Set(RunSettingGroupName.allCases.map(\.rawValue))
        #expect(listed.allSatisfy { known.contains($0.group) })
    }

    @Test func configKeysFoldsDefaultPolicyDefaultAndForce() async throws {
        let s = try setup(policy: true)
        defer { s.fixture.remove() }
        let listed = try await keys(s)
        let mode = try #require(listed.first { $0.path == "run.network.mode" })
        #expect(mode.value == "allowlist" && mode.source == .policy && mode.locked)
        #expect(mode.policyId == "acme" && mode.policyVersion == 7)
        let memory = try #require(listed.first { $0.path == "run.vm.memory" })
        // Global sets the memory, and a policy default lies under Global.
        #expect(memory.value == "8GB" && memory.source == .global && !memory.locked)
        let model = try #require(listed.first { $0.path == "run.agent.model" })
        #expect(model.value == "sonnet" && model.source == .policyDefault && !model.locked)
        let cpus = try #require(listed.first { $0.path == "run.vm.cpus" })
        #expect(cpus.limits?.minimum == 2 && cpus.limits?.maximum == 8 && !cpus.locked)
    }

    // MARK: Policy rows

    private func policy(_ extra: String) -> String {
        "schema: 1\nkind: Policy\nid: acme\nversion: 7\n" + extra
    }

    // A Global value outside `allow` is not the value in force.
    @Test func aGlobalValueOutsideAllowIsNotShown() async throws {
        let text = policy("allow:\n  run.vm.cpus: {min: 6, max: 8}\n")
        let s = try setup(policy: true, text: text)
        defer { s.fixture.remove() }
        let cpus = try #require(try await keys(s).first { $0.path == "run.vm.cpus" })
        #expect(cpus.value == "6" && cpus.source == .policyDefault)
    }

    // A policy sets run keys under `run` only, so no `agents.*.run.*` row is listed.
    @Test func noPerAgentRunRowIsListed() async throws {
        let s = try setup(policy: false)
        defer { s.fixture.remove() }
        #expect(try await keys(s).allSatisfy { !$0.path.hasPrefix("agents.*.run.") })
    }

    // A forced entry of a `*` key shows as forced, with the policy named.
    @Test func aForcedEntryOfAWildcardKeyIsLocked() async throws {
        let text = policy("force:\n  agents:\n    codex:\n      enabled: false\n")
        let s = try setup(policy: true, text: text)
        defer { s.fixture.remove() }
        let row = try #require(try await keys(s).first { $0.path == "agents.*.enabled" })
        #expect(row.locked && row.source == .policy && row.value == "false")
        #expect(row.policyId == "acme")
    }

    // A profile set at Global expands into the four dimension keys.
    @Test func aGlobalProfileShowsInItsDimensionKeys() async throws {
        let s = try setup(
            policy: false, global: "schema: 1\nkind: Global\nrun:\n  profile: open-network\n")
        defer { s.fixture.remove() }
        let mode = try #require(try await keys(s).first { $0.path == "run.network.mode" })
        #expect(mode.value == "open" && mode.source == .global)
    }

    // A forced `add` list keeps the lower levels' entries, stays savable and
    // is not locked.
    @Test func aForcedAddListIsNotLockedAndKeepsGlobalEntries() async throws {
        let text = policy("force:\n  run:\n    network:\n      deny: [b.example]\n")
        let global = "schema: 1\nkind: Global\nrun:\n  network:\n    deny: [a.example]\n"
        let s = try setup(policy: true, text: text, global: global)
        defer { s.fixture.remove() }
        let row = try #require(try await keys(s).first { $0.path == "run.network.deny" })
        #expect(Set(row.values ?? []) == ["a.example", "b.example"])
        #expect(!row.locked)
        let tab = try #require(try await rows(s).first { $0.key == "run.network.deny" })
        #expect(!tab.locked && tab.savable)
    }

    // A bound beyond `Int` does not crash.
    @Test func aHugeRangeBoundIsCut() async throws {
        let text = policy("allow:\n  run.vm.cpus: {min: 2, max: 9007199254740992}\n")
        let s = try setup(policy: true, text: text)
        defer { s.fixture.remove() }
        let cpus = try #require(try await rows(s).first { $0.key == "run.vm.cpus" })
        #expect(cpus.policyId == "acme" && cpus.limits?.maximum != nil)
        // The reader refuses bounds beyond 2^53, so the cut is tested on its own.
        #expect(ConfigKeyRows.clamped(1e30) == Int.max)
        #expect(ConfigKeyRows.clamped(-1e30) == Int.min && ConfigKeyRows.clamped(.nan) == 0)
    }

    // A key with a `*` step stands once, with its pattern path.
    @Test func aWildcardKeyIsListed() async throws {
        let s = try setup(policy: false)
        defer { s.fixture.remove() }
        #expect(try await keys(s).contains { $0.path == "mcp.servers.*.way" })
    }
}

/// ADR 0015: the settings the daemon starts with meet the server's policy.
@Suite struct ServerPolicyStartTests {
    @Test func theStartupSettingsMeetTheServersPolicy() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        _ = try fixture.box.serverPolicy.take(
            address: ServerDefaults.address,
            bytes: Data(
                "schema: 1\nkind: Policy\nid: acme\nversion: 1\nforce:\n  run:\n    vm:\n      cpus: 3\n"
                    .utf8),
            fetchedAt: 1)
        let seen = Shared<ServeSetup?>(nil)
        let environment = ServeEnvironment(
            makeServices: { (setup: ServeSetup) throws(AviaryError) -> ServeServices in
                seen.withLock { $0 = setup }
                throw AviaryError(.internal, message: "enough")
            },
            policy: { .debug() }, target: { _ in .anonymous }, ready: { _ in })
        _ = await fixture.runner(environment).run(fixture.arguments)
        let setup = try #require(seen.withLock { $0 })
        #expect(setup.config.tree["run"]?["vm"]?["cpus"]?.int == 3)
        #expect(setup.serverPolicy?.status().id == "acme")
    }
}
