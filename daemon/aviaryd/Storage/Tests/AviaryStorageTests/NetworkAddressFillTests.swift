import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

// The address of a network event filled from its connection (amendment C67), and the fixture the
// network host tests share. Every database is in a temporary home, never the real data folder.

struct NetworkFixture {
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

    func addRun(_ run: RunID, agent: String = "claude", project: String = "p1") async throws {
        let row = Run(
            id: run, projectId: project, agentId: agent, state: .running,
            cwd: "/work/\(project)", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO projects (id, path, name, configValid, createdAt)
                    VALUES (?, ?, 'p', 1, 5) ON CONFLICT (id) DO NOTHING
                    """, arguments: [project, "/work/\(project)"])
            try db.insertRun(row)
        }
    }

    func addConnection(
        _ run: RunID, _ id: Int, address: String?, name: String? = nil, start: Int64 = 1,
        proto: String = "https"
    ) async throws {
        try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO connections (runId, id, startTs, protocol, visibility, name,
                        address, status)
                    VALUES (?, ?, ?, ?, 'inspected', ?, ?, 'completed')
                    """,
                arguments: [run.rawValue, id, start, proto, name, address])
        }
    }

    /// A network event of `run` at `ts` with these attrs members.
    @discardableResult
    func addNet(
        _ run: RunID, ts: Int64, kind: EventKind = .net, _ members: [String: RecordJSON]
    ) async throws -> Event {
        try await database.write { db in
            try db.appendEvent(
                Event(
                    runId: run, id: 0, ts: ts, kind: kind, source: .hostGateway, trust: .host,
                    summary: "e\(ts)", status: kind == .blocked ? .blocked : .ok,
                    attrs: .object(members)))
        }
    }

    /// The statements `body` runs, counted with a statement trace.
    func counting<T>(_ body: @escaping @Sendable (GRDB.Database) throws -> T) async throws
        -> (T, [String])
    where T: Sendable {
        try await database.read { db in
            let box = StatementBox()
            db.trace(options: .statement) { event in box.add("\(event)") }
            defer { db.trace(options: [], nil) }
            let value = try body(db)
            return (value, box.all)
        }
    }
}

final class StatementBox: @unchecked Sendable {
    private var items: [String] = []
    private let lock = NSLock()
    func add(_ text: String) { lock.withLock { items.append(text) } }
    var all: [String] { lock.withLock { items } }
}

func address(_ event: Event) -> String? {
    guard case .object(let attrs)? = event.attrs, case .string(let text)? = attrs["address"]
    else { return nil }
    return text
}

@Suite struct NetworkAddressFillTests {
    private let runA = RunID(ulid: ULID(value: 1))
    private let runB = RunID(ulid: ULID(value: 2))

    private func exchange(_ connection: Int64, host: String = "api.anthropic.com")
        -> [String: RecordJSON]
    {
        ["protocol": .string("http"), "host": .string(host), "connectionId": .int(connection)]
    }

    @Test func exchangeEventGainsTheAddressOfItsConnection() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addConnection(runA, 7, address: "160.79.104.10")
        try await f.addNet(runA, ts: 10, exchange(7))
        let page = try await f.database.read { try $0.allEventsPage(AllEventsRequest()) }
        #expect(page.items.map { address($0.event) } == ["160.79.104.10"])
        let runPage = try await f.database.read {
            try $0.eventsPage(EventsRequest(runId: runA.rawValue), run: runA)
        }
        #expect(runPage?.events.map(address) == ["160.79.104.10"])
        // The stored event does not change.
        let stored = try await f.database.read {
            try $0.eventsAfter(run: runA, afterId: 0, limit: 5)
        }
        #expect(stored.map(address) == [nil])
        await f.remove()
    }

    @Test func blockedEventWithoutConnectionStaysWithoutAddress() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addConnection(runA, 1, address: nil)
        // No connection row at all, and a row with no address.
        try await f.addNet(runA, ts: 10, kind: .blocked, exchange(99))
        try await f.addNet(runA, ts: 20, kind: .blocked, exchange(1))
        try await f.addNet(runA, ts: 30, kind: .blocked, ["host": .string("x.test")])
        let page = try await f.database.read { try $0.allEventsPage(AllEventsRequest()) }
        #expect(page.items.map { address($0.event) } == [nil, nil, nil])
        await f.remove()
    }

    @Test func anotherRunsConnectionNeverFillsIt() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addRun(runB)
        try await f.addConnection(runB, 7, address: "160.79.104.10")
        try await f.addNet(runA, ts: 10, exchange(7))
        let page = try await f.database.read { try $0.allEventsPage(AllEventsRequest()) }
        #expect(page.items.map { address($0.event) } == [nil])
        await f.remove()
    }

    @Test func anAddressAlreadyPresentIsKept() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addConnection(runA, 7, address: "160.79.104.10")
        var members = exchange(7)
        members["address"] = .string("1.1.1.1")
        try await f.addNet(runA, ts: 10, members)
        let page = try await f.database.read { try $0.allEventsPage(AllEventsRequest()) }
        #expect(page.items.map { address($0.event) } == ["1.1.1.1"])
        await f.remove()
    }

    /// The real shape of an exchange: its connection is av-proxy's (stored id 4n+1), dialled at
    /// the gateway's DNS pool; av-injector's connection (4n+2) of the same name holds the
    /// server's address.
    @Test func aPoolAddressGivesWayToTheServerOfTheSameName() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addRun(runB)
        try await f.addConnection(runA, 5, address: "198.18.0.3", name: "api.anthropic.com")
        try await f.addConnection(
            runA, 6, address: "160.79.104.10", name: "api.anthropic.com", start: 5)
        try await f.addConnection(
            runA, 10, address: "160.79.104.11", name: "api.anthropic.com", start: 9)
        try await f.addConnection(runA, 14, address: "10.0.0.2", name: "api.anthropic.com")
        try await f.addConnection(
            runA, 18, address: "198.51.100.1", name: "api.anthropic.com", proto: "dns")
        // Another run's server of the same name never fills it.
        try await f.addConnection(runB, 6, address: "93.184.216.34", name: "github.com")
        try await f.addConnection(runA, 9, address: "198.18.0.4", name: "github.com")
        try await f.addNet(runA, ts: 10, exchange(5))
        try await f.addNet(runA, ts: 20, exchange(9, host: "github.com"))
        let page = try await f.database.read { try $0.allEventsPage(AllEventsRequest()) }
        // The newest server connection of the name wins; with none the pool address stays.
        #expect(page.items.map { address($0.event) } == ["198.18.0.4", "160.79.104.11"])
        await f.remove()
    }

    @Test func onePageTakesOneExtraQuery() async throws {
        let f = try NetworkFixture()
        try await f.addRun(runA)
        try await f.addRun(runB)
        for id in 1...5 {
            try await f.addConnection(runA, id, address: "160.79.104.\(id)")
            try await f.addConnection(runB, id, address: "93.184.216.\(id)")
            try await f.addNet(runA, ts: Int64(id * 10), exchange(Int64(id)))
            try await f.addNet(runB, ts: Int64(id * 10 + 1), exchange(Int64(id)))
        }
        let (page, statements) = try await f.counting { db in
            try db.allEventsPage(AllEventsRequest(totals: false))
        }
        #expect(page.items.count == 10)
        #expect(page.items.allSatisfy { address($0.event) != nil })
        #expect(statements.filter { $0.contains("JOIN connections") }.count == 1)
        // A page with nothing to fill reads no connection.
        let (_, none) = try await f.counting { db in
            try db.allEventsPage(AllEventsRequest(kinds: [.tool], totals: false))
        }
        #expect(none.filter { $0.contains("connections") }.isEmpty)
        let (runPage, perRun) = try await f.counting { db in
            try db.eventsPage(EventsRequest(runId: runA.rawValue, refreshIds: [1, 2]), run: runA)
        }
        #expect(runPage?.events.count == 5)
        #expect(runPage?.refreshed.map(address) == ["160.79.104.1", "160.79.104.2"])
        #expect(perRun.filter { $0.contains("JOIN connections") }.count == 1)
        await f.remove()
    }
}
