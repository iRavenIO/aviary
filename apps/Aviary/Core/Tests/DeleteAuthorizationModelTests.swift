import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// An authoriser for tests: answers with `result` and counts the asks. Never shows a dialog.
final class FakeDeleteAuthorizer: DeleteAuthorizing, @unchecked Sendable {
    static let form = Data(repeating: 0x3C, count: 32)

    enum Answer { case grant, cancel, fail }

    private let lock = NSLock()
    private let answer: Answer
    private var _asks = 0
    private var _closed = 0

    init(_ answer: Answer = .grant) { self.answer = answer }

    var asks: Int { lock.withLock { _asks } }
    var closed: Int { lock.withLock { _closed } }

    func authorize() async -> DeleteAuthorizationResult {
        lock.withLock { _asks += 1 }
        switch answer {
        case .grant:
            return .granted(
                DeleteAuthorizationGrant(
                    form: Self.form, release: { [self] in lock.withLock { _closed += 1 } }))
        case .cancel: return .cancelled
        case .fail: return .failed("The administrator's name and password were not accepted.")
        }
    }
}

/// The app asks for an administrator's authorisation before a delete and sends its
/// external form; Cancel sends nothing and shows no error.
@MainActor
@Suite struct DeleteAuthorizationModelTests {
    private func model(_ client: FakeClient, _ authorizer: FakeDeleteAuthorizer) async -> AppModel {
        client.runs = [
            run("r3", .completed, started: 30), run("r2", .failed, started: 20),
            run("r1", .completed, started: 10),
        ]
        let model = makeModel(FakeSupervisor(), client, authorizer: authorizer)
        await model.start()
        return model
    }

    /// Security negative test: Cancel sends no delete, shows no error and keeps the run.
    @Test func cancelSendsNothingAndShowsNoError() async {
        let client = FakeClient()
        let authorizer = FakeDeleteAuthorizer(.cancel)
        let model = await model(client, authorizer)
        #expect(!(await model.delete(run: "r2")))
        #expect(client.deleted.isEmpty)
        #expect(client.deleteForms.isEmpty)
        #expect(model.actionError == nil)
        #expect(model.runs.contains { $0.id == "r2" })
    }

    /// Security negative test: a refused authorisation sends no delete and says why.
    @Test func aRefusedAuthorisationSendsNothing() async {
        let client = FakeClient()
        let model = await model(client, FakeDeleteAuthorizer(.fail))
        #expect(!(await model.delete(run: "r2")))
        #expect(client.deleteForms.isEmpty)
        #expect(model.actionError?.contains("administrator") == true)
    }

    /// A model built without an authoriser never deletes and never shows a dialog.
    @Test func theDefaultAuthoriserRefuses() async {
        let result = await UnavailableDeleteAuthorizer().authorize()
        guard case .failed = result else {
            Issue.record("the default authoriser must refuse")
            return
        }
    }

    /// One dialog for a whole chain; every delete carries its form; the reference is freed
    /// once the deletes end.
    @Test func oneAuthorisationCoversTheChainAndIsFreed() async {
        let client = FakeClient()
        let authorizer = FakeDeleteAuthorizer()
        let model = await model(client, authorizer)
        #expect(await model.delete(run: "r3", chainIDs: ["r3", "r2", "r1"]))
        #expect(authorizer.asks == 1)
        #expect(client.deleted == ["r3", "r2", "r1"])
        #expect(client.deleteForms == Array(repeating: FakeDeleteAuthorizer.form, count: 3))
        #expect(authorizer.closed == 1)
    }

    /// An active run is refused before the dialog: no password is asked for nothing.
    @Test func anActiveRunIsRefusedBeforeTheDialog() async {
        let client = FakeClient()
        client.runs = [run("live", .running, started: 40)]
        let authorizer = FakeDeleteAuthorizer()
        let model = makeModel(FakeSupervisor(), client, authorizer: authorizer)
        await model.start()
        #expect(!(await model.delete(run: "live")))
        #expect(authorizer.asks == 0)
    }

    /// The grant frees its reference once, however often it is closed.
    @Test func aGrantIsFreedOnce() {
        var count = 0
        let grant = DeleteAuthorizationGrant(form: Data(count: 32), release: { count += 1 })
        grant.close()
        grant.close()
        #expect(count == 1)
    }
}
