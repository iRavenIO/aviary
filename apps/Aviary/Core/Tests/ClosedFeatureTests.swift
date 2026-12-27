import AviaryKit
import Testing

@testable import AviaryAppCore

@Suite struct ClosedFeatureTests {
    private func keys(_ value: String, locked: Bool = true) -> ClosedKeys {
        ClosedKeys(
            ConfigKeysReply(rows: [
                ConfigKeyRow(
                    path: "features.browser", title: "Agent browser", group: "Features", help: "",
                    value: value, source: .policy, locked: locked, policyId: "acme",
                    policyVersion: 4)
            ]))
    }

    @Test func aFeatureIsOffOnlyWhenItIsClosedToOff() {
        let off = keys("false").off(.browser)
        #expect(off?.value == "The browser is off.")
        #expect(off?.by == "Set by policy acme, version 4")
        #expect(keys("true").off(.browser) == nil)
        #expect(keys("false", locked: false).off(.browser) == nil)
        #expect(keys("false").off(.memory) == nil)
    }

    @Test func theWarningsAndTheDirectQuestionJudgeThePolicyValueNotTheRememberedOne() {
        func locked(_ path: String, _ value: String) -> ClosedKeys {
            ClosedKeys(
                ConfigKeysReply(rows: [
                    ConfigKeyRow(
                        path: path, title: path, group: "Run", help: "", value: value,
                        source: .policy, locked: true)
                ]))
        }
        var remembered = NewRunChoice()
        remembered.filesystemMode = .direct
        let shut = remembered.standing(under: locked(NewRunChoice.Key.files, "isolated"))
        #expect(!DirectShareConfirmation.impliesDirect(shut))
        #expect(
            remembered.without(locked(NewRunChoice.Key.files, "isolated")).filesystemMode == nil)
        let forced = NewRunChoice().standing(under: locked(NewRunChoice.Key.files, "direct"))
        #expect(DirectShareConfirmation.impliesDirect(forced))
        #expect(
            NewRunChoice().standing(under: locked(NewRunChoice.Key.guestUser, "root")).runsAsRoot)
    }
}
