import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The retry rule of the owner's review of 6 December 2026: keep trying while the job is
/// registered, give up only when it is gone, another copy's, or exits again and again.
@Suite struct DaemonRetryTests {
    @Test func pausesGrowAndStayAtTheLast() {
        var retry = DaemonRetry()
        let job = DaemonJobStatus.loaded(runs: nil, otherProgram: nil)
        let verdicts = (0..<6).map { _ in retry.failed(job: job) }
        #expect(
            verdicts == [1, 2, 4, 5, 5, 5].map { DaemonRetry.Verdict.keepTrying(after: $0) })
        retry.reset()
        #expect(retry.failed(job: job) == .keepTrying(after: 1))
    }

    @Test func givesUpWhenTheJobIsGoneOrAnotherCopys() {
        var retry = DaemonRetry()
        #expect(retry.failed(job: .notLoaded) == .giveUp(.notRegistered))
        #expect(
            retry.failed(job: .loaded(runs: 1, otherProgram: "/Other/aviaryd"))
                == .giveUp(.otherCopy(program: "/Other/aviaryd")))
    }

    @Test func givesUpWhenTheJobKeepsExiting() {
        var retry = DaemonRetry()
        #expect(retry.failed(job: .loaded(runs: 4, otherProgram: nil)) == .keepTrying(after: 1))
        #expect(retry.failed(job: .loaded(runs: 5, otherProgram: nil)) == .keepTrying(after: 2))
        #expect(retry.failed(job: .loaded(runs: 6, otherProgram: nil)) == .keepTrying(after: 4))
        #expect(retry.failed(job: .loaded(runs: 7, otherProgram: nil)) == .giveUp(.keepsExiting))
        retry.reset()
        #expect(retry.failed(job: .loaded(runs: 7, otherProgram: nil)) == .keepTrying(after: 1))
    }

    /// Review S2: at most `attemptLimit` tries, and no try at all after a refusal.
    @Test func givesUpAfterTheLimitAndAtOnceOnARefusal() {
        var retry = DaemonRetry()
        let job = DaemonJobStatus.loaded(runs: nil, otherProgram: nil)
        for _ in 0..<DaemonRetry.attemptLimit {
            guard case .keepTrying = retry.failed(job: job) else {
                Issue.record("gave up before the limit")
                return
            }
        }
        #expect(!retry.gaveUp)
        #expect(retry.failed(job: job) == .giveUp(.tooManyTries))
        #expect(retry.gaveUp)
        retry.reset()
        #expect(!retry.gaveUp)
        #expect(retry.failed(job: job, refused: true) == .giveUp(.refused))
        #expect(retry.gaveUp)
    }

    @Test func statusReadsRunsAndProgram() {
        let mine = "/Applications/Aviary.app/Contents/MacOS/aviaryd"
        let text = "gui/501/x = {\n\tprogram = \(mine)\n\truns = 3\n}"
        #expect(
            DaemonSupervisor.status(printOutput: text, daemonPath: mine)
                == .loaded(runs: 3, otherProgram: nil))
        let other = "\tprogram = /Other/aviaryd\n"
        #expect(
            DaemonSupervisor.status(printOutput: other, daemonPath: mine)
                == .loaded(runs: nil, otherProgram: "/Other/aviaryd"))
    }
}

/// The model's side of the rule: starting while it keeps trying, unreachable once it gives up,
/// running again without a click, and "Try again".
@MainActor @Suite struct ServiceRetryTests {
    @Test func failedStartWithJobLoadedKeepsStartingThenRecovers() async {
        let supervisor = FakeSupervisor()
        await supervisor.setStartError(SupervisorError.daemonDidNotAnswer)
        await supervisor.setJob(.loaded(runs: 1, otherProgram: nil))
        let client = FakeClient()
        client.fail = "closed"
        let model = makeModel(supervisor, client)
        await model.start()
        #expect(model.service == .starting)
        #expect(model.serviceAwayReason == "Aviary's background service is starting.")
        await model.refresh()
        #expect(model.service == .starting)
        client.fail = nil
        await model.refresh()
        #expect(model.service.isRunning)
        #expect(model.serviceAwayReason == nil)
        await model.shutdown()
    }

    @Test func jobThatKeepsExitingGivesUp() async {
        let supervisor = FakeSupervisor()
        await supervisor.setJob(.loaded(runs: 1, otherProgram: nil))
        let client = FakeClient()
        let model = makeModel(supervisor, client)
        await model.start()
        client.fail = "closed"
        for runs in 1...3 {
            await supervisor.setJob(.loaded(runs: runs, otherProgram: nil))
            await model.refresh()
            #expect(model.service == .starting)
        }
        await supervisor.setJob(.loaded(runs: 4, otherProgram: nil))
        await model.refresh()
        #expect(model.service == .unreachable("closed"))
        await model.shutdown()
    }

    /// Review S2 and S3: the app gives up after the limit, then stops asking launchd until
    /// "Try again". The pause is injected: no test waits on a wall clock.
    @Test func theRetryStopsAtTheLimitAndStopsAskingLaunchd() async {
        let supervisor = FakeSupervisor()
        await supervisor.setJob(.loaded(runs: nil, otherProgram: nil))
        let client = FakeClient()
        let model = makeModel(supervisor, client)
        await model.start()
        client.fail = "closed"
        for _ in 0..<DaemonRetry.attemptLimit {
            await model.refresh()
            #expect(model.service == .starting)
        }
        await model.refresh()
        #expect(model.service == .unreachable("closed Aviary stopped after 12 tries."))
        let asked = await supervisor.jobStatusCalls
        await model.refresh()
        await model.refresh()
        #expect(await supervisor.jobStatusCalls == asked)
        #expect(model.service == .unreachable("closed Aviary stopped after 12 tries."))
        // "Try again" asks launchd again.
        await model.retryService()
        #expect(await supervisor.jobStatusCalls > asked)
        await model.shutdown()
    }

    /// Review S2: a refused protocol gives up at once, without asking launchd.
    @Test func aRefusedProtocolGivesUpAtOnce() async {
        let supervisor = FakeSupervisor()
        await supervisor.setStartError(SupervisorError.daemonDidNotAnswer)
        await supervisor.setJob(.loaded(runs: nil, otherProgram: nil))
        let client = FakeClient()
        client.helloError = ProtocolVersion.mismatchError
        let model = makeModel(supervisor, client)
        await model.start()
        #expect(model.service == .starting)
        await model.refresh()
        #expect(model.service == .unreachable(ProtocolVersion.mismatchMessage))
        await model.shutdown()
    }

    /// Review S2: a daemon that answers `hello` but fails the next call gives up at once, and
    /// the message says what failed.
    @Test func aCallThatFailsAfterHelloGivesUpAtOnce() async {
        let supervisor = FakeSupervisor()
        await supervisor.setJob(.loaded(runs: nil, otherProgram: nil))
        let client = FakeClient()
        client.listError = AviaryError(.internal, message: "The database is locked.")
        let model = makeModel(supervisor, client)
        await model.start()
        #expect(
            model.service
                == .unreachable(
                    "The background service answered, but it could not list the runs. "
                        + "The database is locked."))
        await model.shutdown()
    }

    /// Review S1, security negative test: "Try again" with another copy's job starts nothing
    /// and names the other copy.
    @Test func tryAgainLeavesAnotherCopysDaemon() async {
        let supervisor = FakeSupervisor()
        await supervisor.setStartError(SupervisorError.daemonDidNotAnswer)
        let model = makeModel(supervisor, FakeClient())
        await model.start()
        let other = "/Applications/Aviary.app/Contents/MacOS/aviaryd"
        await supervisor.setJob(.loaded(runs: 2, otherProgram: other))
        await supervisor.setStartError(nil)
        await model.retryService()
        #expect(await supervisor.startCalls == 1)
        #expect(model.service == .unreachable(AppModel.otherCopyText(other)))
        #expect(AppModel.otherCopyText(other).contains(other))
        await model.shutdown()
    }

    /// Review S1: the launch's start found another copy's job and left it; the app says so.
    @Test func aLaunchBesideAnotherCopyNamesIt() async {
        let supervisor = FakeSupervisor()
        let other = "/Applications/Aviary.app/Contents/MacOS/aviaryd"
        await supervisor.setStartError(SupervisorError.otherCopy(program: other))
        let model = makeModel(supervisor, FakeClient())
        await model.start()
        #expect(model.service == .unreachable(AppModel.otherCopyText(other)))
        await model.shutdown()
    }

    @Test func tryAgainRegistersAgain() async {
        let supervisor = FakeSupervisor()
        await supervisor.setStartError(SupervisorError.daemonDidNotAnswer)
        let model = makeModel(supervisor, FakeClient())
        await model.start()
        #expect(model.service == .unreachable("The background service did not answer in time."))
        await supervisor.setStartError(nil)
        await model.retryService()
        #expect(model.service.isRunning)
        #expect(await supervisor.startCalls == 2)
        await model.shutdown()
    }
}
