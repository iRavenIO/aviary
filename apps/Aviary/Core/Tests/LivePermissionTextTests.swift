import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Amendment C66, tier 2: the panel's live permission mode.
@MainActor @Suite struct LivePermissionTextTests {
    @Test func theLiveModeComesFirstWhenReported() {
        let text = SessionSettingsModel.permissionFacts(
            started: .skip, next: .ask, now: .plan)
        #expect(
            text == "Now: Plan\nStarted with: Allow all\nNext start: Ask each time\n"
                + SessionSettingsText.permissionsShiftTab)
    }

    @Test func withoutAReportTheTier1WordingStays() {
        let old = SessionSettingsModel.permissionFacts(started: .skip, next: .ask)
        #expect(!old.contains("Now:"))
        #expect(old.hasPrefix("Started with: "))
    }

    @Test func aLiveSetWaitsAndNeverClaims() {
        let text = SessionSettingsModel.permissionFacts(
            started: .ask, next: .ask, now: .default, asked: .plan)
        #expect(text.contains("Now: Ask\nAsked for Plan, waiting for the agent to confirm."))
    }

    /// Review point 5: when the wait ends on another mode than the one asked for, the panel
    /// says so plainly; when it ends on the mode asked for, it says nothing more.
    @Test func aWaitThatEndsOnAnotherModeIsSaidPlainly() async {
        let client = FakePolicyClient(
            RunPolicyReply(
                live: true, profile: "standard", networkMode: .allowlist, rules: [],
                credentialSlots: [], filesystemMode: .isolated, changeApplyMode: .manual,
                agentPermissionMode: .ask, agentPermissionsFixedByOpenMode: false,
                networkModeChangeable: true))
        client.liveAsked = .bypassPermissions
        let model = SessionSettingsModel(client: client, runId: "r", permissionMode: .default)
        await model.load()
        await model.setAgentPermissions(.skip)
        #expect(model.permissionModeAsked == .bypassPermissions)
        var run = RunSummary(
            id: "r", projectId: "p", agentId: "claude-code", state: .running, cwd: "/w",
            profile: "standard")
        run.permissionMode = .default
        run.permissionModeAsked = .bypassPermissions
        model.update(from: run)
        #expect(model.liveNotTaken == nil)
        run.permissionModeAsked = nil
        model.update(from: run)
        #expect(model.liveNotTaken == .default)
        let text = SessionSettingsModel.permissionFacts(
            started: .ask, next: .skip, now: model.permissionMode,
            asked: model.permissionModeAsked, notTaken: model.liveNotTaken)
        #expect(text.hasPrefix("Now: Ask\nThe change did not take: the agent is in Ask.\n"))
        #expect(!text.contains("waiting"))
        // The next summary does not repeat it as new: it stays until the next set.
        model.update(from: run)
        #expect(model.liveNotTaken == .default)
    }

    @Test func aRefusalIsShown() {
        let reason =
            "This agent has no live permission mode: the setting applies at the next start."
        let text = SessionSettingsModel.permissionFacts(
            started: .ask, next: .skip, refusal: reason)
        #expect(text.hasPrefix(reason + "\n"))
    }

    @Test func theSummaryDecodesAnUnknownLiveModeAsAbsent() throws {
        let json = #"""
            {"id":"r","projectId":"p","agentId":"claude-code","state":"running","cwd":"/","profile":"x",
             "permissionMode":"yolo","permissionModeAsked":"plan"}
            """#
        let run = try JSONDecoder().decode(RunSummary.self, from: Data(json.utf8))
        #expect(run.permissionMode == nil)
        #expect(run.permissionModeAsked == .plan)
    }

    @Test func aGuestReportOutsideTheEnumIsRefused() throws {
        let good = Array(#"{"mode":"plan","type":"permissionMode"}"#.utf8)
        #expect(
            try GuestControlMessage.decode(payload: good, protocolCurrent: GuestProtocol.current)
                == .permissionMode(.plan))
        for bad in [
            #"{"mode":"yolo","type":"permissionMode"}"#, #"{"type":"permissionMode"}"#,
            #"{"mode":"plan","x":1,"type":"permissionMode"}"#,
            #"{"mode":3,"type":"permissionMode"}"#,
        ] {
            #expect(throws: AviaryError.self) {
                try GuestControlMessage.decode(
                    payload: Array(bad.utf8), protocolCurrent: GuestProtocol.current)
            }
        }
    }

    @Test func pressesNeverExceedThree() {
        for bypass in [false, true] {
            for a in AgentLiveMode.allCases {
                for b in AgentLiveMode.allCases {
                    if let n = AgentLiveMode.presses(from: a, to: b, bypassInCycle: bypass) {
                        #expect(n >= 0 && n <= AgentLiveMode.maxPresses)
                    } else {
                        #expect(!bypass && (a == .bypassPermissions || b == .bypassPermissions))
                    }
                }
            }
        }
    }
}
