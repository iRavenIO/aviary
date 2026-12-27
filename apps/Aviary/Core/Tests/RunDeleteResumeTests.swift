import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Delete and Resume in the app's model.
@MainActor
@Suite struct RunDeleteResumeTests {
    private func model(_ client: FakeClient) async -> AppModel {
        client.runs = [
            run("r3", .completed, started: 30), run("r2", .failed, started: 20),
            run("r1", .completed, started: 10), run("live", .running, started: 40),
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        return model
    }

    @Test func deleteRemovesTheRunAndMovesTheSelectionToTheNext() async {
        let client = FakeClient()
        let model = await model(client)
        #expect(model.visibleRuns.map(\.id) == ["live", "r3", "r2", "r1"])
        model.selectedRunID = "r2"
        #expect(await model.delete(run: "r2"))
        #expect(client.deleted == ["r2"])
        #expect(!model.runs.contains { $0.id == "r2" })
        #expect(model.selectedRunID == "r1")
        #expect(model.actionError == nil)
        await model.shutdown()
    }

    @Test func deleteOfTheLastRowSelectsTheOneBefore() async {
        let client = FakeClient()
        let model = await model(client)
        model.selectedRunID = "r1"
        #expect(await model.delete(run: "r1"))
        #expect(model.selectedRunID == "r2")
        await model.shutdown()
    }

    @Test func deleteOfAnotherRunKeepsTheSelection() async {
        let client = FakeClient()
        let model = await model(client)
        model.selectedRunID = "r3"
        #expect(await model.delete(run: "r1"))
        #expect(model.selectedRunID == "r3")
        await model.shutdown()
    }

    @Test func deleteRefusalShowsTheDaemonsMessageAndKeepsTheRun() async {
        let client = FakeClient()
        let model = await model(client)
        model.selectedRunID = "r2"
        let text = "The run r2 cannot be deleted: an apply was interrupted."
        client.refusal = AviaryError(.invalidState, message: text)
        #expect(!(await model.delete(run: "r2")))
        #expect(model.actionError == text)
        #expect(model.runs.contains { $0.id == "r2" })
        #expect(model.selectedRunID == "r2")
        await model.shutdown()
    }

    @Test func deleteOfALiveRunIsNotSent() async {
        let client = FakeClient()
        let model = await model(client)
        #expect(!(await model.delete(run: "live")))
        #expect(client.deleted.isEmpty)
        #expect(model.actionError == "Only an ended run can be deleted. Stop it first.")
        await model.shutdown()
    }

    private func chainClient(live: Bool = false) -> FakeClient {
        let client = FakeClient()
        var a = run("a", .interrupted, started: 10)
        a.resumeOf = nil
        var b = run("b", .interrupted, started: 20)
        b.resumeOf = "a"
        var c = run("c", live ? .running : .completed, started: 30)
        c.resumeOf = "b"
        client.runs = [a, b, c, run("other", .completed, started: 5)]
        return client
    }

    @Test func deleteOfAChainDeletesEveryRunNewestFirst() async {
        let client = chainClient()
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        model.selectedRunID = "c"
        #expect(await model.delete(run: "c"))
        #expect(client.deleted == ["c", "b", "a"])
        #expect(model.runs.map(\.id) == ["other"])
        #expect(model.selectedRunID == "other")
        #expect(model.actionError == nil)
        await model.shutdown()
    }

    @Test func deleteOfAChainWithALiveRunDeletesNothing() async {
        let client = chainClient(live: true)
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(!(await model.delete(run: "c")))
        #expect(client.deleted.isEmpty)
        #expect(model.actionError == "Only an ended run can be deleted. Stop it first.")
        await model.shutdown()
    }

    @Test func deleteOfAChainStopsAtTheFirstRefusalAndKeepsWhatIsGone() async {
        let client = chainClient()
        let text = "The run b cannot be deleted: an apply was interrupted."
        client.refuseDelete = ["b": AviaryError(.invalidState, message: text)]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(!(await model.delete(run: "c")))
        #expect(client.deleted == ["c"])
        #expect(model.actionError == text)
        #expect(Set(model.runs.map(\.id)) == ["a", "b", "other"])
        await model.shutdown()
    }

    @Test func partialChainDeleteMovesTheSelectionOffADeletedRun() async {
        let client = chainClient()
        client.refuseDelete = ["b": AviaryError(.invalidState, message: "refused")]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        model.selectedRunID = "c"
        #expect(!(await model.delete(run: "c")))
        #expect(model.selectedRunID == "b")
        #expect(model.runs.contains { $0.id == model.selectedRunID })
        await model.shutdown()
    }

    @Test func confirmedChainIsDeletedNotOneComputedAfterTheDialog() async {
        let client = chainClient()
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        // The dialog counted c, b, a; a run that joined the chain later is not in the list.
        var d = run("d", .completed, started: 40)
        d.resumeOf = "c"
        client.runs = client.runs + [d]
        await model.refresh()
        #expect(await model.delete(run: "d", chainIDs: ["c", "b", "a"]))
        #expect(client.deleted == ["c", "b", "a"])
        #expect(model.runs.map(\.id).contains("d"))
        await model.shutdown()
    }

    @Test func chainTitleNamesTheCountAndOneRunKeepsTheOldText() {
        #expect(
            AppModel.deleteTitle("Fix", runs: 3) == "Delete \u{201C}Fix\u{201D} and its 3 runs?")
        #expect(AppModel.deleteTitle("Fix", runs: 1) == "Delete \u{201C}Fix\u{201D}?")
    }

    @Test func resumeOpensTheNewRun() async {
        let client = FakeClient()
        let model = await model(client)
        model.selectedRunID = "r3"
        let newID = await model.resume(run: "r3")
        #expect(newID == "r3-resumed")
        #expect(client.resumed == ["r3"])
        #expect(model.selectedRunID == "r3-resumed")
        #expect(model.selectedRun?.state == .running)
        #expect(model.actionError == nil)
        await model.shutdown()
    }

    @Test func resumeRefusalShowsTheDaemonsMessage() async {
        let client = FakeClient()
        let model = await model(client)
        model.selectedRunID = "r3"
        let text = "The run r3 cannot be resumed: its changes are not decided yet."
        client.refusal = AviaryError(.invalidState, message: text)
        #expect(await model.resume(run: "r3") == nil)
        #expect(model.actionError == text)
        #expect(model.selectedRunID == "r3")
        await model.shutdown()
    }

    @Test func resumeOfALiveRunOpensItAndIsNotSent() async {
        let client = FakeClient()
        let model = await model(client)
        #expect(await model.resume(run: "live") == "live")
        #expect(client.resumed.isEmpty)
        #expect(model.selectedRunID == "live")
        #expect(model.actionError == nil)
        await model.shutdown()
    }

    /// Play on an ended run of a chain whose newer run is
    /// live opens the live run; no second run starts.
    @Test func resumeOfAnEndedRunOfAChainWithALiveRunOpensTheLiveRun() async {
        let client = FakeClient()
        var a = run("a", .interrupted, started: 10)
        a.resumeOf = nil
        var b = run("b", .failed, started: 20)
        b.resumeOf = "a"
        var c = run("c", .paused, started: 30)
        c.resumeOf = "b"
        client.runs = [a, b, c]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        for id in ["a", "b"] {
            model.selectedRunID = id
            #expect(await model.resume(run: id) == "c")
            #expect(model.selectedRunID == "c")
        }
        #expect(client.resumed.isEmpty)
        #expect(model.actionError == nil)
        await model.shutdown()
    }

    @Test func confirmationNamesTheRunAndWarns() {
        #expect(AppModel.deleteTitle("Fix the parser") == "Delete \u{201C}Fix the parser\u{201D}?")
        #expect(AppModel.deleteConfirmation.contains("cannot be undone"))
        #expect(AppModel.deleteConfirmation.contains("not applied or discarded are lost"))
        // The password is named plainly as a deliberate step, not a barrier.
        #expect(AppModel.deleteConfirmation.contains("administrator's name and password"))
        #expect(
            AppModel.deleteConfirmation.contains("does not protect the run from other software"))
    }

    @Test func playResumesOnlyAnEndedRun() {
        #expect(TerminalToolbar.playResumes(.completed))
        #expect(TerminalToolbar.playResumes(.interrupted))
        #expect(!TerminalToolbar.playResumes(.running))
        #expect(TerminalToolbar.playLabel(.failed) == "Resume the run")
        #expect(TerminalToolbar.playLabel(.running) == "Attach to the run")
    }

    static func summary(_ state: RunState, refusal: String?) -> RunSummary {
        RunSummary(
            id: "run_1", projectId: "p", agentId: "codex", state: state, cwd: "/w",
            profile: "strict", resumeRefusal: refusal)
    }

    /// A resume the daemon said it would refuse is not offered, and
    /// Play's help says why in plain words.
    @Test func aRefusedResumeDisablesPlayWithItsReason() {
        let refused = Self.summary(
            .failed,
            refusal: "The run run_1 cannot be resumed: no agent state of this project is saved.")
        #expect(TerminalToolbar.resumeRefused(refused))
        #expect(
            TerminalToolbar.playHelp(refused)
                == "Cannot resume: no agent state of this project is saved. Start a new run.")
        // A reason that already names what to do gets no second hint.
        let newer = Self.summary(
            .completed,
            refusal: "The run run_1 cannot be resumed: it has no stored agent session and a later "
                + "run of this project may have changed the saved state. Resume the newest run "
                + "instead.")
        #expect(TerminalToolbar.playHelp(newer).hasSuffix("Resume the newest run instead."))
        #expect(!TerminalToolbar.playHelp(newer).contains("Start a new run"))
    }

    /// Without the answer (an older daemon) Play resumes as before; a live run attaches.
    @Test func withoutARefusalPlayWorksAsBefore() {
        let old = Self.summary(.failed, refusal: nil)
        #expect(!TerminalToolbar.resumeRefused(old))
        #expect(TerminalToolbar.playHelp(old) == "Resume the run")
        let live = Self.summary(.running, refusal: "stale")
        #expect(!TerminalToolbar.resumeRefused(live))
        #expect(TerminalToolbar.playHelp(live) == "Attach to the run")
    }
}
