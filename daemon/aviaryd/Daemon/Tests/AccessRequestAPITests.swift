import AviaryKit
import AviaryTestSupport
import Foundation
import Testing

@testable import AviaryRuns
@testable import aviaryd

// `accessRequests` and `answerAccessRequest` (next version plan, C4) through the daemon API: the
// default book is empty, and a bad request is refused before it reaches the book.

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

/// A book with one open request, to prove an answer reaches it.
private struct OneRequest: AccessRequestServing {
    let request: AccessRequest
    func open(run: RunID?) async -> [AccessRequest] {
        run == nil || run?.rawValue == request.runId ? [request] : []
    }
    func answer(run: RunID, id: String, answer: AccessAnswer) async throws(AviaryError)
        -> AccessRequest?
    {
        run.rawValue == request.runId && id == request.id ? request : nil
    }
}

@Suite struct AccessRequestAPITests {
    private func api(_ book: (any AccessRequestServing)? = nil) throws -> (
        DaemonAPI, ServeFixture
    ) {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        var services = fixture.services
        if let book { services.accessRequests = book }
        return (DaemonAPI(services: services, state: ServeState()), fixture)
    }

    @Test func theDefaultBookHasNothingOpenAndNothingToAnswer() async throws {
        let (api, fixture) = try api()
        defer { fixture.remove() }
        let list = try XPCEnvelope.encode(AccessRequestsRequest())
        let listed = await raw { api.accessRequests(request: list, reply: $0) }
        let requests = try XPCEnvelope.decodeReply(
            [AccessRequest].self, payload: listed.0, error: listed.1)
        #expect(requests.isEmpty)

        let id = FakeRuns.newID().rawValue
        let answer = try XPCEnvelope.encode(
            AnswerAccessRequestRequest(runId: id, id: "x", answer: .deny))
        #expect(
            code(await raw { api.answerAccessRequest(request: answer, reply: $0) }) == .notFound)
    }

    @Test func aBadRequestIsRefused() async throws {
        let (api, fixture) = try api(
            OneRequest(
                request: AccessRequest(
                    id: "r1", runId: "x", kind: .host, target: "a.example", source: .agent,
                    raisedAt: 1)))
        defer { fixture.remove() }
        let junk = Data("not json".utf8)
        #expect(code(await raw { api.accessRequests(request: junk, reply: $0) }) != nil)
        #expect(code(await raw { api.answerAccessRequest(request: junk, reply: $0) }) != nil)

        let longId = String(repeating: "a", count: 200)
        let id = FakeRuns.newID().rawValue
        for body in [
            AnswerAccessRequestRequest(runId: id, id: longId, answer: .once),
            AnswerAccessRequestRequest(runId: id, id: "", answer: .once),
            AnswerAccessRequestRequest(runId: longId, id: "r1", answer: .once),
        ] {
            let data = try XPCEnvelope.encode(body)
            #expect(
                code(await raw { api.answerAccessRequest(request: data, reply: $0) }) == .notFound)
        }
        let tooLong = try XPCEnvelope.encode(AccessRequestsRequest(runId: longId))
        #expect(code(await raw { api.accessRequests(request: tooLong, reply: $0) }) == .notFound)
        let huge = Data(repeating: 0x20, count: (1 << 20) + 1)
        #expect(code(await raw { api.accessRequests(request: huge, reply: $0) }) != nil)
    }

    @Test func anAnswerReachesTheBook() async throws {
        let id = FakeRuns.newID().rawValue
        let sample = AccessRequest(
            id: "r1", runId: id, kind: .host, target: "a.example", source: .gateway, raisedAt: 1)
        let (api, fixture) = try api(OneRequest(request: sample))
        defer { fixture.remove() }
        let body = try XPCEnvelope.encode(
            AnswerAccessRequestRequest(runId: id, id: "r1", answer: .session))
        let reply = await raw { api.answerAccessRequest(request: body, reply: $0) }
        #expect(
            try XPCEnvelope.decodeReply(AccessRequest.self, payload: reply.0, error: reply.1)
                == sample)
        let other = try XPCEnvelope.encode(
            AnswerAccessRequestRequest(runId: id, id: "nope", answer: .session))
        #expect(code(await raw { api.answerAccessRequest(request: other, reply: $0) }) == .notFound)
    }
}
