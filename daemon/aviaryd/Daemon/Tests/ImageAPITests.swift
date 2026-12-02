import AviaryKit
import Darwin
import Foundation
import Testing

@testable import aviaryd

// The image methods of the daemon API (M2b ruling T14). The build queue is a fake: no build
// starts, no VM boots, and nothing reads or changes the real `~/.aviary` or data folder.

/// A fake build queue. It records every call that reaches it and knows one build.
final class FakeImageBuilds: ImageBuilding {
    static let known = BuildID(generator: ULIDGenerator())

    /// The calls that reached the fake, by method name.
    let calls = Shared<[String]>([])
    /// What `readLog` returns, so a test can hand the API more than it may send.
    let logBytes: Shared<Data>

    init(logBytes: Data = Data("step 1\n".utf8)) {
        self.logBytes = Shared(logBytes)
    }

    static func summary(_ id: BuildID, state: BuildState = .running) -> BuildSummary {
        BuildSummary(
            id: id.rawValue, kind: .project, projectId: "p-1", agentId: "claude-code",
            trigger: .manual, state: state)
    }

    private func record(_ name: String) { calls.withLock { $0.append(name) } }

    private func lookUp(_ id: BuildID) throws(AviaryError) {
        guard id == Self.known else {
            throw AviaryError(.notFound, message: "No build with this id exists.")
        }
    }

    func status(_ request: ImageRequest) async throws(AviaryError) -> ImageStatusReply {
        record("status")
        return ImageStatusReply(
            projectId: "p-1", agentId: request.agentId, status: .missing,
            runAction: "start the first build and wait for it")
    }

    func buildImage(_ request: ImageRequest) async throws(AviaryError) -> BuildStartReply {
        record("buildImage")
        return BuildStartReply(build: Self.summary(Self.known), joined: false)
    }

    func buildBase(_ request: BuildBaseRequest) async throws(AviaryError) -> BuildStartReply {
        record("buildBase")
        return BuildStartReply(build: Self.summary(Self.known), joined: true)
    }

    func cancel(_ id: BuildID) async throws(AviaryError) -> BuildSummary {
        record("cancel")
        try lookUp(id)
        return Self.summary(id, state: .cancelled)
    }

    func list(_ filter: BuildListRequest) async throws(AviaryError) -> [BuildSummary] {
        record("list")
        return [Self.summary(Self.known)]
    }

    func readLog(_ id: BuildID, offset: Int, maxBytes: Int) async throws(AviaryError)
        -> BuildLogChunk
    {
        record("readLog")
        try lookUp(id)
        let bytes = logBytes.withLock { $0 }
        // A wrong next offset and `ended`, so the test sees the API correct both.
        return BuildLogChunk(buildId: "build_other", bytes: bytes, nextOffset: 3, ended: true)
    }
}

/// Calls one API method in process and waits for its reply.
private func ask<T: Decodable & Sendable>(
    _ type: T.Type, _ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void
) async -> Result<T, AviaryError> {
    let data: (Data?, Data?) = await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
    do {
        return .success(try XPCEnvelope.decodeReply(T.self, payload: data.0, error: data.1))
    } catch let error as AviaryError {
        return .failure(error)
    } catch {
        return .failure(AviaryError(.internal, message: "\(error)"))
    }
}

private func code<T>(_ result: Result<T, AviaryError>) -> AviaryError.Code? {
    if case .failure(let error) = result { return error.code }
    return nil
}

@Suite struct ImageAPITests {
    private func api(_ images: FakeImageBuilds, fixture: ServeFixture) -> DaemonAPI {
        var services = fixture.services
        services.images = images
        return DaemonAPI(services: services, state: ServeState())
    }

    private func encode<T: Encodable>(_ value: T) -> Data { try! XPCEnvelope.encode(value) }

    private let root = "/tmp/aviary-t12"

    @Test func aGoodRequestReachesTheQueueAndComesBack() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let images = FakeImageBuilds()
        let api = api(images, fixture: fixture)
        let request = encode(ImageRequest(projectRoot: root, agentId: "claude-code"))

        let status = await ask(ImageStatusReply.self) {
            api.imageStatus(request: request, reply: $0)
        }
        #expect(try status.get().status == .missing)
        let started = await ask(BuildStartReply.self) {
            api.buildImage(request: request, reply: $0)
        }
        #expect(try started.get().build?.id == FakeImageBuilds.known.rawValue)
        let base = await ask(BuildStartReply.self) {
            api.buildBase(request: encode(BuildBaseRequest(agentId: "claude-code")), reply: $0)
        }
        #expect(try base.get().joined)
        let list = await ask([BuildSummary].self) { api.listBuilds(filter: Data(), reply: $0) }
        #expect(try list.get().count == 1)
        let cancelled = await ask(BuildSummary.self) {
            api.cancelBuild(buildId: FakeImageBuilds.known.rawValue, reply: $0)
        }
        #expect(try cancelled.get().state == .cancelled)
        #expect(
            images.calls.withLock { $0 }
                == ["status", "buildImage", "buildBase", "list", "cancel"])
    }

    /// Security negative test: every new request with a field too long, empty, or not of the
    /// daemon's form is refused before it reaches the build queue.
    @Test func everyNewRequestRefusesABadField() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let images = FakeImageBuilds()
        let api = api(images, fixture: fixture)
        let long = String(repeating: "a", count: DaemonAPI.Limit.nameBytes + 1)
        let longPath = "/" + String(repeating: "a", count: DaemonAPI.Limit.pathBytes)

        let badImageRequests: [Data] = [
            encode(ImageRequest(projectRoot: root, agentId: "")),
            encode(ImageRequest(projectRoot: root, agentId: long)),
            encode(ImageRequest(projectRoot: root, agentId: "claude\u{1B}[31m")),
            encode(ImageRequest(projectRoot: "", agentId: "claude-code")),
            encode(ImageRequest(projectRoot: "relative/path", agentId: "claude-code")),
            encode(ImageRequest(projectRoot: "/a\0b", agentId: "claude-code")),
            encode(ImageRequest(projectRoot: longPath, agentId: "claude-code")),
            Data("not json {{{".utf8),
            Data("{\"agentId\": 7}".utf8),
            Data(repeating: 0x20, count: DaemonAPI.Limit.requestBytes + 1),
        ]
        for data in badImageRequests {
            let status = await ask(ImageStatusReply.self) {
                api.imageStatus(request: data, reply: $0)
            }
            #expect(code(status) != nil)
            let build = await ask(BuildStartReply.self) { api.buildImage(request: data, reply: $0) }
            #expect(code(build) != nil)
        }

        let badBaseRequests: [Data] = [
            encode(BuildBaseRequest(agentId: "")),
            encode(BuildBaseRequest(agentId: long)),
            encode(BuildBaseRequest(agentId: "claude-code", baseDefinition: "")),
            encode(BuildBaseRequest(agentId: "claude-code", baseDefinition: long)),
            encode(BuildBaseRequest(agentId: "claude-code", baseDefinition: "a\nb")),
            Data(repeating: 0x20, count: DaemonAPI.Limit.requestBytes + 1),
        ]
        for data in badBaseRequests {
            let base = await ask(BuildStartReply.self) { api.buildBase(request: data, reply: $0) }
            #expect(code(base) != nil)
        }

        let badFilters: [Data] = [
            encode(BuildListRequest(limit: 0)),
            encode(BuildListRequest(limit: DaemonAPI.Limit.page + 1)),
            encode(BuildListRequest(offset: -1)),
            encode(BuildListRequest(projectRoot: "relative")),
            encode(BuildListRequest(projectRoot: longPath)),
            encode(BuildListRequest(agentId: "")),
            encode(BuildListRequest(agentId: long)),
            Data(repeating: 0x20, count: DaemonAPI.Limit.requestBytes + 1),
        ]
        for data in badFilters {
            let list = await ask([BuildSummary].self) { api.listBuilds(filter: data, reply: $0) }
            #expect(code(list) == .invalidState)
        }

        // Build ids not of the daemon's form: empty, too long, another kind of id, a path.
        let badIds = [
            "", long, "build_" + String(repeating: "Z", count: 200), "../../etc/passwd",
            RunID(generator: ULIDGenerator()).rawValue, "build_not-a-ulid",
            "build_01JDQ0000000000000000000A\u{1B}",
        ]
        for text in badIds {
            let cancel = await ask(BuildSummary.self) { api.cancelBuild(buildId: text, reply: $0) }
            #expect(code(cancel) == .notFound)
            let read = await ask(BuildLogChunk.self) {
                api.readBuildLog(buildId: text, offset: 0, reply: $0)
            }
            #expect(code(read) == .notFound)
            // The reply never echoes the client's text.
            if case .failure(let error) = read, !text.isEmpty {
                #expect(!error.message.contains(text))
            }
        }

        #expect(images.calls.withLock { $0 }.isEmpty)
    }

    @Test func anUnknownBuildIdIsNotFound() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let images = FakeImageBuilds()
        let api = api(images, fixture: fixture)
        let unknown = BuildID(generator: ULIDGenerator()).rawValue
        let cancel = await ask(BuildSummary.self) { api.cancelBuild(buildId: unknown, reply: $0) }
        #expect(code(cancel) == .notFound)
        let read = await ask(BuildLogChunk.self) {
            api.readBuildLog(buildId: unknown, offset: 0, reply: $0)
        }
        #expect(code(read) == .notFound)
    }

    /// Security negative test: the API never sends more than 64 KiB, whatever the queue gives
    /// it, and refuses a negative or out-of-range offset before the queue sees it.
    @Test func readBuildLogIsBoundedAndRefusesANegativeOffset() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let images = FakeImageBuilds(logBytes: Data(repeating: 0x41, count: 1 << 20))
        let api = api(images, fixture: fixture)
        let id = FakeImageBuilds.known.rawValue

        let read = await ask(BuildLogChunk.self) {
            api.readBuildLog(buildId: id, offset: 100, reply: $0)
        }
        let chunk = try read.get()
        #expect(chunk.bytes.count == BuildLogChunk.maxBytes)
        #expect(chunk.bytes.count == 64 * 1024)
        #expect(chunk.nextOffset == 100 + BuildLogChunk.maxBytes)
        #expect(!chunk.ended)
        #expect(chunk.buildId == id)

        // A short piece keeps `ended` and gets its next offset from its own length.
        images.logBytes.withLock { $0 = Data("done\n".utf8) }
        let last = try await ask(BuildLogChunk.self) {
            api.readBuildLog(buildId: id, offset: 7, reply: $0)
        }.get()
        #expect(last.nextOffset == 12)
        #expect(last.ended)

        let calls = images.calls.withLock { $0.count }
        for offset in [-1, Int.min, DaemonAPI.Limit.logOffset + 1, Int.max] {
            let refused = await ask(BuildLogChunk.self) {
                api.readBuildLog(buildId: id, offset: offset, reply: $0)
            }
            #expect(code(refused) == .invalidState)
        }
        #expect(images.calls.withLock { $0.count } == calls)
    }

    @Test func aBuildIsRefusedWhileTheDaemonStops() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let images = FakeImageBuilds()
        var services = fixture.services
        services.images = images
        let state = ServeState()
        state.beginStop()
        let api = DaemonAPI(services: services, state: state)
        let request = encode(ImageRequest(projectRoot: root, agentId: "claude-code"))
        let build = await ask(BuildStartReply.self) { api.buildImage(request: request, reply: $0) }
        #expect(code(build) == AviaryError.daemonStopping.code)
        let base = await ask(BuildStartReply.self) {
            api.buildBase(request: encode(BuildBaseRequest(agentId: "claude-code")), reply: $0)
        }
        #expect(code(base) == AviaryError.daemonStopping.code)
        #expect(images.calls.withLock { $0 }.isEmpty)
    }

    @Test func theDefaultServicesSayNotAvailable() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = DaemonAPI(services: fixture.services, state: ServeState())
        let list = await ask([BuildSummary].self) { api.listBuilds(filter: Data(), reply: $0) }
        #expect(code(list) == .invalidState)
    }

    // MARK: Over XPC

    private func serve(
        _ fixture: ServeFixture, images: FakeImageBuilds, policy: PeerPolicy
    ) async throws -> RunningServe {
        var services = fixture.services
        services.images = images
        let ready = Shared<DaemonListener?>(nil)
        let made = services
        let environment = ServeEnvironment(
            makeServices: { _ in made }, policy: { policy }, target: { _ in .anonymous },
            ready: { listener in ready.withLock { $0 = listener } })
        let runner = fixture.runner(environment)
        let arguments = fixture.arguments
        let task = Task { await runner.run(arguments) }
        for _ in 0..<500 {
            if let listener = ready.withLock({ $0 }) {
                return RunningServe(task: task, listener: listener)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        task.cancel()
        throw AviaryError(.internal, message: "serve did not open its listener")
    }

    @Test func theImageMethodsAnswerOverXPC() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let images = FakeImageBuilds()
        let serving = try await serve(fixture, images: images, policy: .debug())
        let client = serving.connection()
        let chunk = try await client.readBuildLog(FakeImageBuilds.known.rawValue, offset: 0)
        #expect(chunk.bytes == Data("step 1\n".utf8))
        let started = try await client.buildImage(
            ImageRequest(projectRoot: root, agentId: "claude-code"))
        #expect(started.build?.state == .running)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// Security negative test: the peer check of R4 applies to the new methods. A peer the
    /// policy refuses gets no answer, and nothing reaches the build queue.
    @Test func aPeerThePolicyRefusesReachesNoImageMethod() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let images = FakeImageBuilds()
        let serving = try await serve(
            fixture, images: images, policy: .sameUser(uid: geteuid() &+ 1))
        let client = serving.connection()
        let request = ImageRequest(projectRoot: root, agentId: "claude-code")
        let id = FakeImageBuilds.known.rawValue
        await #expect(throws: (any Error).self) { _ = try await client.imageStatus(request) }
        await #expect(throws: (any Error).self) { _ = try await client.buildImage(request) }
        await #expect(throws: (any Error).self) {
            _ = try await client.buildBase(BuildBaseRequest(agentId: "claude-code"))
        }
        await #expect(throws: (any Error).self) { _ = try await client.cancelBuild(id) }
        await #expect(throws: (any Error).self) { _ = try await client.listBuilds() }
        await #expect(throws: (any Error).self) { _ = try await client.readBuildLog(id, offset: 0) }
        #expect(images.calls.withLock { $0 }.isEmpty)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }
}
