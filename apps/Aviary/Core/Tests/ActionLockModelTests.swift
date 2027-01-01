import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct ActionLockModelTests {
    private final class Client: ActionLockClient, @unchecked Sendable {
        private let guarded = NSLock()
        private var state: ActionLockState
        private var list: [ActionLockRequest] = []
        var requests: [ActionLockRequest] { guarded.withLock { list } }

        init(_ state: ActionLockState) { self.state = state }

        func actionLock(_ request: ActionLockRequest) async throws -> ActionLockState {
            guarded.withLock {
                if request.action != .state { list.append(request) }
                switch request.action {
                case .state: break
                case .unlock: state.secondsLeft = state.minutes * 60
                case .lock: state.secondsLeft = 0
                case .setMinutes: state.minutes = request.minutes ?? -1
                }
                return state
            }
        }
    }

    private nonisolated static let start = Date(timeIntervalSince1970: 1_000_000)

    private func make(
        _ state: ActionLockState, _ authorizer: FakeDeleteAuthorizer = FakeDeleteAuthorizer()
    ) async -> (ActionLockModel, Client) {
        let client = Client(state)
        let model = ActionLockModel(client: client, authorizer: authorizer, now: { Self.start })
        await model.refresh()
        return (model, client)
    }

    @Test func aClickOpensItWithThePasswordAndTheNextOneClosesIt() async {
        let authorizer = FakeDeleteAuthorizer()
        let (model, client) = await make(ActionLockState(secondsLeft: 0, minutes: 5), authorizer)
        #expect(!model.isOpen && model.timeLeft(at: Self.start) == nil)
        await model.toggle()
        #expect(model.timeLeft(at: Self.start) == "5:00")
        #expect(model.timeLeft(at: Self.start.addingTimeInterval(51)) == "4:09")
        await model.toggle()
        #expect(!model.isOpen)
        #expect(
            client.requests == [
                ActionLockRequest(.unlock, authorization: FakeDeleteAuthorizer.form),
                ActionLockRequest(.lock),
            ])
    }

    @Test func cancelLeavesItClosedAndSendsNothing() async {
        let (model, client) = await make(
            ActionLockState(secondsLeft: 0, minutes: 5), FakeDeleteAuthorizer(.cancel))
        await model.toggle()
        #expect(!model.isOpen && model.error == nil && client.requests.isEmpty)
    }

    @Test(arguments: [(0, true), (14, true), (15, false), (200, false)])
    func anActionAsksOnlyWhenTheLockDoesNotHoldLongEnough(_ seconds: Int, _ asks: Bool) async {
        let (model, _) = await make(ActionLockState(secondsLeft: seconds, minutes: 5))
        guard case .granted(let grant) = await model.authorize() else {
            Issue.record("no leave")
            return
        }
        #expect((grant.form != nil) == asks)
        grant.close()
    }

    @Test func onlyALongerTimeAsksForThePassword() async {
        let (model, client) = await make(ActionLockState(secondsLeft: 0, minutes: 5))
        await model.setMinutes(1)
        await model.setMinutes(15)
        #expect(
            client.requests == [
                ActionLockRequest(.setMinutes, minutes: 1),
                ActionLockRequest(
                    .setMinutes, minutes: 15, authorization: FakeDeleteAuthorizer.form),
            ])
    }

    @Test func thePolicyCutsWhatIsOffered() async {
        let (free, _) = await make(ActionLockState(secondsLeft: 0, minutes: 7))
        #expect(free.offered == [0, 1, 5, 7, 15, 60])
        let (cut, _) = await make(ActionLockState(secondsLeft: 0, minutes: 2, maximum: 2))
        #expect(cut.offered == [0, 1, 2])
    }
}
