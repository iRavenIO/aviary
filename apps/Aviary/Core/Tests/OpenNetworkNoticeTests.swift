import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Amendment C61 (review B1): the open network notice follows the run's network mode.
@MainActor
@Suite struct OpenNetworkNoticeTests {
    private func summary(
        _ id: String, profile: String = "strict", mode: NetworkMode?, state: RunState = .running
    ) -> RunSummary {
        RunSummary(
            id: id, projectId: "p", agentId: "claude-code", state: state, startedAt: 5,
            cwd: "/w", profile: profile, networkMode: mode)
    }

    @Test func theModeDecides() {
        #expect(!OpenNetworkNotice.shows(activeRuns: []))
        #expect(!OpenNetworkNotice.shows(activeRuns: [summary("a", mode: .allowlist)]))
        // Open from the configuration or from --net open: the profile stays strict.
        #expect(OpenNetworkNotice.shows(activeRuns: [summary("a", mode: .open)]))
        #expect(
            OpenNetworkNotice.shows(activeRuns: [
                summary("a", mode: .allowlist), summary("b", mode: .open),
            ]))
    }

    /// Security negative test: a profile named open with an allowlist mode shows no notice.
    @Test func anOpenProfileWithAnAllowlistModeShowsNothing() {
        for name in ["open-network", "direct", "full-access"] {
            #expect(
                !OpenNetworkNotice.shows(activeRuns: [summary("a", profile: name, mode: .allowlist)]
                ))
        }
    }

    /// A summary from an older daemon has no mode: the profile name decides.
    @Test func withoutAModeTheProfileDecides() {
        #expect(!OpenNetworkNotice.shows(activeRuns: [summary("a", mode: nil)]))
        for name in ["open-network", "direct", "full-access"] {
            #expect(OpenNetworkNotice.shows(activeRuns: [summary("a", profile: name, mode: nil)]))
        }
    }

    /// A live switch to open and back shows at the next refresh; an ended run does not count.
    @Test func theNextRefreshSeesALiveSwitch() async {
        let client = FakeClient()
        client.runs = [
            summary("a", mode: .allowlist), summary("e", mode: .open, state: .completed),
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(!OpenNetworkNotice.shows(activeRuns: model.activeRuns))
        client.runs = [summary("a", mode: .open)]
        await model.refresh()
        #expect(OpenNetworkNotice.shows(activeRuns: model.activeRuns))
        client.runs = [summary("a", mode: .allowlist)]
        await model.refresh()
        #expect(!OpenNetworkNotice.shows(activeRuns: model.activeRuns))
        await model.shutdown()
    }
}
