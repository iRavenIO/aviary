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

    func eventBlob(_ request: EventBlobRequest, run: RunID) async throws(AviaryError)
        -> EventBlobReply
    {
        calls.withLock { $0.append("blob:\(run.rawValue):\(request.eventId):\(request.name)") }
        return EventBlobReply(data: Data([7]), cut: false)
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
        #expect(known == NetworkCoverage(destinations: []))
        await store.remove()
    }

    /// The reply of `networkCoverage` carries the public destinations of the run, not another
    /// run's, and not the gateway's DNS pool or a private address.
    @Test func networkCoverageCarriesTheRunsPublicDestinations() async throws {
        let store = try Store()
        let live = RunID(generator: ULIDGenerator())
        let other = RunID(generator: ULIDGenerator())
        try await store.addRun(live, events: 0)
        try await store.addRun(other, events: 0)
        try await store.database.write { db in
            func add(_ run: RunID, _ id: Int, _ address: String, _ name: String?, _ down: Int)
                throws
            {
                try db.execute(
                    sql: """
                        INSERT INTO connections (runId, id, startTs, protocol, visibility, name,
                            address, status, bytesUp, bytesDown)
                        VALUES (?, ?, 1, 'https', 'inspected', ?, ?, 'completed', 0, ?)
                        """,
                    arguments: [run.rawValue, id, name, address, down])
            }
            try add(live, 1, "198.18.0.9", "api.example.com", 5)
            try add(live, 2, "104.18.1.1", "api.example.com", 70)
            try add(live, 3, "10.1.2.3", nil, 9)
            try add(other, 1, "8.8.8.8", nil, 9)
        }
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = api(StoredEvents(database: store.database), fixture)
        let reply = try await ask(NetworkCoverage.self) {
            api.networkCoverage(runId: live.rawValue, reply: $0)
        }.get()
        #expect(reply.connections == 3)
        #expect(
            reply.destinations == [
                NetworkDestination(
                    address: "104.18.1.1", name: "api.example.com", connections: 1, bytes: 70,
                    blocked: 0)
            ])
        await store.remove()
    }

    // MARK: eventBlob (ruling E27)

    /// Adds an event with `blobs` to `run` and returns its id.
    private func addEvent(
        _ store: Store, run: RunID, blobs: [String: String]
    ) async throws -> Int {
        try await store.database.write { db in
            try db.appendEvent(
                Event(
                    runId: run, id: 0, ts: 1, kind: .net, source: .hostGateway, trust: .host,
                    summary: "POST api/x", status: .ok,
                    blobs: .object(blobs.mapValues { .string($0) }))
            ).id
        }
    }

    @Test func eventBlobReturnsTheBlobAndCutsAtFourMebibytes() async throws {
        let store = try Store()
        let live = RunID(generator: ULIDGenerator())
        try await store.addRun(live, events: 0)
        let blobs = try #require(BlobStore.beside(store.database))
        let small = try blobs.put(Data("hello".utf8))
        let big = Data(repeating: 0x61, count: EventBlobRequest.maxBytes + 10)
        let large = try blobs.put(big)
        let id = try await addEvent(
            store, run: live, blobs: ["text": small, "responseBody": large])
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = api(StoredEvents(database: store.database), fixture)

        let one = try await ask(EventBlobReply.self) {
            api.eventBlob(
                request: encode(EventBlobRequest(runId: live.rawValue, eventId: id, name: "text")),
                reply: $0)
        }.get()
        #expect(one.data == Data("hello".utf8) && !one.cut)
        let two = try await ask(EventBlobReply.self) {
            api.eventBlob(
                request: encode(
                    EventBlobRequest(runId: live.rawValue, eventId: id, name: "responseBody")),
                reply: $0)
        }.get()
        #expect(two.data.count == EventBlobRequest.maxBytes && two.cut)
        #expect(two.data == big.prefix(EventBlobRequest.maxBytes))
        await store.remove()
    }

    /// Security negative test: another run's event, an event or a name that is not there, a
    /// name that is not a name, and a stored value that is not a hash all give an error and no
    /// bytes. The service is not called for a bad name.
    @Test func eventBlobRefusesWhatItShouldNotServe() async throws {
        let store = try Store()
        let mine = RunID(generator: ULIDGenerator())
        let other = RunID(generator: ULIDGenerator())
        try await store.addRun(mine, events: 1)
        try await store.addRun(other, events: 0)
        let blobs = try #require(BlobStore.beside(store.database))
        let secret = try blobs.put(Data("other run's bytes".utf8))
        _ = try await addEvent(store, run: other, blobs: ["text": secret])
        _ = try await addEvent(store, run: other, blobs: ["text": secret])
        let otherId = try await addEvent(store, run: other, blobs: ["text": secret])
        let traversal = try await addEvent(
            store, run: mine, blobs: ["text": "../../../etc/passwd"])
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = api(StoredEvents(database: store.database), fixture)
        func request(_ run: String, _ id: Int, _ name: String) async -> Result<
            EventBlobReply, AviaryError
        > {
            await EventAPITests.askBlob(
                api, encode(EventBlobRequest(runId: run, eventId: id, name: name)))
        }

        // Event 3 exists in the other run only.
        #expect(code(await request(mine.rawValue, otherId, "text")) == .notFound)
        // Event 1 of this run has no blobs; another run's blob name does not leak across.
        #expect(code(await request(mine.rawValue, 1, "text")) == .notFound)
        #expect(code(await request(mine.rawValue, 9999, "text")) == .notFound)
        // The name is missing.
        #expect(code(await request(other.rawValue, otherId, "requestBody")) == .notFound)
        // The stored value is not a hash: never read as a path.
        #expect(code(await request(mine.rawValue, traversal, "text")) == .notFound)
        // The run is unknown.
        let unknown = RunID(generator: ULIDGenerator()).rawValue
        #expect(code(await request(unknown, 1, "text")) == .notFound)
        #expect(code(await request("../x", 1, "text")) == .notFound)
        // A bad name or id is refused before the service.
        let fake = FakeEvents()
        let guarded = self.api(fake, fixture)
        for bad in ["", "a1", "a_b", "../x", "text\n", String(repeating: "a", count: 33)] {
            let result = await EventAPITests.askBlob(
                guarded, encode(EventBlobRequest(runId: mine.rawValue, eventId: 1, name: bad)))
            #expect(code(result) == .invalidState, "name \(bad.debugDescription)")
        }
        let zero = await EventAPITests.askBlob(
            guarded, encode(EventBlobRequest(runId: mine.rawValue, eventId: 0, name: "text")))
        #expect(code(zero) == .invalidState)
        let tooLarge = await EventAPITests.askBlob(
            guarded, Data(count: DaemonAPI.Limit.requestBytes + 1))
        #expect(code(tooLarge) == .invalidState)
        #expect(fake.calls.withLock { $0 }.isEmpty)
        await store.remove()
    }

    private static func askBlob(_ api: DaemonAPI, _ request: Data) async -> Result<
        EventBlobReply, AviaryError
    > {
        await ask(EventBlobReply.self) { api.eventBlob(request: request, reply: $0) }
    }

    @Test func eventBlobReachesTheServiceForAGoodRequest() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let fake = FakeEvents()
        let api = api(fake, fixture)
        let reply = try await Self.askBlob(
            api, encode(EventBlobRequest(runId: run, eventId: 4, name: "requestBody"))
        ).get()
        #expect(reply.data == Data([7]))
        #expect(fake.calls.withLock { $0 } == ["blob:\(run):4:requestBody"])
    }
}
