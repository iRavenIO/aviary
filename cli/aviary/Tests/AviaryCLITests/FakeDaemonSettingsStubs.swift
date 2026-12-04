import AviaryKit
import Foundation

/// What the fake daemon answers to `runSettings` and `setProjectSetting`, and what it was asked.
struct SettingsFake {
    /// The rows of each run id. A run id that is not here is unknown (`notFound`).
    var rows: [String: [RunSettingRow]] = [:]
    /// The error every save answers with, when set.
    var saveError: AviaryError?
    var asked: [RunSettingsRequest] = []
    var saved: [SetProjectSettingRequest] = []
}

extension FakeDaemon {
    func answerRunSettings(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(RunSettingsRequest.self, from: request)
        let found = settings.withLock { fake -> [RunSettingRow]? in
            fake.asked.append(decoded)
            return fake.rows[decoded.runId]
        }
        if let found {
            reply(try! XPCEnvelope.encode(RunSettingsReply(runId: decoded.runId, rows: found)), nil)
        } else {
            reply(nil, try! XPCEnvelope.encode(AviaryError(.notFound, message: "No such run.")))
        }
    }

    func answerSetProjectSetting(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(SetProjectSettingRequest.self, from: request)
        let error = settings.withLock { fake -> AviaryError? in
            fake.saved.append(decoded)
            return fake.saveError
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        let answer = SetProjectSettingReply(
            runId: decoded.runId, key: decoded.key, value: decoded.value, values: decoded.values)
        reply(try! XPCEnvelope.encode(answer), nil)
    }
}
