import AviaryImages
import AviaryKit
import AviaryTestSupport
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns
@testable import aviaryd

// The container calls of protocol 43 (next version plan, K5) through the daemon API: the
// request is checked here, then reaches the service. The image calls map to
// `RegistryCacheStore` (K3), in a temporary folder only.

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

private let idA = "0123456789ab"

/// Records what reaches the service; the image calls use a real store.
private final class RecordingContainers: ContainerServing, @unchecked Sendable {
    let calls = Mutex<[String]>([])
    let store: RegistryCacheStore

    init(store: RegistryCacheStore) { self.store = store }

    func containers(run: RunID) async throws(AviaryError) -> ContainersReply {
        calls.withLock { $0.append("containers") }
        return ContainersReply(runId: run.rawValue, supported: true, containers: [], listedAt: nil)
    }

    func log(run: RunID, id: String, after: Int) async throws(AviaryError) -> ContainerLogReply {
        calls.withLock { $0.append("log \(id) \(after)") }
        return ContainerLogReply(
            runId: run.rawValue, id: id, supported: true, data: Data(), next: after, missed: false)
    }

    func action(run: RunID, id: String, action: ContainerActionKind) async throws(AviaryError)
        -> ContainerActionReply
    {
        calls.withLock { $0.append("action \(id) \(action.rawValue)") }
        return ContainerActionReply(runId: run.rawValue, id: id, action: action)
    }

    func images() async throws(AviaryError) -> ContainerImagesReply {
        ContainerRequests.images(of: store)
    }

    func removeImage(repository: String, tag: String) async throws(AviaryError)
        -> ContainerImagesReply
    {
        try ContainerRequests.remove(repository: repository, tag: tag, from: store)
    }

    func clearImages() async throws(AviaryError) -> ContainerImagesReply {
        ContainerRequests.clear(store)
    }
}

/// A cache with one image, `library/python:3.12`: a manifest with one layer.
private struct Cache {
    let root: URL
    var store: RegistryCacheStore { RegistryCacheStore(root: root) }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-k5-\(UUID().uuidString)", isDirectory: true)
        for folder in ["blobs/sha256", "manifests/sha256", "tags/library/python/_tags", "tmp"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let layer = String(repeating: "1", count: 64)
        let manifest = String(repeating: "a", count: 64)
        try Data(repeating: 7, count: 100).write(
            to: root.appendingPathComponent("blobs/sha256/\(layer)"))
        let object: [String: Any] = [
            "schemaVersion": 2, "layers": [["digest": "sha256:" + layer, "size": 100]],
        ]
        try JSONSerialization.data(withJSONObject: object).write(
            to: root.appendingPathComponent("manifests/sha256/\(manifest)"))
        try ("sha256:" + manifest).write(
            to: root.appendingPathComponent("tags/library/python/_tags/3.12"), atomically: true,
            encoding: .utf8)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite struct ContainerAPITests {
    private func api(_ containers: (any ContainerServing)? = nil) throws
        -> (DaemonAPI, ServeFixture)
    {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        var services = fixture.services
        if let containers { services.containers = containers }
        return (DaemonAPI(services: services, state: ServeState()), fixture)
    }

    @Test func theDefaultServiceIsNotAvailable() async throws {
        let (api, fixture) = try api()
        defer { fixture.remove() }
        let body = try XPCEnvelope.encode(ContainersRequest(runId: FakeRuns.newID().rawValue))
        #expect(code(await raw { api.containers(request: body, reply: $0) }) == .invalidState)
        #expect(code(await raw { api.containerImages(reply: $0) }) == .invalidState)
    }

    @Test func soundRequestsReachTheService() async throws {
        let cache = try Cache()
        defer { cache.remove() }
        let service = RecordingContainers(store: cache.store)
        let (api, fixture) = try api(service)
        defer { fixture.remove() }
        let run = FakeRuns.newID().rawValue
        let list = try XPCEnvelope.encode(ContainersRequest(runId: run))
        #expect(code(await raw { api.containers(request: list, reply: $0) }) == nil)
        let log = try XPCEnvelope.encode(ContainerLogRequest(runId: run, id: idA, after: 3))
        #expect(code(await raw { api.containerLog(request: log, reply: $0) }) == nil)
        let act = try XPCEnvelope.encode(
            ContainerActionRequest(runId: run, id: idA, action: .restart))
        #expect(code(await raw { api.containerAction(request: act, reply: $0) }) == nil)
        #expect(
            service.calls.withLock { $0 }
                == ["containers", "log \(idA) 3", "action \(idA) restart"])
    }

    @Test func aBadIdRunOrPositionNeverReachesTheService() async throws {
        let cache = try Cache()
        defer { cache.remove() }
        let service = RecordingContainers(store: cache.store)
        let (api, fixture) = try api(service)
        defer { fixture.remove() }
        let run = FakeRuns.newID().rawValue
        for id in ["", "../etc", "0123456789AB", String(repeating: "a", count: 65), "abc"] {
            let log = try XPCEnvelope.encode(ContainerLogRequest(runId: run, id: id))
            #expect(code(await raw { api.containerLog(request: log, reply: $0) }) == .notFound)
            let act = try XPCEnvelope.encode(
                ContainerActionRequest(runId: run, id: id, action: .stop))
            #expect(code(await raw { api.containerAction(request: act, reply: $0) }) == .notFound)
        }
        let back = try XPCEnvelope.encode(ContainerLogRequest(runId: run, id: idA, after: -1))
        #expect(code(await raw { api.containerLog(request: back, reply: $0) }) != nil)
        let badRun = try XPCEnvelope.encode(ContainersRequest(runId: "no run"))
        #expect(code(await raw { api.containers(request: badRun, reply: $0) }) != nil)
        let junk = Data("junk".utf8)
        #expect(code(await raw { api.containerAction(request: junk, reply: $0) }) != nil)
        let huge = Data(repeating: 0x20, count: ContainerRequests.maxRequestBytes + 1)
        #expect(code(await raw { api.containers(request: huge, reply: $0) }) != nil)
        #expect(service.calls.withLock { $0.isEmpty })
    }

    @Test func theImageCallsMapToTheCache() async throws {
        let cache = try Cache()
        defer { cache.remove() }
        let (api, fixture) = try api(RecordingContainers(store: cache.store))
        defer { fixture.remove() }
        let listed = await raw { api.containerImages(reply: $0) }
        let images = try XPCEnvelope.decodeReply(
            ContainerImagesReply.self, payload: listed.0, error: listed.1)
        #expect(images.images.map { "\($0.repository):\($0.tag)" } == ["library/python:3.12"])
        #expect(images.totalBytes == cache.store.totalBytes())
        #expect(images.totalBytes > 0)

        let missing = try XPCEnvelope.encode(
            RemoveContainerImageRequest(repository: "library/alpine", tag: "3"))
        #expect(
            code(await raw { api.removeContainerImage(request: missing, reply: $0) }) == .notFound)
        let bad = try XPCEnvelope.encode(
            RemoveContainerImageRequest(repository: "../x", tag: "3"))
        #expect(code(await raw { api.removeContainerImage(request: bad, reply: $0) }) == .notFound)

        let body = try XPCEnvelope.encode(
            RemoveContainerImageRequest(repository: "library/python", tag: "3.12"))
        let removed = await raw { api.removeContainerImage(request: body, reply: $0) }
        let left = try XPCEnvelope.decodeReply(
            ContainerImagesReply.self, payload: removed.0, error: removed.1)
        #expect(left.images.isEmpty)
        #expect(cache.store.entries().isEmpty)
    }

    @Test func clearEmptiesTheCache() async throws {
        let cache = try Cache()
        defer { cache.remove() }
        let (api, fixture) = try api(RecordingContainers(store: cache.store))
        defer { fixture.remove() }
        let cleared = await raw { api.clearContainerImages(reply: $0) }
        let left = try XPCEnvelope.decodeReply(
            ContainerImagesReply.self, payload: cleared.0, error: cleared.1)
        #expect(left.images.isEmpty)
        #expect(left.totalBytes == 0)
        #expect(cache.store.totalBytes() == 0)
    }
}
