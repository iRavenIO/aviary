import AviaryKit
import AviaryTestSupport
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns
@testable import aviaryd

// `takeMacVersion` (next version plan, E6) through the daemon API: the form of the path is
// checked here, then the call reaches the service, which has the last word on the run and the
// conflict list.

private func raw(_ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void) async
    -> (Data?, Data?)
{
    await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
}

private func code(_ reply: (Data?, Data?)) -> AviaryError.Code? {
    guard let data = reply.1 else { return nil }
    return (try? XPCEnvelope.decode(AviaryError.self, from: data))?.code
}

private final class RecordingSync: MacSyncServing, @unchecked Sendable {
    let calls = Mutex<[(RunID, String)]>([])
    func takeMacVersion(run: RunID, path: String) async throws(AviaryError) {
        calls.withLock { $0.append((run, path)) }
    }
}

@Suite struct MacSyncAPITests {
    private func api(_ sync: (any MacSyncServing)? = nil) throws -> (DaemonAPI, ServeFixture) {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        var services = fixture.services
        if let sync { services.macSync = sync }
        return (DaemonAPI(services: services, state: ServeState()), fixture)
    }

    @Test func theDefaultServiceIsNotAvailable() async throws {
        let (api, fixture) = try api()
        defer { fixture.remove() }
        let body = try XPCEnvelope.encode(
            TakeMacVersionRequest(runId: FakeRuns.newID().rawValue, path: "/Users/me/a.txt"))
        #expect(code(await raw { api.takeMacVersion(request: body, reply: $0) }) == .invalidState)
    }

    @Test func aSoundRequestReachesTheService() async throws {
        let sync = RecordingSync()
        let (api, fixture) = try api(sync)
        defer { fixture.remove() }
        let id = FakeRuns.newID()
        let body = try XPCEnvelope.encode(
            TakeMacVersionRequest(runId: id.rawValue, path: "/Users/me/a.txt"))
        let reply = await raw { api.takeMacVersion(request: body, reply: $0) }
        let done = try XPCEnvelope.decodeReply(
            TakeMacVersionReply.self, payload: reply.0, error: reply.1)
        #expect(done.path == "/Users/me/a.txt")
        #expect(sync.calls.withLock { $0.map(\.1) } == ["/Users/me/a.txt"])
    }

    @Test func aBadPathOrRunNeverReachesTheService() async throws {
        let sync = RecordingSync()
        let (api, fixture) = try api(sync)
        defer { fixture.remove() }
        let id = FakeRuns.newID().rawValue
        for path in ["a.txt", "/Users/me/../x", "/Users/me/a\u{0}"] {
            let body = try XPCEnvelope.encode(TakeMacVersionRequest(runId: id, path: path))
            #expect(code(await raw { api.takeMacVersion(request: body, reply: $0) }) != nil)
        }
        let badRun = try XPCEnvelope.encode(
            TakeMacVersionRequest(runId: "no run", path: "/Users/me/a.txt"))
        #expect(code(await raw { api.takeMacVersion(request: badRun, reply: $0) }) != nil)
        let junk = Data("junk".utf8)
        #expect(code(await raw { api.takeMacVersion(request: junk, reply: $0) }) != nil)
        #expect(sync.calls.withLock { $0.isEmpty })
    }
}
