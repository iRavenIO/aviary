import AviaryKit
import Foundation

/// What the fake daemon answers to `accessRequests` and `answerAccessRequest`, and what it was asked.
struct AccessFake {
    /// The open requests, as the daemon would list them.
    var open: [AccessRequest] = []
    var asked: [AccessRequestsRequest] = []
    var answers: [AnswerAccessRequestRequest] = []
}

extension FakeDaemon {
    func answerAccessRequests(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(AccessRequestsRequest.self, from: request)
        let found = access.withLock { fake -> [AccessRequest] in
            fake.asked.append(decoded)
            return fake.open.filter { decoded.runId == nil || $0.runId == decoded.runId }
        }
        reply(try! XPCEnvelope.encode(found), nil)
    }

    func answerAnswerAccessRequest(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(AnswerAccessRequestRequest.self, from: request)
        let match = access.withLock { fake -> AccessRequest? in
            fake.answers.append(decoded)
            return fake.open.first { $0.runId == decoded.runId && $0.id == decoded.id }
        }
        if let match {
            reply(try! XPCEnvelope.encode(match), nil)
        } else {
            reply(
                nil,
                try! XPCEnvelope.encode(AviaryError(.notFound, message: "No such request.")))
        }
    }
}
