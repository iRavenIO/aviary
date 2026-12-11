import AviaryKit
import Foundation

/// What the fake daemon was asked by `takeMacVersion`, and the error it answers with when set.
struct MacSyncFake {
    var taken: [TakeMacVersionRequest] = []
    var error: AviaryError?
}

extension FakeDaemon {
    func answerTakeMacVersion(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(TakeMacVersionRequest.self, from: request)
        let failure = macSync.withLock { fake -> AviaryError? in
            fake.taken.append(decoded)
            return fake.error
        }
        if let failure {
            reply(nil, try! XPCEnvelope.encode(failure))
        } else {
            reply(
                try! XPCEnvelope.encode(
                    TakeMacVersionReply(runId: decoded.runId, path: decoded.path)), nil)
        }
    }
}
