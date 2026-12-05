import AviaryKit
import AviaryStorage
import AviaryTelemetry
import Foundation
import GRDB
import Testing

@testable import aviaryd

// The advice methods of the daemon API (amendment C45, protocol 19) over a temporary database
// and ledger folder. Nothing reads or changes the real `~/.aviary` or data folder.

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

private func code<T>(_ result: Result<T, AviaryError>) -> AviaryError.Code? {
    if case .failure(let error) = result { return error.code }
    return nil
}

@Suite struct AdviceAPITests {
    private struct Store {
        let root: URL
        let database: AviaryDatabase
        let advice: LiveAdvice
        let adviceFolder: URL

        /// `hook` runs where the service takes the time: after its run check, before the
        /// event is written. A test uses it to delete the run in between.
        init(hook: (@Sendable (AviaryDatabase) -> Void)? = nil) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-advice-api-" + UUID().uuidString.lowercased(), isDirectory: true)
            let folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
            let database = try AviaryDatabase(folder: folder)
            self.database = database
            adviceFolder = LiveAdvice.folder(folder)
            advice = LiveAdvice(
                database: database, ledger: AdviceLedger(folder: adviceFolder),
                sizeRange: { _ in 100_000...1_000_000 },
                now: {
                    hook?(database)
                    return 42
                })
        }

        /// A run file that already holds `steps` steps and no records.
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

        /// A run whose context passed the warn mark: 80,000 of a compaction mark of 100,000.
        func addRun(_ id: RunID, state: RunState = .running) async throws {
            let row = Run(
                id: id, projectId: "p-abc123", agentId: "claude-code", state: state,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual,
                effectiveConfig: .object([
                    "auto": .object(["context": .string("suggest")]),
                    "run": .object(["context": .object(["warnAt": .int(70)])]),
                ]),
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
                        attrs: .object([TraceKeys.contextTokens: .int(80_000)])))
            }
        }

        func advisorEvents(_ id: RunID) async throws -> [Event] {
            try await database.read { db in
                try db.eventsAfter(run: id, afterId: 0, limit: 500, kinds: [.advisor])
            }
        }
    }

    private func api(_ store: Store, _ fixture: ServeFixture, changes: FakeChanges? = nil)
        -> DaemonAPI
    {
        var services = fixture.services
        services.advice = store.advice
        if let changes { services.changes = changes }
        return DaemonAPI(services: services, state: ServeState())
    }

    private func request(
        _ run: RunID, _ result: AdviceResult, id: SuggestionID = .passedWarnMark,
        domain: AdviceDomain = .context
    ) -> Data {
        try! XPCEnvelope.encode(
            ReportAdviceStepRequest(
                runId: run.rawValue, suggestionId: id, domain: domain, result: result))
    }

    private func report(_ api: DaemonAPI, _ data: Data) async -> Result<
        ReportAdviceStepReply, AviaryError
    > {
        await ask(ReportAdviceStepReply.self) { api.reportAdviceStep(request: data, reply: $0) }
    }

    private func export(_ api: DaemonAPI, _ run: RunID?) async -> Result<
        AdviceRecordsReply, AviaryError
    > {
        let data = try! XPCEnvelope.encode(AdviceRecordsRequest(runId: run?.rawValue))
        return await ask(AdviceRecordsReply.self) { api.adviceRecords(request: data, reply: $0) }
    }

    @Test func aShownStepWritesTheEventAndTheRecord() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        let api = api(store, fixture)
        let reply = try await report(api, request(run, .shown)).get()
        #expect(reply.recorded)
        let events = try await store.advisorEvents(run)
        #expect(events.count == 1)
        let step = try #require(events.first.flatMap(AdvisorStep.init(event:)))
        #expect(step.suggestionId == .passedWarnMark)
        #expect(step.provider == .rules)
        // Negative: a second `shown` is accepted and not stored.
        #expect(try await report(api, request(run, .shown)).get().recorded == false)
        #expect(try await store.advisorEvents(run).count == 1)
        let lines = try await export(api, run).get().jsonLines
        #expect(lines.split(separator: "\n").count == 1)
        let record = try JSONDecoder().decode(AdviceRecord.self, from: Data(lines.utf8))
        #expect(record.signals.first { $0.name == .usedTokens }?.value == 80_000)
        await store.remove()
    }

    /// Negative: a run that does not exist, and a run id not in the daemon's form.
    @Test func aMissingRunIsNotFound() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = api(store, fixture)
        let missing = RunID(generator: ULIDGenerator())
        #expect(code(await report(api, request(missing, .shown))) == .notFound)
        let odd = try XPCEnvelope.encode(
            ReportAdviceStepRequest(
                runId: "../x", suggestionId: .passedWarnMark, domain: .context, result: .shown))
        #expect(code(await report(api, odd)) != nil)
        #expect(await store.advice.ledger.runs().isEmpty)
        await store.remove()
    }

    /// Negative: `applied`, `undone` and `fellBack` from a client are refused and not stored.
    @Test func hostOnlyResultsAreRefused() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        let api = api(store, fixture)
        _ = try await report(api, request(run, .shown)).get()
        for result in [AdviceResult.applied, .undone, .fellBack] {
            #expect(code(await report(api, request(run, result))) == .invalidState)
        }
        #expect(try await store.advisorEvents(run).count == 1)
        await store.remove()
    }

    /// Negative (amendment C47): `passedActMark` from a client is refused for every result and
    /// nothing is stored.
    @Test func passedActMarkFromAClientIsRefused() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        let api = api(store, fixture)
        for result in AdviceResult.allCases {
            let refused = await report(api, request(run, result, id: .passedActMark))
            #expect(code(refused) == .invalidState, "\(result)")
        }
        #expect(try await store.advisorEvents(run).isEmpty)
        #expect(try await export(api, run).get().jsonLines.isEmpty)
        await store.remove()
    }

    /// Negative: an unknown suggestion id, domain or result is refused at the boundary.
    @Test func unknownValuesAreRefused() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        let api = api(store, fixture)
        let text = try #require(String(data: request(run, .shown), encoding: .utf8))
        for (from, to) in [
            ("\"passedWarnMark\"", "\"other\""), ("\"context\"", "\"disk\""),
            ("\"shown\"", "\"seen\""),
        ] {
            let bad = text.replacingOccurrences(of: from, with: to)
            #expect(bad != text)
            #expect(code(await report(api, Data(bad.utf8))) == .invalidState)
        }
        // A suggestion the rules do not give for this run.
        #expect(code(await report(api, request(run, .shown, id: .lowCacheReuse))) == .invalidState)
        #expect(try await store.advisorEvents(run).isEmpty)
        await store.remove()
    }

    /// Negative: after 200 steps the run takes no more.
    @Test func theTwoHundredAndFirstEventIsRefused() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        try store.preload(run, steps: AdviceLedger.maxStepsPerRun - 1)
        let api = api(store, fixture)
        _ = try await report(api, request(run, .shown)).get()
        #expect(try await store.advisorEvents(run).count == 1)
        #expect(code(await report(api, request(run, .accepted))) == .invalidState)
        #expect(try await store.advisorEvents(run).count == 1)
        await store.remove()
    }

    /// Review H1, negative: 300 calls at once on one run leave at most one `shown` and one
    /// choice per suggestion, and no more than the cap allows.
    @Test func concurrentCallsKeepTheBounds() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let run = RunID(generator: ULIDGenerator())
        try await store.addRun(run)
        try store.preload(run, steps: AdviceLedger.maxStepsPerRun - 1)
        let api = api(store, fixture)
        let data = request(run, .shown)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<300 {
                group.addTask { _ = await self.report(api, data) }
            }
        }
        let events = try await store.advisorEvents(run)
        #expect(events.count == 1)
        await store.remove()
    }

    /// Review M3, negative: a delete that commits between the run check and the event
    /// leaves no event row and no ledger file.
    @Test func aReportRacingADeleteLeavesNothing() async throws {
        let run = RunID(generator: ULIDGenerator())
        let store = try Store(hook: { database in
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                try? await database.write { db in
                    try db.execute(
                        sql: "DELETE FROM events WHERE runId = ?", arguments: [run.rawValue])
                    try db.execute(sql: "DELETE FROM runs WHERE id = ?", arguments: [run.rawValue])
                }
                done.signal()
            }
            done.wait()
        })
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        try await store.addRun(run)
        let api = api(store, fixture)
        #expect(code(await report(api, request(run, .shown))) == .notFound)
        let rows = try await store.database.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM events WHERE runId = ?", arguments: [run.rawValue])
        }
        #expect(rows == 0)
        #expect(await store.advice.ledger.runs().isEmpty)
        await store.remove()
    }

    /// Negative: the export of a deleted run is empty, through `deleteRun` and also when the
    /// row is gone without it.
    @Test func theExportOfADeletedRunIsEmpty() async throws {
        let store = try Store()
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let changes = FakeChanges()
        let api = api(store, fixture, changes: changes)
        let first = RunID(generator: ULIDGenerator())
        let second = RunID(generator: ULIDGenerator())
        try await store.addRun(first, state: .completed)
        try await store.addRun(second, state: .completed)
        _ = try await report(api, request(first, .shown)).get()
        _ = try await report(api, request(second, .shown)).get()
        let ended = try await export(api, first).get().jsonLines
        let record = try JSONDecoder().decode(AdviceRecord.self, from: Data(ended.utf8))
        #expect(record.outcome?.endState == .completed)
        #expect(record.outcome?.peakContextTokens == 80_000)

        let data = try XPCEnvelope.encode(DeleteRunRequest(runId: first.rawValue))
        _ = try await ask(DeleteRunReply.self) { api.deleteRun(request: data, reply: $0) }.get()
        #expect(try await export(api, first).get().jsonLines.isEmpty)
        #expect(await store.advice.ledger.runs() == [second])

        try await store.database.write { db in
            try db.execute(sql: "DELETE FROM events WHERE runId = ?", arguments: [second.rawValue])
            try db.execute(sql: "DELETE FROM runs WHERE id = ?", arguments: [second.rawValue])
        }
        #expect(try await export(api, nil).get().jsonLines.isEmpty)
        #expect(await store.advice.ledger.runs().isEmpty)
        await store.remove()
    }
}
