import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

// The query over the events of all runs. Every database is in a temporary
// home, never the real data folder.

@Suite struct AllEventQueryTests {
    private struct Fixture {
        let home: URL
        let database: AviaryDatabase

        init() throws {
            home = try makeTemporaryHome()
            database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: home)
        }

        func addRun(_ run: RunID, agent: String, project: String, title: String? = nil)
            async throws
        {
            let row = Run(
                id: run, projectId: project, agentId: agent, state: .running,
                cwd: "/work/\(project)", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual, title: title)
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES (?, ?, 'p', 1, 5) ON CONFLICT (id) DO NOTHING
                        """, arguments: [project, "/work/\(project)"])
                try db.insertRun(row)
            }
        }

        @discardableResult
        func add(
            _ run: RunID, ts: Int64, kind: EventKind = .net, attrs: RecordJSON? = nil,
            blobs: RecordJSON? = nil
        ) async throws -> Event {
            try await database.write { db in
                try db.appendEvent(
                    Event(
                        runId: run, id: 0, ts: ts, kind: kind, source: .hostGateway,
                        trust: .host, summary: "e\(ts)", status: .ok, attrs: attrs, blobs: blobs))
            }
        }

        func page(_ request: AllEventsRequest) async throws -> AllEventsPage {
            try await database.read { try $0.allEventsPage(request) }
        }
    }

    private let runA = RunID(ulid: ULID(value: 1))
    private let runB = RunID(ulid: ULID(value: 2))
    private let runC = RunID(ulid: ULID(value: 3))

    /// Three runs: A (agent x, project p1, titled), B (agent y, project p1), C (agent x, p2).
    private func seeded() async throws -> Fixture {
        let f = try Fixture()
        try await f.addRun(runA, agent: "x", project: "p1", title: "First")
        try await f.addRun(runB, agent: "y", project: "p1")
        try await f.addRun(runC, agent: "x", project: "p2")
        try await f.add(runA, ts: 10, kind: .net)
        try await f.add(runA, ts: 20, kind: .tool)
        try await f.add(runB, ts: 15, kind: .dns)
        try await f.add(runB, ts: 30, kind: .net)
        try await f.add(runC, ts: 25, kind: .blocked)
        try await f.add(runC, ts: 5, kind: .user)
        return f
    }

    private func times(_ page: AllEventsPage) -> [Int64] { page.items.map(\.event.ts) }

    @Test func newestFirstWithTheRunsAgentProjectAndTitle() async throws {
        let f = try await seeded()
        defer { Task { await f.remove() } }
        let page = try await f.page(AllEventsRequest())
        #expect(times(page) == [30, 25, 20, 15, 10, 5])
        #expect(page.nextCursor == nil)
        #expect(page.totals == nil)
        let first = try #require(page.items.first(where: { $0.event.runId == runA }))
        #expect(first.agentId == "x" && first.projectId == "p1" && first.title == "First")
        #expect(page.items.first(where: { $0.event.runId == runB })?.title == nil)
    }

    @Test func filtersAloneAndTogether() async throws {
        let f = try await seeded()
        defer { Task { await f.remove() } }
        #expect(try await times(f.page(AllEventsRequest(agentId: "x"))) == [25, 20, 10, 5])
        #expect(try await times(f.page(AllEventsRequest(projectId: "p1"))) == [30, 20, 15, 10])
        #expect(try await times(f.page(AllEventsRequest(from: 10, to: 25))) == [25, 20, 15, 10])
        #expect(try await times(f.page(AllEventsRequest(kinds: [.tool, .user]))) == [20, 5])
        #expect(try await times(f.page(AllEventsRequest(networkOnly: true))) == [30, 25, 15, 10])
        #expect(
            try await times(
                f.page(
                    AllEventsRequest(
                        from: 6, to: 30, agentId: "x", projectId: "p1", networkOnly: true)))
                == [10])
        #expect(try await times(f.page(AllEventsRequest(kinds: []))) == [])
        #expect(
            try await times(f.page(AllEventsRequest(kinds: [.tool], networkOnly: true))) == [])
    }

    @Test func anUnknownAgentOrProjectIsAnEmptyPageNotAnError() async throws {
        let f = try await seeded()
        defer { Task { await f.remove() } }
        let page = try await f.page(AllEventsRequest(agentId: "nobody", totals: true))
        #expect(page.items.isEmpty && page.nextCursor == nil && page.totals == [])
        #expect(try await f.page(AllEventsRequest(projectId: "nothing")).items.isEmpty)
    }

    /// Pages through more than two pages while new events arrive: no item twice, none of those
    /// that existed lost.
    @Test func pagingIsStableWhileEventsArrive() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        try await f.addRun(runA, agent: "x", project: "p1")
        try await f.addRun(runB, agent: "y", project: "p1")
        var existing: Set<String> = []
        for n in 0..<11 {
            // Two runs share some times, so the run id and the event id break the ties.
            let run = n % 2 == 0 ? runA : runB
            let event = try await f.add(run, ts: Int64(100 + n / 2))
            existing.insert("\(event.runId.rawValue)/\(event.id)")
        }
        var seen: [String] = []
        var cursor: String?
        var pages = 0
        repeat {
            let page = try await f.page(AllEventsRequest(limit: 3, cursor: cursor))
            #expect(page.items.count <= 3)
            seen += page.items.map { "\($0.event.runId.rawValue)/\($0.event.id)" }
            cursor = page.nextCursor
            pages += 1
            // New events, newer and older than the cursor, between pages.
            try await f.add(runA, ts: 1000 + Int64(pages))
            try await f.add(runB, ts: 1000 + Int64(pages))
        } while cursor != nil && pages < 20
        #expect(pages == 4)
        #expect(Set(seen).count == seen.count)
        #expect(existing.isSubset(of: Set(seen)))
    }

    @Test func aPageNeverExceedsTheMaximum() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        try await f.addRun(runA, agent: "x", project: "p1")
        try await f.database.write { db in
            for n in 0..<(AllEventsRequest.maxLimit + 20) {
                _ = try db.appendEvent(
                    Event(
                        runId: runA, id: 0, ts: Int64(n), kind: .net, source: .hostGateway,
                        trust: .host, summary: "e", status: .ok))
            }
        }
        let page = try await f.page(AllEventsRequest(limit: AllEventsRequest.maxLimit))
        #expect(page.items.count == AllEventsRequest.maxLimit)
        #expect(page.nextCursor != nil)
        // A request that skipped the boundary check is refused by the store, never widened.
        var wide = AllEventsRequest()
        wide.limit = AllEventsRequest.maxLimit + 1
        await #expect(throws: AviaryError.self) { try await f.page(wide) }
    }

    @Test func badCursorsAreRefusedWithAPlainError() async throws {
        let f = try await seeded()
        defer { Task { await f.remove() } }
        let first = try await f.page(AllEventsRequest(limit: 2))
        let cursor = try #require(first.nextCursor)
        // The same cursor with the same filters works.
        #expect(try await f.page(AllEventsRequest(limit: 2, cursor: cursor)).items.count == 2)
        let ghost = AllEventsCursor(
            ts: 20, id: 99, fingerprint: AllEventsCursor.fingerprint(AllEventsRequest()),
            runId: runA
        ).text
        let otherRun = AllEventsCursor(
            ts: 20, id: 2, fingerprint: AllEventsCursor.fingerprint(AllEventsRequest()),
            runId: runC
        ).text
        let bad = [
            "nonsense", "c1.20.2.0123456789abcdef", "c1.20.2.0123456789abcdef.run_x",
            "c2" + cursor.dropFirst(2), "c1.-1.2.0123456789abcdef.\(runA.rawValue)",
            "c1.+20.2.0123456789abcdef.\(runA.rawValue)", ghost, otherRun,
            String(cursor.dropLast()),
        ]
        for text in bad {
            do {
                _ = try await f.page(AllEventsRequest(limit: 2, cursor: text))
                Issue.record("accepted \(text)")
            } catch let error as AviaryError {
                #expect(error.code == .invalidState)
                #expect(!error.message.contains(text))
            }
        }
        // A cursor of other filters is refused.
        for other in [
            AllEventsRequest(agentId: "x", limit: 2, cursor: cursor),
            AllEventsRequest(networkOnly: true, limit: 2, cursor: cursor),
            AllEventsRequest(from: 0, limit: 2, cursor: cursor),
        ] {
            await #expect(throws: AviaryError.self) { try await f.page(other) }
        }
    }

    @Test func totalsPerAgentFromTheStore() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        try await f.addRun(runA, agent: "x", project: "p1")
        try await f.addRun(runB, agent: "x", project: "p2")
        try await f.addRun(runC, agent: "y", project: "p1")
        func usage(_ input: Int64, _ output: Int64, cost: RecordJSON?) -> RecordJSON {
            var fields: [String: RecordJSON] = [
                TraceKeys.inputTokens: .int(input), TraceKeys.outputTokens: .int(output),
            ]
            if let cost { fields[TraceKeys.costUsd] = cost }
            return .object(fields)
        }
        try await f.add(runA, ts: 1, kind: .context, attrs: usage(100, 10, cost: .double(0.25)))
        try await f.add(runA, ts: 2, kind: .net)
        try await f.add(runA, ts: 3, kind: .net)
        try await f.add(runB, ts: 4, kind: .context, attrs: usage(50, 5, cost: .double(0.5)))
        // Not counted: a negative value, a text, and the keys on an event that is not `context`.
        try await f.add(runB, ts: 5, kind: .context, attrs: usage(-7, 0, cost: .string("1")))
        try await f.add(runB, ts: 6, kind: .assistant, attrs: usage(1000, 1000, cost: .int(9)))
        try await f.add(runC, ts: 7, kind: .net)
        let page = try await f.page(AllEventsRequest(kinds: [.user], totals: true))
        #expect(
            page.totals == [
                AgentTotals(
                    agentId: "x", runs: 2, requests: 2, inputTokens: 150, outputTokens: 15,
                    costUsd: 0.75),
                AgentTotals(agentId: "y", runs: 1, requests: 1),
            ])
        // Over the same time range and project.
        let narrow = try await f.page(AllEventsRequest(from: 2, projectId: "p1", totals: true))
        #expect(
            narrow.totals == [
                AgentTotals(agentId: "x", runs: 1, requests: 2),
                AgentTotals(agentId: "y", runs: 1, requests: 1),
            ])
        // Only on a first page.
        let first = try await f.page(AllEventsRequest(limit: 1, totals: true))
        let next = try await f.page(
            AllEventsRequest(limit: 1, cursor: try #require(first.nextCursor), totals: true))
        #expect(next.totals == nil)
    }

    /// The answer holds the event in the form `events` gives: blob hashes, never blob bodies.
    @Test func itemsCarryTheSameEventFormAsEvents() async throws {
        let f = try Fixture()
        defer { Task { await f.remove() } }
        try await f.addRun(runA, agent: "x", project: "p1")
        let hash = String(repeating: "a", count: 64)
        try await f.database.write {
            try $0.recordBlobDigest(sha256: hash, sha384: String(repeating: "b", count: 96))
        }
        try await f.add(runA, ts: 1, blobs: .object(["requestBody": .string(hash)]))
        let all = try await f.page(AllEventsRequest()).items.map(\.event)
        let one = try #require(
            try await f.database.read {
                try $0.eventsPage(EventsRequest(runId: runA.rawValue), run: runA)
            })
        #expect(all == one.events)
    }

    @Test func theQueryChangesNothing() async throws {
        let f = try await seeded()
        defer { Task { await f.remove() } }
        func counts() async throws -> [Int] {
            try await f.database.read { db in
                try ["events", "runs", "projects"].map {
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? -1
                }
            }
        }
        let before = try await counts()
        _ = try await f.page(AllEventsRequest(limit: 2, totals: true))
        #expect(try await counts() == before)
    }
}
