import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The network mode of a run that is not running is saved for its next start. A run is
/// named by its project first. The Containers texts.
@MainActor @Suite struct NextStartNetworkTests {
    private static func policy(live: Bool, next: NetworkMode?) -> RunPolicyReply {
        RunPolicyReply(
            live: live, profile: "standard", networkMode: .allowlist, rules: [],
            credentialSlots: [], filesystemMode: .isolated, changeApplyMode: .manual,
            agentPermissionMode: .ask, networkModeChangeable: live, nextStartNetworkMode: next)
    }

    @Test func endedRunSavesTheModeForTheNextStart() async {
        let client = FakePolicyClient(Self.policy(live: false, next: .allowlist))
        let model = SessionSettingsModel(client: client, runId: "r")
        await model.load()
        #expect(model.canSetNextNetwork)
        #expect(!model.canSwitchNetwork)
        await model.setNextStartNetworkMode(.open)
        #expect(client.modes == [.open])
    }

    @Test func theModeAlreadyChosenSendsNothing() async {
        let client = FakePolicyClient(Self.policy(live: false, next: .open))
        let model = SessionSettingsModel(client: client, runId: "r")
        await model.load()
        await model.setNextStartNetworkMode(.open)
        #expect(client.modes.isEmpty)
    }

    @Test func aLiveRunUsesTheLiveSwitchOnly() async {
        let client = FakePolicyClient(Self.policy(live: true, next: nil))
        let model = SessionSettingsModel(client: client, runId: "r")
        await model.load()
        #expect(!model.canSetNextNetwork)
        await model.setNextStartNetworkMode(.open)
        #expect(client.modes.isEmpty)
    }

    @Test func hostsOfAnEndedRunChangeForTheNextStart() async {
        var ended = Self.policy(live: false, next: .allowlist)
        let older = FakePolicyClient(ended)
        let model = SessionSettingsModel(client: older, runId: "r")
        await model.load()
        // An older daemon names no next start rules: nothing is offered and nothing sent.
        #expect(!model.canSetNextHosts)
        model.hostInput = "api.example.com"
        await model.addHost()
        await model.remove(ruleIds: ["mine"])
        #expect(older.added.isEmpty && older.removed.isEmpty)

        ended.nextStartRules = [
            RunPolicyRule(id: "shared", host: "a.example"),
            RunPolicyRule(id: "mine", host: "b.example", removable: true),
        ]
        let client = FakePolicyClient(ended)
        let next = SessionSettingsModel(client: client, runId: "r")
        await next.load()
        #expect(next.canSetNextHosts)
        await next.remove(ruleIds: ["shared"])
        #expect(client.removed.isEmpty)
        await next.remove(ruleIds: ["mine"])
        #expect(client.removed == ["mine"])
        next.hostInput = "api.example.com"
        await next.addHost()
        #expect(client.added.count == 1)
    }

    @Test func nextStartWording() {
        #expect(
            SessionSettingsText.nextStart(network: .open) == "Next start: Open, with a block list")
    }

    @Test func runIsNamedByTheFolderFirst() {
        let run = RunSummary(
            id: "r", projectId: "p-1", agentId: "claude-code", state: .completed,
            cwd: "/Users/me/Sites/Orchard", profile: "default")
        #expect(RunNaming.project(run) == "Orchard")
        #expect(RunNaming.name(run, agent: "Codex") == "Orchard \u{00B7} Codex")
        let bare = RunSummary(
            id: "r", projectId: "p-1", agentId: "codex", state: .completed, cwd: "",
            profile: "default")
        #expect(RunNaming.project(bare) == "p-1")
    }

    @Test func containersEmptyTexts() {
        #expect(
            RunContainersText.notRunning
                == "The run is not running. Its containers show here while it runs.")
        #expect(
            RunContainersText.noneYet
                == "When the agent starts one, it shows here.")
    }
}
