import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTelemetry
import Foundation
import GRDB
import Synchronization
import Testing

@testable import aviaryd

// The apply level of `auto.context` over a temporary database and ledger folder (rulings B1 to
// B6 of `context-stage4-plan.md`): the earlier run the daemon reads, the record, and undo.
// Nothing reads or changes the real `~/.aviary` or data folder.

private func ask<T: Decodable & Sendable>(
    _ type: T.Type, _ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void
) async -> Result<T, AviaryError> {
    let data: (Data?, Data?) = await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
    do {
        return .success(try XPCEnvelope.decodeReply(T.self, payload: data.0, error: data.1))
    } catch {
        return .failure(error)
    }
}

/// The saves the undo asked for; `fail` makes the next ones throw. `level` is what
/// `auto.context` resolves to for the project now (review M4).
private final class Saves: Sendable {
    private let state = Mutex<(saves: [SetProjectSettingRequest], fail: Bool, level: AdviceLevel?)>(
        ([], false, .apply))
    func setFail(_ fail: Bool) { state.withLock { $0.fail = fail } }
    func setLevel(_ level: AdviceLevel?) { state.withLock { $0.level = level } }
    var level: AdviceLevel? { state.withLock { $0.level } }
    var all: [SetProjectSettingRequest] { state.withLock { $0.saves } }

    func save(_ request: SetProjectSettingRequest, _ run: Run) throws(AviaryError)
        -> SetProjectSettingReply
    {
        let fail = state.withLock { $0.fail }
        if fail { throw AviaryError(.configInvalid, message: "The project file has problems.") }
        state.withLock { $0.saves.append(request) }
        return SetProjectSettingReply(
            runId: run.id.rawValue, key: request.key, value: request.value)
    }
}

@Suite struct ContextApplyLiveTests {
    static let range = 150_000...900_000

    private struct Store {
        let root: URL
        let database: AviaryDatabase
        let ledger: AdviceLedger
        let saves = Saves()

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-apply-" + UUID().uuidString.lowercased(), isDirectory: true)
            let folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
            database = try AviaryDatabase(folder: folder)
            ledger = AdviceLedger(folder: LiveAdvice.folder(folder))
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
        }

        var apply: LiveContextApply {
            LiveContextApply(database: database, ledger: ledger, now: { 42 })
        }

        var advice: LiveAdvice {
            let saves = saves
            return LiveAdvice(
                database: database, ledger: ledger, sizeRange: { _ in ContextApplyLiveTests.range },
                now: { 43 },
                setProjectSetting: { (request, run) async throws(AviaryError) in
                    try saves.save(request, run)
                },
                projectLevel: { _ in saves.level })
        }

        /// A run whose events make the rules give `compactsOften` with 400,000 tokens (twice
        /// its compaction mark of 200,000), or no events at all.
        @discardableResult
        func addRun(
            project: String = "p-abc123", agent: String = "claude-code",
            state: RunState = .completed, level: String = "suggest", provider: String = "rules",
            compacting: Bool = true
        ) async throws -> RunID {
            let id = RunID(generator: ULIDGenerator())
            let row = Run(
                id: id, projectId: project, agentId: agent, state: state,
                cwd: "/work/" + project, profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual,
                effectiveConfig: .object([
                    "auto": .object([
                        "context": .string(level), "provider": .string(provider),
                    ])
                ]),
                stats: .object([
                    "context": .object([
                        "size": .string("auto"), "compactAt": .int(200_000),
                    ])
                ]))
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES (?, ?, 'p', 1, 5)
                        ON CONFLICT (id) DO NOTHING
                        """, arguments: [project, "/work/" + project])
                try db.insertRun(row)
                guard compacting else { return }
                func add(_ kind: EventKind, _ attrs: [String: RecordJSON]) throws {
                    _ = try db.appendEvent(
                        Event(
                            runId: id, id: 0, ts: 1, kind: kind,
                            source: .hostGateway,
                            trust: .agent, summary: kind == .user ? "p" : "", status: .ok,
                            attrs: .object(attrs)))
                }
                for _ in 0..<2 {
                    try add(.user, [:])
                    try add(.context, [TraceKeys.contextTokens: .int(150_000)])
                    try add(
                        .context,
                        [
                            TraceKeys.contextTokens: .int(20_000),
                            TraceKeys.requestClass: .string("compaction"),
                        ])
                }
            }
            return id
        }

        func advisorSteps(_ id: RunID) async throws -> [AdvisorStep] {
            try await database.read { db in
                try db.eventsAfter(run: id, afterId: 0, limit: 500, kinds: [.advisor])
            }.compactMap(AdvisorStep.init(event:))
        }
    }

    // MARK: The earlier run

    @Test func theNewestCompletedRunOfTheProjectAndAgentGivesTheSize() async throws {
        let store = try Store()
        _ = try await store.addRun(compacting: false)
        let newest = try await store.addRun()
        let found = try #require(
            await store.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range))
        #expect(found.sourceRun == newest)
        #expect(found.tokens == 400_000)
        #expect(found.suggestion.id == .compactsOften)
        // The newest completed run decides: an older one with a size is not used.
        let store2 = try Store()
        _ = try await store2.addRun()
        _ = try await store2.addRun(compacting: false)
        #expect(
            await store2.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range) == nil)
        await store.remove()
        await store2.remove()
    }

    /// Security negative test: an earlier run that failed, was interrupted or is still active
    /// gives nothing.
    @Test func anEarlierRunThatDidNotCompleteGivesNothing() async throws {
        for state in [RunState.failed, .interrupted, .running] {
            let store = try Store()
            try await store.addRun(state: state)
            #expect(
                await store.apply.candidate(
                    projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range) == nil,
                "\(state)")
            await store.remove()
        }
    }

    /// Security negative test: a completed run of another project or another agent gives
    /// nothing.
    @Test func anotherProjectOrAgentGivesNothing() async throws {
        let store = try Store()
        try await store.addRun(project: "p-other1")
        try await store.addRun(agent: "other-agent")
        #expect(
            await store.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range) == nil)
        await store.remove()
    }

    /// Security negative test: events that cannot be read give nothing (the start goes on).
    @Test func unreadableEventsGiveNothing() async throws {
        let store = try Store()
        try await store.addRun()
        var apply = store.apply
        apply.readEvents = { _ throws(AviaryError) in
            throw AviaryError(.internal, message: "The run's events could not be read.")
        }
        #expect(
            await apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range) == nil)
        // A list cut at the read limit is not acted on either.
        var cut = store.apply
        cut.maxEvents = 4
        #expect(
            await cut.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range) == nil)
        await store.remove()
    }

    /// Security negative test: a candidate outside the range given is not offered.
    @Test func aRangeThatHoldsNoCandidateGivesNothing() async throws {
        let store = try Store()
        try await store.addRun()
        #expect(
            await store.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: 150_000...200_000)
                == nil)
        await store.remove()
    }

    /// Security negative test (ruling B6): `auto.provider = local-model` changes nothing.
    @Test func theProviderChangesNothing() async throws {
        var found: [ContextSuggestion?] = []
        for provider in ["rules", "local-model"] {
            let store = try Store()
            try await store.addRun(provider: provider)
            let choice = await store.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range)
            #expect(choice?.tokens == 400_000, "\(provider)")
            found.append(choice?.suggestion)
            await store.remove()
        }
        #expect(found[0] != nil)
        #expect(found[0] == found[1])
    }

    // MARK: The record and undo

    private func applied(_ store: Store) async throws -> (run: RunID, choice: ContextApplyChoice) {
        try await store.addRun()
        let run = try await store.addRun(state: .running, level: "apply", compacting: false)
        let choice = try #require(
            await store.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range))
        await store.apply.recordApplied(choice, run: run)
        return (run, choice)
    }

    private func api(_ store: Store, _ fixture: ServeFixture) -> DaemonAPI {
        var services = fixture.services
        services.advice = store.advice
        return DaemonAPI(services: services, state: ServeState())
    }

    private func undo(_ api: DaemonAPI, _ run: RunID, id: SuggestionID = .compactsOften) async
        -> Result<UndoAdviceReply, AviaryError>
    {
        let data = try! XPCEnvelope.encode(
            UndoAdviceRequest(runId: run.rawValue, suggestionId: id, domain: .context))
        return await ask(UndoAdviceReply.self) { api.undoAdvice(request: data, reply: $0) }
    }

    @Test func theRecordAndTheEventOfTheAppliedSize() async throws {
        let store = try Store()
        let (run, _) = try await applied(store)
        #expect(
            try await store.advisorSteps(run) == [
                AdvisorStep(domain: .context, suggestionId: .compactsOften, result: .applied)
            ])
        let record = try #require(try await store.ledger.records(run).first)
        #expect(record.choice == .applied)
        #expect(record.signals.first { $0.name == .appliedSize }?.value == 400_000)
        await store.remove()
    }

    @Test func undoThroughXPCSetsSuggestAndRecordsUndoneOnce() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let (run, _) = try await applied(store)
        let api = api(store, fixture)
        #expect(try await undo(api, run).get().undone)
        #expect(
            store.saves.all == [
                SetProjectSettingRequest(runId: run.rawValue, key: "auto.context", value: "suggest")
            ])
        #expect(try await store.advisorSteps(run).map(\.result) == [.applied, .undone])
        #expect(try await store.ledger.records(run).first?.choice == .undone)
        // Security negative test: a second undo changes nothing.
        #expect(try await undo(api, run).get().undone == false)
        #expect(store.saves.all.count == 1)
        #expect(try await store.advisorSteps(run).count == 2)
        await store.remove()
    }

    /// Security negative test: a suggestion never applied, another suggestion, a run that
    /// holds no applied record (a client naming another run), and a missing run.
    @Test func undoWithoutAnAppliedRecordIsRefused() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let (run, _) = try await applied(store)
        let other = try await store.addRun(state: .running, level: "apply", compacting: false)
        let api = api(store, fixture)
        if case .success = await undo(api, other) { Issue.record("another run was undone") }
        if case .success = await undo(api, run, id: .passedWarnMark) {
            Issue.record("a suggestion never applied was undone")
        }
        if case .success = await undo(api, run, id: .passedActMark) {
            Issue.record("the act at the act mark was undone")
        }
        let missing = RunID(generator: ULIDGenerator())
        if case .failure(let error) = await undo(api, missing) {
            #expect(error.code == .notFound)
        } else {
            Issue.record("a missing run was undone")
        }
        #expect(store.saves.all.isEmpty)
        #expect(try await store.ledger.records(run).first?.choice == .applied)
        #expect(try await store.advisorSteps(other).isEmpty)
        await store.remove()
    }

    /// Security negative test: when the setting cannot be written the undo fails and nothing
    /// is recorded as undone.
    @Test func undoFailsWhenTheSettingCannotBeWritten() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let (run, _) = try await applied(store)
        let api = api(store, fixture)
        store.saves.setFail(true)
        if case .success = await undo(api, run) { Issue.record("the undo succeeded") }
        #expect(try await store.ledger.records(run).first?.choice == .applied)
        #expect(try await store.advisorSteps(run).map(\.result) == [.applied])
        store.saves.setFail(false)
        #expect(try await undo(api, run).get().undone)
        await store.remove()
    }

    /// Security negative test: a client cannot report `applied` or `undone` through
    /// `reportAdviceStep`, also for the applied suggestion.
    @Test func aClientCannotReportAppliedOrUndone() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let (run, _) = try await applied(store)
        let api = api(store, fixture)
        for result in [AdviceResult.applied, .undone] {
            let data = try XPCEnvelope.encode(
                ReportAdviceStepRequest(
                    runId: run.rawValue, suggestionId: .compactsOften, domain: .context,
                    result: result))
            let reply = await ask(ReportAdviceStepReply.self) {
                api.reportAdviceStep(request: data, reply: $0)
            }
            if case .failure(let error) = reply {
                #expect(error.code == .invalidState)
            } else {
                Issue.record("a client reported \(result)")
            }
        }
        #expect(try await store.ledger.records(run).first?.choice == .applied)
        #expect(try await store.advisorSteps(run).count == 1)
        await store.remove()
    }

    /// Security negative test (review M4): an undo never raises the level. When the project is
    /// at `off` or `suggest` now, or its level cannot be resolved, no setting is written; the
    /// undo is still recorded.
    @Test func undoWritesNoSettingWhenTheProjectIsNotAtApplyNow() async throws {
        for level in [AdviceLevel.off, .suggest, nil] as [AdviceLevel?] {
            let store = try Store()
            let fixture = try ServeFixture()
            let (run, _) = try await applied(store)
            store.saves.setLevel(level)
            let label = String(describing: level)
            #expect(try await undo(api(store, fixture), run).get().undone, "\(label)")
            #expect(store.saves.all.isEmpty, "\(label)")
            #expect(try await store.advisorSteps(run).map(\.result) == [.applied, .undone])
            #expect(try await store.ledger.records(run).first?.choice == .undone)
            fixture.remove()
            await store.remove()
        }
    }

    /// Review M4: a project still at `apply` goes to `suggest`.
    @Test func undoAtApplyWritesSuggest() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let (run, _) = try await applied(store)
        store.saves.setLevel(.apply)
        #expect(try await undo(api(store, fixture), run).get().undone)
        #expect(store.saves.all.map(\.value) == ["suggest"])
        await store.remove()
    }

    // MARK: The applied size holds (review M2)

    private func complete(_ store: Store, _ run: RunID) async throws {
        try await store.database.write { db in
            try db.execute(
                sql: "UPDATE runs SET state = ? WHERE id = ?",
                arguments: [RunState.completed.rawValue, run.rawValue])
        }
    }

    /// Run A compacts often, run B starts with the applied size and runs well (its rules give
    /// no size), so run C gets B's size again: same suggestion, same size, read from B.
    @Test func aRunThatRanWellWithTheAppliedSizeKeepsIt() async throws {
        let store = try Store()
        let (b, first) = try await applied(store)
        try await complete(store, b)
        let kept = try #require(
            await store.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range))
        #expect(kept.sourceRun == b)
        #expect(kept.tokens == first.tokens)
        #expect(kept.suggestion.id == first.suggestion.id)
        #expect(kept.suggestion.action == .setContextSize(first.tokens))
        #expect(!kept.suggestion.signals.contains { $0.name == .appliedSize })
        // Run C records it, so run D keeps it too.
        let c = try await store.addRun(state: .running, level: "apply", compacting: false)
        await store.apply.recordApplied(kept, run: c)
        try await complete(store, c)
        let next = try #require(
            await store.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range))
        #expect(next.sourceRun == c)
        #expect(next.tokens == first.tokens)
        await store.remove()
    }

    /// Security negative test: an applied size that was undone, or one outside the range
    /// given now, is not applied again.
    @Test func anUndoneOrOutOfRangeAppliedSizeIsNotKept() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let (b, _) = try await applied(store)
        try await complete(store, b)
        #expect(
            await store.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: 150_000...300_000)
                == nil)
        #expect(try await undo(api(store, fixture), b).get().undone)
        #expect(
            await store.apply.candidate(
                projectId: "p-abc123", agentId: "claude-code", sizeRange: Self.range) == nil)
        await store.remove()
    }

    /// Review L4: the start reads at most 20,000 events of the earlier run.
    @Test func theStartReadsAtMostTwentyThousandEvents() async throws {
        let store = try Store()
        #expect(store.apply.maxEvents == 20_000)
        await store.remove()
    }

    /// Without the Settings path wired, undo is refused and nothing changes.
    @Test func undoWithoutTheSettingsPathIsRefused() async throws {
        let store = try Store()
        let (run, _) = try await applied(store)
        var advice = store.advice
        advice.setProjectSetting = nil
        await #expect(throws: AviaryError.self) {
            try await advice.undo(
                UndoAdviceRequest(
                    runId: run.rawValue, suggestionId: .compactsOften, domain: .context))
        }
        #expect(try await store.ledger.records(run).first?.choice == .applied)
        await store.remove()
    }
}
