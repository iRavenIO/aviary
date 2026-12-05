import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import aviaryd

// The `allEvents` method of the daemon API (premium plan task C1). The first group checks the XPC
// boundary with a fake service; the second reads a temporary database through `StoredEvents`.
// Nothing reads or changes the real `~/.aviary` or data folder.

/// A fake service that records every `allEvents` request that reaches it.
private final class RecordingEvents: EventReading {
    let calls = Shared<[AllEventsRequest]>([])

    func events(_ request: EventsRequest, run: RunID) async throws(AviaryError) -> EventsPage {
        throw UnavailableEvents.error
    }
    func networkCoverage(run: RunID) async throws(AviaryError) -> NetworkCoverage {
        throw UnavailableEvents.error
    }
    func eventBlob(_ request: EventBlobRequest, run: RunID) async throws(AviaryError)
        -> EventBlobReply
    { throw UnavailableEvents.error }

    func allEvents(_ request: AllEventsRequest) async throws(AviaryError) -> AllEventsPage {
        calls.withLock { $0.append(request) }
        return AllEventsPage(items: [], nextCursor: nil)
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

@Suite struct AllEventsAPITests {
    private func api(_ events: any EventReading, _ fixture: ServeFixture) -> DaemonAPI {
        var services = fixture.services
        services.events = events
        return DaemonAPI(services: services, state: ServeState())
    }

    private func call(_ api: DaemonAPI, _ data: Data) async -> Result<AllEventsPage, AviaryError> {
        await ask(AllEventsPage.self) { api.allEvents(request: data, reply: $0) }
    }

    private func encode<T: Encodable>(_ value: T) -> Data { try! XPCEnvelope.encode(value) }

    @Test func aSoundRequestReachesTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let events = RecordingEvents()
        let request = AllEventsRequest(
            from: 1, to: 2, agentId: "claude-code", projectId: "p-1", kinds: [.net],
            networkOnly: true, limit: 500, cursor: "c", totals: true)
        _ = try await call(api(events, fixture), encode(request)).get()
        #expect(events.calls.withLock { $0 } == [request])
    }

    /// Security negative test: every request that breaks a rule is refused as `invalidState`,
    /// never reaches the service, and its text is not echoed.
    @Test func badRequestsNeverReachTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let events = RecordingEvents()
        let api = api(events, fixture)
        let long = "secret-" + String(repeating: "a", count: 200)
        var bad: [AllEventsRequest] = []
        for limit in [0, -1, 501, Int.max, Int.min] { bad.append(AllEventsRequest(limit: limit)) }
        bad += [
            AllEventsRequest(from: 10, to: 9), AllEventsRequest(from: -1),
            AllEventsRequest(agentId: long), AllEventsRequest(projectId: long),
            AllEventsRequest(agentId: ""), AllEventsRequest(agentId: "a\u{0}b"),
            AllEventsRequest(cursor: long + long), AllEventsRequest(cursor: ""),
            AllEventsRequest(kinds: Array(repeating: .net, count: 33)),
        ]
        for request in bad {
            let result = await call(api, encode(request))
            guard case .failure(let error) = result else {
                Issue.record("accepted \(request)")
                continue
            }
            #expect(error.code == .invalidState)
            #expect(!error.message.contains("secret-"))
        }
        // Not JSON, a wrong type, and a request over the size limit.
        let garbage = [
            Data("not json".utf8),
            Data(#"{"limit":"ten","networkOnly":false,"totals":false}"#.utf8),
            Data(count: (1 << 20) + 1),
        ]
        for data in garbage {
            guard case .failure = await call(api, data) else {
                Issue.record("accepted garbage")
                continue
            }
        }
        #expect(events.calls.withLock { $0 }.isEmpty)
    }

    // MARK: The stored service

    private struct Store {
        let root: URL
        let database: AviaryDatabase

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "aviary-all-events-api-" + UUID().uuidString.lowercased(), isDirectory: true)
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

    /// Security negative test through the API: a page stays within the maximum, a bad cursor and
    /// a cursor of other filters are `invalidState`, and an unknown agent is an empty page.
    @Test func theStoredServiceKeepsTheCapsAndRefusesBadCursors() async throws {
        let store = try Store()
        try await store.addRun(RunID(generator: ULIDGenerator()), events: 600)
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = api(StoredEvents(database: store.database), fixture)
        let page = try await call(api, encode(AllEventsRequest(limit: 500, totals: true))).get()
        #expect(page.items.count == 500)
        #expect(page.totals?.first?.requests == 600)
        let cursor = try #require(page.nextCursor)
        let rest = try await call(api, encode(AllEventsRequest(limit: 500, cursor: cursor))).get()
        #expect(rest.items.count == 100 && rest.nextCursor == nil)
        for request in [
            AllEventsRequest(cursor: "c1.1.1.0000000000000000.run_bad"),
            AllEventsRequest(agentId: "claude-code", limit: 500, cursor: cursor),
        ] {
            guard case .failure(let error) = await call(api, encode(request)) else {
                Issue.record("accepted a bad cursor")
                continue
            }
            #expect(error.code == .invalidState)
        }
        let none = try await call(api, encode(AllEventsRequest(agentId: "nobody"))).get()
        #expect(none.items.isEmpty && none.nextCursor == nil)
        await store.remove()
    }
}
