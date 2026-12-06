import AviaryKit
import AviaryStorage
import Foundation
import GRDB
import Testing

@testable import aviaryd

// The `networkHosts` method and the `host` filter of `allEvents` at the daemon API (amendment
// C67). A fake service records what reaches it. Nothing reads or changes the real `~/.aviary`.

private final class RecordingHosts: EventReading {
    let hosts = Shared<[NetworkHostsRequest]>([])
    let all = Shared<[AllEventsRequest]>([])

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
        all.withLock { $0.append(request) }
        return AllEventsPage(items: [], nextCursor: nil)
    }

    func networkHosts(_ request: NetworkHostsRequest) async throws(AviaryError)
        -> NetworkHostsPage
    {
        hosts.withLock { $0.append(request) }
        return NetworkHostsPage(rows: [], nextCursor: nil)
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

@Suite struct NetworkHostsAPITests {
    private func api(_ events: any EventReading, _ fixture: ServeFixture) -> DaemonAPI {
        var services = fixture.services
        services.events = events
        return DaemonAPI(services: services, state: ServeState())
    }

    private func encode<T: Encodable>(_ value: T) -> Data { try! XPCEnvelope.encode(value) }

    @Test func aSoundRequestReachesTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let events = RecordingHosts()
        let api = api(events, fixture)
        let request = NetworkHostsRequest(
            from: 1, to: 2, agentId: "claude-code", projectId: "p-1", limit: 20, cursor: "h")
        _ = try await ask(NetworkHostsPage.self) {
            api.networkHosts(request: encode(request), reply: $0)
        }.get()
        #expect(events.hosts.withLock { $0 } == [request])
        let filtered = AllEventsRequest(networkOnly: true, limit: 50, host: "api.anthropic.com")
        _ = try await ask(AllEventsPage.self) {
            api.allEvents(request: encode(filtered), reply: $0)
        }.get()
        #expect(events.all.withLock { $0 } == [filtered])
    }

    /// Security negative test: a bad request is refused as `invalidState`, never reaches the
    /// service, and its text is not echoed. A too-long host is refused.
    @Test func badRequestsNeverReachTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let events = RecordingHosts()
        let api = api(events, fixture)
        let long = "secret-" + String(repeating: "a", count: 300)
        var bad: [NetworkHostsRequest] = []
        for limit in [0, -1, 101, Int.max, Int.min] {
            bad.append(NetworkHostsRequest(limit: limit))
        }
        bad += [
            NetworkHostsRequest(from: 10, to: 9), NetworkHostsRequest(to: -1),
            NetworkHostsRequest(agentId: long), NetworkHostsRequest(projectId: ""),
            NetworkHostsRequest(cursor: ""),
            NetworkHostsRequest(cursor: String(repeating: long, count: 4)),
        ]
        for request in bad {
            let result = await ask(NetworkHostsPage.self) {
                api.networkHosts(request: encode(request), reply: $0)
            }
            guard case .failure(let error) = result else {
                Issue.record("accepted \(request)")
                continue
            }
            #expect(error.code == .invalidState)
            #expect(!error.message.contains("secret-"))
        }
        for host in [long, "", "a b", "a\u{0}b"] {
            let result = await ask(AllEventsPage.self) {
                api.allEvents(request: encode(AllEventsRequest(host: host)), reply: $0)
            }
            guard case .failure(let error) = result else {
                Issue.record("accepted a bad host")
                continue
            }
            #expect(error.code == .invalidState)
            #expect(!error.message.contains("secret-"))
        }
        for data in [Data("not json".utf8), Data(count: (1 << 20) + 1)] {
            guard
                case .failure = await ask(
                    NetworkHostsPage.self,
                    {
                        api.networkHosts(request: data, reply: $0)
                    })
            else {
                Issue.record("accepted garbage")
                continue
            }
        }
        #expect(events.hosts.withLock { $0 }.isEmpty)
        #expect(events.all.withLock { $0 }.isEmpty)
    }

    /// Through the stored service: a cursor that does not parse is `invalidState`.
    @Test func theStoredServiceRefusesABadCursor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-network-hosts-api-" + UUID().uuidString.lowercased(), isDirectory: true)
        let folder = try DataFolder.open(home: root, storageRoot: root.path + "/data")
        let database = try AviaryDatabase(folder: folder)
        let fixture = try ServeFixture()
        defer {
            fixture.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let api = api(StoredEvents(database: database), fixture)
        let empty = try await ask(NetworkHostsPage.self) {
            api.networkHosts(request: encode(NetworkHostsRequest()), reply: $0)
        }.get()
        #expect(empty.rows.isEmpty && empty.nextCursor == nil && empty.unplacedBlocked == 0)
        let result = await ask(NetworkHostsPage.self) {
            api.networkHosts(
                request: encode(NetworkHostsRequest(cursor: "h1.1.1.1.x.y")), reply: $0)
        }
        guard case .failure(let error) = result else {
            Issue.record("accepted a bad cursor")
            try? await database.close()
            return
        }
        #expect(error.code == .invalidState)
        try? await database.close()
    }
}
