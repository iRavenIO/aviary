import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import aviaryd

// The Events methods of the daemon API (M5 task T3). The first group uses a fake service and
// checks the XPC boundary only; the second reads a temporary database through `StoredEvents`.
// Nothing reads or changes the real `~/.aviary` or data folder.

/// A fake Events service. It records every request that reaches it.
final class FakeEvents: EventReading {
    let calls = Shared<[String]>([])

    func events(_ request: EventsRequest, run: RunID) async throws(AviaryError) -> EventsPage {
        calls.withLock { $0.append("events:\(run.rawValue):\(request.limit)") }
        return EventsPage(events: [], lastId: request.afterId, hasMore: false, state: .running)
    }

    func networkCoverage(run: RunID) async throws(AviaryError) -> NetworkCoverage {
        calls.withLock { $0.append("coverage:\(run.rawValue)") }
        return NetworkCoverage(connections: 1)
    }
}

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

@Suite struct EventAPITests {
    private func api(_ events: any EventReading, _ fixture: ServeFixture) -> DaemonAPI {
        var services = fixture.services
        services.events = events
        return DaemonAPI(services: services, state: ServeState())
    }

    private func encode<T: Encodable>(_ value: T) -> Data { try! XPCEnvelope.encode(value) }

    private let run = RunID(generator: ULIDGenerator()).rawValue

    @Test func goodRequestsReachTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let events = FakeEvents()
        let api = api(events, fixture)
        let page = try await ask(EventsPage.self) {
            api.events(
                request: encode(
                    EventsRequest(
                        runId: run, afterId: 7, limit: 500, kinds: [.net, .dns], tail: nil,
                        refreshIds: [1, 2, 3])), reply: $0)
        }.get()
        #expect(page.lastId == 7)
        _ = try await ask(EventsPage.self) {
            api.events(request: encode(EventsRequest(runId: run, tail: 2000)), reply: $0)
        }.get()
        let coverage = try await ask(NetworkCoverage.self) {
            api.networkCoverage(runId: run, reply: $0)
        }.get()
        #expect(coverage.connections == 1)
        #expect(
            events.calls.withLock { $0 }
                == ["events:\(run):500", "events:\(run):500", "coverage:\(run)"])
    }

    /// Security negative test: every number outside its range is refused as `invalidState`
    /// and never reaches the service.
    @Test func outOfRangeNumbersNeverReachTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let events = FakeEvents()
        let api = api(events, fixture)
        var bad: [EventsRequest] = []
        for limit in [0, -1, 501, 1_000_000, Int.max, Int.min] {
            bad.append(EventsRequest(runId: run, limit: limit))
        }
        bad.append(EventsRequest(runId: run, afterId: -1))
        bad.append(EventsRequest(runId: run, afterId: Int.min))
        for tail in [0, -5, 2001, Int.max] {
            bad.append(EventsRequest(runId: run, tail: tail))
        }
        bad.append(EventsRequest(runId: run, refreshIds: Array(1...201)))
        bad.append(EventsRequest(runId: run, refreshIds: [4, 5, 4]))
        bad.append(EventsRequest(runId: run, refreshIds: [-1]))
        for request in bad {
            let result = await ask(EventsPage.self) {
                api.events(request: encode(request), reply: $0)
            }
            #expect(code(result) == .invalidState)
        }
        #expect(events.calls.withLock { $0 }.isEmpty)
    }

    /// The edges that are allowed pass.
    @Test func theEdgesOfEveryRangeAreAccepted() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let events = FakeEvents()
        let api = api(events, fixture)
        let ok = [
            EventsRequest(runId: run, afterId: 0, limit: 1),
            EventsRequest(runId: run, limit: 500),
            EventsRequest(runId: run, tail: 1),
            EventsRequest(runId: run, tail: 2000),
            EventsRequest(runId: run, refreshIds: Array(0..<200)),
        ]
        for request in ok {
            _ = try await ask(EventsPage.self) {
                api.events(request: encode(request), reply: $0)
            }.get()
        }
        #expect(events.calls.withLock { $0 }.count == ok.count)
    }

    /// Security negative test: a run id that is not a run id is answered as unknown, never
    /// reaches the service and is not echoed.
    @Test func aMalformedRunIdNeverReachesTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let events = FakeEvents()
        let api = api(events, fixture)
        let hostile = "../../etc\u{0}" + String(repeating: "A", count: 300)
        let forms = [
            "", "run_", "../../etc/passwd", "RUN-UPPER", "x\u{202E}", hostile,
            String(repeating: "a", count: 129), run + "x",
        ]
        for bad in forms {
            let result = await ask(EventsPage.self) {
                api.events(request: encode(EventsRequest(runId: bad)), reply: $0)
            }
            #expect(code(result) == .notFound)
            if case .failure(let error) = result {
                // Review A-9: not even a short prefix of the text comes back.
                #expect(!error.message.contains("AAAA"))
                #expect(!error.message.contains("etc"))
            }
            let coverage = await ask(NetworkCoverage.self) {
                api.networkCoverage(runId: bad, reply: $0)
            }
            #expect(code(coverage) == .notFound)
        }
        #expect(events.calls.withLock { $0 }.isEmpty)
    }

    /// Security negative test: data that is not a request, an unknown kind and a request over
    /// the size limit are refused before the service.
    @Test func badBytesNeverReachTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let events = FakeEvents()
        let api = api(events, fixture)
        let unknownKind = Data(
            """
            {"runId":"\(run)","afterId":0,"limit":10,"kinds":["bogus"],"refreshIds":[]}
            """.utf8)
        let inputs: [Data] = [
            Data(), Data("not json".utf8), Data([0xff, 0xfe, 0x00]), unknownKind,
            Data(repeating: UInt8(ascii: " "), count: DaemonAPI.Limit.requestBytes + 1),
        ]
        for input in inputs {
            let result = await ask(EventsPage.self) { api.events(request: input, reply: $0) }
            #expect(code(result) != nil)
        }
        #expect(events.calls.withLock { $0 }.isEmpty)
    }

    @Test func theDefaultServiceAnswersNotAvailable() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = DaemonAPI(services: fixture.services, state: ServeState())
        let result = await ask(EventsPage.self) {
            api.events(request: encode(EventsRequest(runId: run)), reply: $0)
        }
        #expect(code(result) == .invalidState)
    }

    // MARK: The stored service

    private struct Store {
        let root: URL
        let database: AviaryDatabase

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-events-api-" + UUID().uuidString.lowercased(), isDirectory: true)
            let folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
            database = try AviaryDatabase(folder: folder)
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
        }

        func addRun(_ id: RunID, events count: Int) async throws {
            let row = Run(
                id: id, projectId: "p-abc123", agentId: "claude-code", state: .running,
                cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
            try await database.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO projects (id, path, name, configValid, createdAt)
                        VALUES ('p-abc123', '/work/p', 'p', 1, 5)
                        ON CONFLICT (id) DO NOTHING
                        """)
                try db.insertRun(row)
                for n in 0..<count {
                    try db.appendEvent(
                        Event(
                            runId: id, id: 0, ts: Int64(n), kind: .net, source: .hostGateway,
                            trust: .host, summary: "GET a/b", status: .ok))
                }
            }
        }
    }

    /// Security negative test: a run that does not exist is `notFound` for both calls, and a
    /// reply is never larger than the caps even over a database with more events.
    @Test func aMissingRunIsNotFoundAndRepliesStayWithinTheCaps() async throws {
        let store = try Store()
        let live = RunID(generator: ULIDGenerator())
        try await store.addRun(live, events: 2600)
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = api(StoredEvents(database: store.database), fixture)

        let missing = RunID(generator: ULIDGenerator()).rawValue
        let events = await ask(EventsPage.self) {
            api.events(request: encode(EventsRequest(runId: missing)), reply: $0)
        }
        #expect(code(events) == .notFound)
        let coverage = await ask(NetworkCoverage.self) {
            api.networkCoverage(runId: missing, reply: $0)
        }
        #expect(code(coverage) == .notFound)

        let page = try await ask(EventsPage.self) {
            api.events(request: encode(EventsRequest(runId: live.rawValue, limit: 500)), reply: $0)
        }.get()
        #expect(page.events.count == 500 && page.hasMore && page.lastId == 500)
        let tail = try await ask(EventsPage.self) {
            api.events(request: encode(EventsRequest(runId: live.rawValue, tail: 2000)), reply: $0)
        }.get()
        #expect(tail.events.count == 2000 && tail.lastId == 2600 && !tail.hasMore)
        let known = try await ask(NetworkCoverage.self) {
            api.networkCoverage(runId: live.rawValue, reply: $0)
        }.get()
        #expect(known == NetworkCoverage())
        await store.remove()
    }
}
