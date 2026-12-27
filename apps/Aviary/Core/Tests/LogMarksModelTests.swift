import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryAppCore

/// The way on from an older log: the person first, then the administrator, and
/// what is sent is what was shown.
@MainActor
@Suite struct LogMarksModelTests {
    private final class Client: LogMarksClient {
        let sent = Mutex<[AcceptRestoreRequest]>([])
        static let refused = [
            LogMarkRefusal(runId: nil, markHead: "a", markSeq: 57, newHead: "b", newSeq: 50),
            LogMarkRefusal(runId: "run_x", markHead: "c", markSeq: 4, newHead: "d", newSeq: 4),
        ]

        func logMarks() async throws -> LogMarksReply {
            LogMarksReply(state: .refused, reason: "older", refused: Self.refused)
        }

        func acceptRestore(_ request: AcceptRestoreRequest) async throws -> LogMarksReply {
            sent.withLock { $0.append(request) }
            return LogMarksReply(state: .held)
        }
    }

    @Test func cancelAndARefusalSendNothing() async throws {
        for answer in [FakeDeleteAuthorizer.Answer.cancel, .fail] {
            let client = Client()
            let model = LogMarksModel(client: client, authorizer: FakeDeleteAuthorizer(answer))
            await model.refresh()
            #expect(model.needsPerson)
            await model.accept(Client.refused)
            #expect(client.sent.withLock { $0.isEmpty })
            #expect(model.needsPerson)
        }
    }

    @Test func whatWasShownIsSentWithTheAuthorisation() async throws {
        let client = Client()
        let authorizer = FakeDeleteAuthorizer()
        let model = LogMarksModel(client: client, authorizer: authorizer)
        await model.refresh()
        #expect(model.statusText.contains("not sealed"))
        await model.accept(Client.refused)
        #expect(
            client.sent.withLock { $0 } == [
                AcceptRestoreRequest(
                    shown: Client.refused, authorization: FakeDeleteAuthorizer.form)
            ])
        #expect(!model.needsPerson && authorizer.asks == 1 && authorizer.closed == 1)
    }

    @Test func oneLostRecordIsOneRecord() {
        let text = LogMarksModel.confirmMessage([
            LogMarkRefusal(runId: nil, markHead: "a", markSeq: 51, newHead: "b", newSeq: 50)
        ])
        #expect(text.contains("Installation log: the record 51 is lost."))
    }

    @Test func theWindowSaysWhatIsLost() {
        let text = LogMarksModel.confirmMessage(Client.refused)
        #expect(text.contains("Installation log: the records 51 to 57 are lost."))
        #expect(text.contains("Run run_x: the records up to number 4 are not the ones"))
    }
}
