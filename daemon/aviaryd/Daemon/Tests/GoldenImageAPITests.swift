import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviaryd

// The golden image calls of the daemon API (premium plan E, section 1.14, task E4e): every call
// checks its request again before it reaches the service. Nothing starts a VM.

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

/// Records each call that reaches it.
private final class RecordingGoldenImages: GoldenImageManaging {
    let calls = Mutex<[String]>([])
    var names: [String] { calls.withLock { $0 } }
    private func note(_ name: String) { calls.withLock { $0.append(name) } }

    func list(projectRoot: String?, agentId: String?) async throws(AviaryError)
        -> [CustomImageSummary]
    {
        note("list")
        return []
    }
    func startSession(_ request: StartImageSessionRequest) async throws(AviaryError)
        -> ImageSessionStarted
    {
        note("start")
        return ImageSessionStarted(
            sessionId: BuildID(generator: ULIDGenerator()), state: .starting)
    }
    func sessionStatus(_ id: BuildID) async throws(AviaryError) -> ImageSessionStatusReply {
        note("status")
        return ImageSessionStatusReply(state: .ready)
    }
    func openSessionShell(_ id: BuildID, rows: Int, columns: Int) async throws(AviaryError)
        -> FileHandle
    {
        note("shell")
        throw AviaryError(.notFound, message: "No session.")
    }
    func create(_ request: CreateCustomImageRequest) async throws(AviaryError)
        -> CreateCustomImageReply
    {
        note("create")
        return CreateCustomImageReply()
    }
    func cancelSession(_ id: BuildID) async throws(AviaryError) { note("cancel") }
    func renameTag(_ id: CustomImageID, to tag: CustomImageTag?) async throws(AviaryError) {
        note("rename")
    }
    func delete(_ id: CustomImageID) async throws(AviaryError) { note("delete") }
    func setChoice(_ request: SetCustomImageChoiceRequest) async throws(AviaryError) {
        note("choice")
    }
}

@Suite struct GoldenImageAPITests {
    private let build = BuildID(generator: ULIDGenerator()).rawValue
    private let image = CustomImageID(generator: ULIDGenerator()).rawValue

    private func api(_ fixture: ServeFixture, _ fake: RecordingGoldenImages) -> DaemonAPI {
        var services = fixture.services
        services.goldenImages = fake
        return DaemonAPI(services: services, state: ServeState())
    }

    private func json(_ text: String) -> Data { Data(text.utf8) }

    private func refused<T: Decodable & Sendable>(
        _ type: T.Type, _ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void
    ) async -> Bool {
        if case .failure = await ask(type, call) { return true }
        return false
    }

    /// Security negative test: requests sent past the client's checks (a relative or overlong
    /// root, a bad agent, a bad tag, New with a source, ids of the wrong kind, a bad choice, a
    /// shell size out of range) are refused before they reach the service.
    @Test func everyCallChecksItsRequestAgain() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let fake = RecordingGoldenImages()
        let api = api(fixture, fake)
        let long = "/" + String(repeating: "a", count: 1100)
        let badStarts = [
            #"{"projectRoot":"work/p","agentId":"claude-code","mode":"new"}"#,
            #"{"projectRoot":"\#(long)","agentId":"claude-code","mode":"new"}"#,
            #"{"projectRoot":"/work/p","agentId":"../x","mode":"new"}"#,
            #"{"projectRoot":"/work/p","agentId":"claude-code","mode":"new","tag":"Bad Tag"}"#,
            #"{"projectRoot":"/work/p","agentId":"claude-code","mode":"new","sourceId":"\#(image)"}"#,
            #"{"projectRoot":"/work/p","agentId":"claude-code","mode":"edit"}"#,
            #"{"projectRoot":"/work/p","agentId":"claude-code","mode":"edit","sourceId":"\#(build)"}"#,
            #"{"projectRoot":"/work/p","agentId":"claude-code","mode":"any"}"#,
        ]
        for text in badStarts {
            #expect(
                await refused(ImageSessionStarted.self) {
                    api.startImageSession(request: json(text), reply: $0)
                }, "accepted: \(text)")
        }
        #expect(
            await refused([CustomImageSummary].self) {
                api.listCustomImages(request: json(#"{"projectRoot":"rel"}"#), reply: $0)
            })
        #expect(
            await refused(ImageSessionStatusReply.self) {
                api.imageSessionStatus(sessionId: image, reply: $0)
            })
        #expect(
            await refused(ImageSessionStatusReply.self) {
                api.imageSessionStatus(sessionId: "build_../../x", reply: $0)
            })
        #expect(
            await refused(CreateCustomImageReply.self) {
                api.createCustomImage(
                    request: json(#"{"sessionId":"\#(image)","allowFoundFiles":true}"#), reply: $0)
            })
        #expect(
            await refused(CreateCustomImageReply.self) {
                api.createCustomImage(
                    request: json(#"{"sessionId":"\#(build)","tag":"-x","allowFoundFiles":true}"#),
                    reply: $0)
            })
        #expect(
            await refused(CustomImageDone.self) {
                api.cancelImageSession(sessionId: "x", reply: $0)
            })
        #expect(
            await refused(CustomImageDone.self) {
                api.renameCustomImageTag(
                    request: json(#"{"imageId":"\#(build)","newTag":"web"}"#), reply: $0)
            })
        #expect(
            await refused(CustomImageDone.self) {
                api.renameCustomImageTag(
                    request: json(#"{"imageId":"\#(image)","newTag":"Web Tag"}"#), reply: $0)
            })
        #expect(
            await refused(CustomImageDone.self) {
                api.deleteCustomImage(imageId: build, reply: $0)
            })
        #expect(
            await refused(CustomImageDone.self) {
                api.setCustomImageChoice(
                    request: json(
                        #"{"projectRoot":"/work/p","agentId":"claude-code","choice":"tag:BAD"}"#),
                    reply: $0)
            })
        #expect(
            await refused(CustomImageDone.self) {
                api.setCustomImageChoice(
                    request: json(
                        #"{"projectRoot":"rel","agentId":"claude-code","choice":"newest"}"#),
                    reply: $0)
            })
        for (rows, columns, id) in [(0, 80, build), (24, 100_000, build), (24, 80, image)] {
            let error: Data? = await withCheckedContinuation { continuation in
                api.openImageSessionShell(sessionId: id, rows: rows, columns: columns) {
                    handle, error in
                    try? handle?.close()
                    continuation.resume(returning: error)
                }
            }
            #expect(error != nil)
        }
        #expect(fake.names == [])
    }

    /// Valid requests reach the service, each once.
    @Test func validRequestsReachTheService() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let fake = RecordingGoldenImages()
        let api = api(fixture, fake)
        _ = try await ask(ImageSessionStarted.self) {
            api.startImageSession(
                request: json(
                    #"{"projectRoot":"/work/p","agentId":"claude-code","mode":"edit","sourceId":"\#(image)","tag":"web"}"#
                ),
                reply: $0)
        }.get()
        _ = try await ask([CustomImageSummary].self) {
            api.listCustomImages(request: json("{}"), reply: $0)
        }.get()
        _ = try await ask(ImageSessionStatusReply.self) {
            api.imageSessionStatus(sessionId: build, reply: $0)
        }.get()
        _ = try await ask(CreateCustomImageReply.self) {
            api.createCustomImage(
                request: json(#"{"sessionId":"\#(build)","allowFoundFiles":false}"#), reply: $0)
        }.get()
        _ = try await ask(CustomImageDone.self) {
            api.cancelImageSession(sessionId: build, reply: $0)
        }.get()
        _ = try await ask(CustomImageDone.self) {
            api.renameCustomImageTag(request: json(#"{"imageId":"\#(image)"}"#), reply: $0)
        }.get()
        _ = try await ask(CustomImageDone.self) {
            api.deleteCustomImage(imageId: image, reply: $0)
        }.get()
        _ = try await ask(CustomImageDone.self) {
            api.setCustomImageChoice(
                request: json(
                    #"{"projectRoot":"/work/p","agentId":"claude-code","choice":"tag:web"}"#),
                reply: $0)
        }.get()
        #expect(
            fake.names == [
                "start", "list", "status", "create", "cancel", "rename", "delete", "choice",
            ])
    }

    /// With no service wired, each call answers "not available".
    @Test func theDefaultServiceRefuses() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let api = DaemonAPI(services: fixture.services, state: ServeState())
        let result = await ask(CustomImageDone.self) {
            api.deleteCustomImage(imageId: image, reply: $0)
        }
        guard case .failure(let error) = result else {
            Issue.record("A delete went through with no service.")
            return
        }
        #expect(error.message.contains("not available"))
    }
}
