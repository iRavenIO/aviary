import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTelemetry
import Foundation
import GRDB
import Testing

@testable import aviaryd

// The act at the act mark (amendment C47) over a temporary database and ledger folder, with the
// coordinator's typing and pause faked. Nothing reads or changes the real `~/.aviary` or data
// folder.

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

/// The coordinator's typing and pause, recorded.
private final class FakeRunControl: ActMarkRunControl {
    let typed = Shared<[ContextCommand]>([])
    let paused = Shared(0)
    let refusal = Shared<String?>(nil)

    func typeContextCommand(
        _ id: RunID, _ command: ContextCommand
    ) async throws(AviaryError) -> TypeContextCommandReply {
        typed.withLock { $0.append(command) }
        if let reason = refusal.withLock({ $0 }) {
            return TypeContextCommandReply(typed: false, reason: reason)
        }
        return TypeContextCommandReply(typed: true)
    }

    func pauseAtActMark(_ id: RunID) async throws(AviaryError) {
        paused.withLock { $0 += 1 }
        if let reason = refusal.withLock({ $0 }) {
            throw AviaryError(.invalidState, message: reason)
        }
    }
}

@Suite struct ActMarkLiveTests {
    private struct Store {
        let root: URL
        let database: AviaryDatabase
        let ledger: AdviceLedger
        let adviceFolder: URL
        let control = FakeRunControl()

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-act-mark-" + UUID().uuidString.lowercased(), isDirectory: true)
            let folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
            database = try AviaryDatabase(folder: folder)
            adviceFolder = LiveAdvice.folder(folder)
            ledger = AdviceLedger(folder: adviceFolder)
        }

        var act: ActMark {
            ActMark(
                parts: LiveActMarkParts(
                    database: database, ledger: ledger, runs: control,
                    sizeRange: { _ in 100_000...1_000_000 }, now: { 42 }))
        }

        func preload(_ run: RunID, steps: Int) throws {
            try FileManager.default.createDirectory(
                at: adviceFolder, withIntermediateDirectories: true)
            try Data("{\"records\":[],\"steps\":\(steps)}".utf8)
                .write(to: adviceFolder.appendingPathComponent(run.rawValue + ".json"))
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
        }

        /// A run whose main turn ended at 95,000 tokens of a compaction mark of 100,000.
        func addRun(_ id: RunID, atAct: String?, state: RunState = .running) async throws {
            var context: [String: RecordJSON] = ["actAt": .int(90)]
            if let atAct { context["atAct"] = .string(atAct) }
            let row = Run(
                id: id, projectId: "p-abc123", agentId: "claude-code", state: state,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual,
                effectiveConfig: .object(["run": .object(["context": .object(context)])]),
                stats: .object(["context": .object(["compactAt": .int(100_000)])]))
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                        ON CONFLICT (id) DO NOTHING
                        """)
                try db.insertRun(row)
                _ = try db.appendEvent(
                    Event(
                        runId: id, id: 0, ts: 1, kind: .context, source: .hostGateway,
                        trust: .agent, summary: "", status: .ok,
                        attrs: .object([
                            TraceKeys.contextTokens: .int(95_000),
                            TraceKeys.origin: .string("response"),
                            TraceKeys.stopReason: .string("end_turn"),
                            TraceKeys.requestClass: .string("main"),
                        ])))
            }
        }

        /// One `context` event of a subagent: its request, or its answer that ended its turn.
        func addSubagent(_ id: RunID, end: Bool) async throws {
            var attrs: [String: RecordJSON] = [
                TraceKeys.contextTokens: .int(1_000),
                TraceKeys.origin: .string(end ? "response" : "request"),
                TraceKeys.requestClass: .string("subagent"),
            ]
            if end { attrs[TraceKeys.stopReason] = .string("end_turn") }
            let fixed = attrs
            try await database.write { db in
                _ = try db.appendEvent(
                    Event(
                        runId: id, id: 0, ts: 2, kind: .context, source: .hostGateway,
                        trust: .agent, summary: "", status: .ok, attrs: .object(fixed)))
            }
        }

        var advice: LiveAdvice {
            LiveAdvice(
                database: database, ledger: ledger, sizeRange: { _ in nil }, now: { 42 })
        }

        func advisorSteps(_ id: RunID) async throws -> [AdvisorStep] {
            try await database.read { db in
                try db.eventsAfter(run: id, afterId: 0, limit: 500, kinds: [.advisor])
            }.compactMap(AdvisorStep.init(event:))
        }
    }

    @Test func compactTypesOnlyTheCompactCommandAndRecordsTheAct() async throws {
        let store = try Store()
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run, atAct: "compact")
        let act = store.act
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        #expect(await act.turnEnded(run: run, turn: nil) == .none)
        #expect(store.control.typed.withLock { $0 } == [.compact])
        #expect(store.control.paused.withLock { $0 } == 0)
        let steps = try await store.advisorSteps(run)
        #expect(steps.count == 1)
        #expect(steps.first?.suggestionId == .passedActMark)
        #expect(steps.first?.provider == .rules)
        #expect(steps.first?.result == .applied)
        let record = try #require(try await store.ledger.records(run).first)
        #expect(record.choice == .applied)
        #expect(record.signals.first { $0.name == .actAt }?.value == 90)
        await store.remove()
    }

    /// Negative: `clear` is never typed by the act mark, also when the typing is refused and
    /// tried again.
    @Test func clearIsNeverTyped() async throws {
        let store = try Store()
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run, atAct: "compact")
        store.control.refusal.withLock { $0 = "The agent's turn has not ended." }
        #expect(await store.act.turnEnded(run: run, turn: nil) == .fellBack)
        #expect(store.control.typed.withLock { $0 }.allSatisfy { $0 == .compact })
        #expect(try await store.advisorSteps(run).map(\.result) == [.fellBack])
        await store.remove()
    }

    @Test func pauseCallsThePauseAtTheMark() async throws {
        let store = try Store()
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run, atAct: "pause")
        #expect(await store.act.turnEnded(run: run, turn: nil) == .applied)
        #expect(store.control.paused.withLock { $0 } == 1)
        #expect(store.control.typed.withLock { $0 }.isEmpty)
        await store.remove()
    }

    /// Negative: `notify`, an absent or unknown `atAct`: nothing typed, nothing paused, no event.
    @Test(arguments: [String?("notify"), nil, "clear"])
    func notifyDoesNothingNew(_ atAct: String?) async throws {
        let store = try Store()
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run, atAct: atAct)
        #expect(await store.act.turnEnded(run: run, turn: nil) == .none)
        #expect(store.control.typed.withLock { $0 }.isEmpty)
        #expect(store.control.paused.withLock { $0 } == 0)
        #expect(try await store.advisorSteps(run).isEmpty)
        await store.remove()
    }

    /// Negative: at the cap of 200 advisor events the daemon does not act.
    @Test func atTheCapTheDaemonDoesNotAct() async throws {
        let store = try Store()
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run, atAct: "compact")
        try store.preload(run, steps: AdviceLedger.maxStepsPerRun)
        #expect(await store.act.turnEnded(run: run, turn: nil) == .atCap)
        #expect(store.control.typed.withLock { $0 }.isEmpty)
        #expect(try await store.advisorSteps(run).isEmpty)
        await store.remove()
    }

    /// Negative: an ended run and a run of another id are not acted on.
    @Test func anEndedOrUnknownRunIsNotActedOn() async throws {
        let store = try Store()
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run, atAct: "compact", state: .completed)
        #expect(await store.act.turnEnded(run: run, turn: nil) == .none)
        let other = RunID(generator: ULIDGenerator())
        #expect(await store.act.turnEnded(run: other, turn: nil) == .none)
        #expect(store.control.typed.withLock { $0 }.isEmpty)
        await store.remove()
    }

    // MARK: The XPC call

    private func type(_ api: DaemonAPI, _ data: Data) async -> Result<
        TypeContextCommandReply, AviaryError
    > {
        await ask(TypeContextCommandReply.self) { api.typeContextCommand(request: data, reply: $0) }
    }

    private func request(_ runId: String, _ command: ContextCommand) -> Data {
        try! XPCEnvelope.encode(TypeContextCommandRequest(runId: runId, command: command))
    }

    @Test func theXPCCallTypesForAKnownRun() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let store = try Store()
        let run = FakeRuns.newID()
        try await store.addRun(run, atAct: "notify")
        fixture.runs.active.withLock { $0.append(run) }
        var services = fixture.services
        services.advice = store.advice
        let api = DaemonAPI(services: services, state: ServeState())
        let reply = try await type(api, request(run.rawValue, .clear)).get()
        #expect(reply.typed)
        #expect(fixture.runs.typedCommands.withLock { $0 } == [run.rawValue + " clear"])
        await store.remove()
    }

    /// Security negative test (review F1): a subagent's end_turn closes the clock's turn, but
    /// the main agent's turn has not ended, so the XPC call types nothing. A daemon without
    /// the run's events does not type either.
    @Test func theXPCCallDoesNotTypeAfterASubagentsTurnEnd() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let store = try Store()
        let run = FakeRuns.newID()
        try await store.addRun(run, atAct: "notify")
        try await store.addSubagent(run, end: false)
        try await store.addSubagent(run, end: true)
        fixture.runs.active.withLock { $0.append(run) }
        var services = fixture.services
        services.advice = store.advice
        let api = DaemonAPI(services: services, state: ServeState())
        for command in [ContextCommand.compact, .clear] {
            let reply = try await type(api, request(run.rawValue, command)).get()
            #expect(!reply.typed)
            #expect(reply.reason == StandbyClock.ClaimRefusal.turnOpen)
        }
        let unknown = DaemonAPI(services: fixture.services, state: ServeState())
        #expect(try await type(unknown, request(run.rawValue, .compact)).get().typed == false)
        #expect(fixture.runs.typedCommands.withLock { $0 }.isEmpty)
        await store.remove()
    }

    /// Review F3: a run with as many events as the read limit is not acted on.
    @Test func aRunAtTheEventLimitIsNotActedOn() async throws {
        let store = try Store()
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run, atAct: "compact")
        try await store.addSubagent(run, end: false)
        func parts(_ max: Int) -> LiveActMarkParts {
            var parts = LiveActMarkParts(
                database: store.database, ledger: store.ledger, runs: store.control,
                sizeRange: { _ in 100_000...1_000_000 }, now: { 42 })
            parts.maxEvents = max
            return parts
        }
        #expect(await parts(2).inputs(run) == nil)
        #expect(await parts(3).inputs(run)?.events.count == 2)
        await store.remove()
    }

    /// Review F4: the end-of-run clean-up forgets the run's act state, then runs its own.
    @Test func theRunEndForgetsTheActState() async throws {
        struct Inner: RunCleaning {
            let calls: Shared<Int>
            func runEnded(run: RunID) async -> [String] {
                calls.withLock { $0 += 1 }
                return ["inner"]
            }
        }
        let store = try Store()
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run, atAct: "compact")
        let act = store.act
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        #expect(act.trackedRunCount == 1)
        let calls = Shared(0)
        let box = ActMarkForgetting.Box()
        let cleanup = ActMarkForgetting(inner: Inner(calls: calls), box: box)
        // Before the box is set nothing is forgotten, and the inner clean-up still runs.
        #expect(await cleanup.runEnded(run: run) == ["inner"])
        #expect(act.trackedRunCount == 1)
        box.set(act)
        _ = await cleanup.runEnded(run: run)
        #expect(act.trackedRunCount == 0)
        #expect(await act.turnEnded(run: run, turn: nil) == .applied)
        _ = await cleanup.runEndedWithoutWork(run: run)
        #expect(act.trackedRunCount == 0)
        #expect(calls.withLock { $0 } == 2)
        await store.remove()
    }

    /// Negative: an unknown run, a run id not in the daemon's form, a request that does not
    /// decode, and a call while the daemon stops reach no run.
    @Test func theXPCCallRefusesBadRequests() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let store = try Store()
        let run = FakeRuns.newID()
        try await store.addRun(run, atAct: "notify")
        fixture.runs.active.withLock { $0.append(run) }
        var services = fixture.services
        services.advice = store.advice
        let api = DaemonAPI(services: services, state: ServeState())
        let unknown = await type(api, request(FakeRuns.newID().rawValue, .compact))
        #expect((try? unknown.get()) == nil)
        let bad = await type(api, request("../" + run.rawValue, .compact))
        #expect((try? bad.get()) == nil)
        let garbage = await type(
            api, Data("{\"runId\":\"\(run.rawValue)\",\"command\":\"rm\"}".utf8))
        #expect((try? garbage.get()) == nil)
        let state = ServeState()
        state.beginStop()
        let stopping = DaemonAPI(services: services, state: state)
        let refused = await type(stopping, request(run.rawValue, .compact))
        #expect((try? refused.get()) == nil)
        #expect(fixture.runs.typedCommands.withLock { $0 }.isEmpty)
        await store.remove()
    }
}
