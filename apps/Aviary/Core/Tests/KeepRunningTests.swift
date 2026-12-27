import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryAppCore

private final class KeepClient: KeepRunningClient {
    let locked: Bool
    let calls = Mutex<[String]>([])
    let refusal: String?

    let restartLocked: Bool

    init(locked: Bool = false, restartLocked: Bool = false, refusal: String? = nil) {
        self.locked = locked
        self.restartLocked = restartLocked
        self.refusal = refusal
    }

    func runSettings(runId: String) async throws -> RunSettingsReply {
        var row = RunSettingRow(key: RunSettingKey.keepRunning.rawValue)
        row.locked = locked
        var restart = RunSettingRow(key: RunSettingKey.restart.rawValue)
        restart.locked = restartLocked
        restart.policyId = "example"
        restart.policyVersion = 4
        return RunSettingsReply(runId: runId, rows: [row, restart])
    }

    func setKeepRunning(runId: String, on: Bool, rule: RestartRule?) async throws -> RunSummary {
        calls.withLock { $0.append("set \(on) \(rule?.rawValue ?? "-")") }
        if let refusal { throw AviaryError(.invalidState, message: refusal) }
        return KeepRunningTests.run(keep: on, rule: rule)
    }

    func stopRun(_ runId: String) async throws -> RunSummary {
        calls.withLock { $0.append("stop \(runId)") }
        return KeepRunningTests.run(state: .interrupted, keep: false)
    }
}

/// The "Keep running" card's model.
@MainActor @Suite struct KeepRunningTests {
    nonisolated static func run(
        state: RunState = .running, keep: Bool? = nil, rule: RestartRule? = nil,
        title: String? = nil
    ) -> RunSummary {
        RunSummary(
            id: "r1", projectId: "p", agentId: "claude-code", state: state, cwd: "/p",
            profile: "standard", title: title, keepRunning: keep, restartRule: rule)
    }

    @Test func turningItOnShowsTheDaemonsAnswer() async {
        let client = KeepClient()
        let model = KeepRunningModel(client: client, run: Self.run())
        await model.load()
        #expect(model.disabledReason == nil && !model.isOn)
        await model.set(on: true, rule: .always)
        #expect(model.isOn && model.rule == .always)
        #expect(client.calls.withLock { $0 } == ["set true always"])
    }

    @Test func aLockedRestartRuleLeavesTheSwitchAndSendsNoRule() async {
        let client = KeepClient(restartLocked: true)
        let model = KeepRunningModel(client: client, run: Self.run())
        await model.load()
        #expect(model.disabledReason == nil && model.keepLock == nil)
        #expect(model.restartLock?.contains("example") == true)
        await model.set(on: true, rule: .always)
        #expect(client.calls.withLock { $0 } == ["set true -"])
    }

    @Test func aDesktopRunAnEndedRunAndALockedKeyAreOffLimits() async {
        let client = KeepClient(locked: true)
        let locked = KeepRunningModel(client: client, run: Self.run())
        await locked.load()
        #expect(locked.disabledReason == KeepRunningText.lockedReason)
        let desktop = KeepRunningModel(
            client: client, run: Self.run(title: KeepRunningText.desktopTitle))
        #expect(desktop.disabledReason == KeepRunningText.desktopReason)
        let ended = KeepRunningModel(client: client, run: Self.run(state: .completed))
        #expect(ended.disabledReason == KeepRunningText.endedReason && !ended.isWaiting)
        await ended.set(on: true)
        await locked.set(on: true)
        #expect(client.calls.withLock { $0 }.isEmpty)
    }

    @Test func aRefusalIsShownAndTheSwitchStays() async {
        let model = KeepRunningModel(client: KeepClient(refusal: "No."), run: Self.run())
        await model.set(on: true)
        #expect(model.errorText == "No." && !model.isOn)
    }

    /// With the rule `always` a run waits after its agent ended too.
    @Test(arguments: [RunState.completed, .failed, .interrupted])
    func everyEndedKeptRunWaits(_ state: RunState) {
        #expect(KeepRunningText.isWaiting(Self.run(state: state, keep: true)))
        #expect(!KeepRunningText.isWaiting(Self.run(state: state, keep: false)))
    }

    @Test func aWaitingRunIsStoppedToGiveItUp() async {
        let client = KeepClient()
        let model = KeepRunningModel(
            client: client, run: Self.run(state: .interrupted, keep: true))
        #expect(model.isWaiting && model.waitingNote == KeepRunningText.waiting)
        await model.giveUp()
        #expect(!model.isWaiting)
        #expect(client.calls.withLock { $0 } == ["stop r1"])
    }

    /// The background service runs only while the app is open, so the texts say so.
    @Test func theLoginHintShowsOnlyWhileOpenAtLoginIsOff() {
        for rule in [RestartRule.afterRestart, .always, nil] {
            #expect(
                KeepRunningText.hint(openAtLogin: false, rule: rule) == KeepRunningText.loginHint)
            #expect(KeepRunningText.hint(openAtLogin: true, rule: rule) == nil)
        }
        #expect(KeepRunningText.hint(openAtLogin: false, rule: .never) == nil)
        #expect(!KeepRunningText.notice.contains("log in"))
    }

    @Test func theSheetSendsTheRuleOnlyWithTheSwitchOn() {
        var choice = NewRunChoice(folder: "/p", agentId: "claude-code")
        #expect(choice.request()?.keepRunning == nil)
        choice.restart = .always
        #expect(choice.request()?.restart == nil)
        choice.keepRunning = true
        #expect(choice.hasMoreChoices)
        #expect(choice.request()?.keepRunning == true)
        #expect(choice.request()?.restart == "always")
    }
}
