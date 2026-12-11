import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

final class FakePolicyClient: RunPolicyClient, @unchecked Sendable {
    private let lock = NSLock()
    private var policy: RunPolicyReply
    private var refusal: AviaryError?
    private(set) var added: [String] = []
    private(set) var removed: [String] = []
    private(set) var modes: [NetworkMode] = []
    private(set) var permissions: [AgentPermissionMode] = []
    private(set) var reads = 0
    /// The live mode the daemon's reply says it asked for (amendment C66, tier 2).
    var liveAsked: AgentLiveMode?

    init(_ policy: RunPolicyReply) { self.policy = policy }

    func refuse(_ error: AviaryError?) { lock.withLock { refusal = error } }

    func runPolicy(runId: String) async throws -> RunPolicyReply {
        lock.withLock {
            reads += 1
            return policy
        }
    }

    func addHost(runId: String, ruleId: String, host: String) async throws -> AllowRuleReply {
        try lock.withLock {
            if let refusal { throw refusal }
            added.append(host)
            policy.rules.append(
                RunPolicyRule(id: ruleId, host: host, addedDuringRun: true, removable: policy.live))
            return AllowRuleReply(runId: runId, ruleId: ruleId, file: "f")
        }
    }

    func setNetworkMode(runId: String, mode: NetworkMode) async throws -> SetNetworkModeReply {
        try lock.withLock {
            if let refusal { throw refusal }
            modes.append(mode)
            policy.networkMode = mode
            return SetNetworkModeReply(runId: runId, mode: mode)
        }
    }

    func setAgentPermissions(runId: String, mode: AgentPermissionMode) async throws
        -> SetAgentPermissionsReply
    {
        try lock.withLock {
            if let refusal { throw refusal }
            permissions.append(mode)
            policy.agentPermissionMode = mode
            return SetAgentPermissionsReply(runId: runId, mode: mode, liveAsked: liveAsked)
        }
    }

    func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply {
        try lock.withLock {
            if let refusal { throw refusal }
            removed.append(ruleId)
            policy.rules.removeAll { $0.id == ruleId }
            return RemoveRuleReply(runId: runId, ruleId: ruleId)
        }
    }
}

@MainActor @Suite struct SessionSettingsModelTests {
    private static func policy(
        live: Bool = true, changeable: Bool = true, fixedByOpen: Bool = false
    ) -> RunPolicyReply {
        RunPolicyReply(
            live: live, profile: "standard", networkMode: .allowlist,
            rules: [
                RunPolicyRule(id: "base", host: "registry.npmjs.org", port: 443),
                RunPolicyRule(
                    id: "api", host: "api.example.com", hasCredential: true),
                RunPolicyRule(
                    id: "added", host: "extra.test", addedDuringRun: true, removable: live),
            ], credentialSlots: ["anthropic"], filesystemMode: .isolated,
            changeApplyMode: .manual, agentPermissionMode: .ask,
            agentPermissionsFixedByOpenMode: fixedByOpen, networkModeChangeable: changeable)
    }

    private func make(
        live: Bool = true, changeable: Bool = true, fixedByOpen: Bool = false
    ) -> (SessionSettingsModel, FakePolicyClient) {
        let client = FakePolicyClient(
            Self.policy(live: live, changeable: changeable, fixedByOpen: fixedByOpen))
        return (SessionSettingsModel(client: client, runId: "r"), client)
    }

    @Test func loadsThePolicy() async {
        let (model, _) = make()
        await model.load()
        #expect(model.policy?.rules.count == 3)
        #expect(model.canChange)
        let lines = SessionSettingsText.lines(model.policy!)
        #expect(
            lines.map(\.key) == [
                "Profile", "Network", "Files", "Changes", "Credentials", "Permissions",
            ])
        #expect(lines.last?.value == "Ask each time")
        #expect(lines[4].value == "anthropic")
        #expect(SessionSettingsText.ruleTitle(model.policy!.rules[0]) == "registry.npmjs.org:443")
    }

    @Test func addingAHostShowsAfterTheReload() async {
        let (model, client) = make()
        await model.load()
        model.hostInput = "  Docs.Example.com "
        await model.addHost()
        #expect(client.added == ["docs.example.com"])
        #expect(client.reads == 2)
        #expect(model.policy?.rules.last?.host == "docs.example.com")
        #expect(model.hostInput.isEmpty && model.errorText == nil)
    }

    @Test func removingARuleReloads() async {
        let (model, client) = make()
        await model.load()
        await model.remove(ruleId: "added")
        #expect(client.removed == ["added"])
        #expect(model.policy?.rules.map(\.id) == ["base", "api"])
    }

    @Test func aRuleThatIsNotRemovableIsNotSent() async {
        let (model, client) = make()
        await model.load()
        await model.remove(ruleId: "base")
        await model.remove(ruleId: "api")
        #expect(client.removed.isEmpty)
    }

    @Test func aRefusalKeepsTheListAndShowsTheDaemonsSentence() async {
        let (model, client) = make()
        await model.load()
        client.refuse(AviaryError(.invalidState, message: "The run is not running."))
        model.hostInput = "extra2.test"
        await model.addHost()
        #expect(model.errorText == "The run is not running.")
        #expect(model.policy?.rules.count == 3)
        #expect(model.hostInput == "extra2.test")
        #expect(model.failures == 1)
        await model.remove(ruleId: "added")
        #expect(model.policy?.rules.count == 3)
        #expect(model.errorText == "The run is not running.")
        // The same failure again counts again, so its toast shows again.
        #expect(model.failures == 2)
    }

    @Test func anEndedRunHasNoControls() async {
        let (model, client) = make(live: false)
        await model.load()
        #expect(!model.canChange)
        model.hostInput = "x.test"
        await model.addHost()
        await model.remove(ruleId: "added")
        #expect(client.added.isEmpty && client.removed.isEmpty)
        #expect(model.policy?.rules.allSatisfy { !$0.removable } == true)
    }

    @Test func badHostsAreNotSent() async {
        let (model, client) = make()
        await model.load()
        for bad in [
            "", "   ", "https://x.test", "x.test/path", "a b.test", "x.test:443", "a@x.test", "*",
            "x*.test", "..", "x.test?q",
        ] {
            model.hostInput = bad
            await model.addHost()
            #expect(model.errorText != nil, "\(bad)")
        }
        #expect(client.added.isEmpty)
        #expect(SessionSettingsModel.check(host: "*.example.com") == .valid("*.example.com"))
        #expect(SessionSettingsModel.check(host: "Example.com") == .valid("example.com"))
    }

    @Test func ruleIdsFollowTheDaemonsCheckAndNeverCollide() {
        let hosts = [
            "example.com", "*.example.com", "a-b.com", "a.b.com", "api.example.com",
            "localhost", "x", "1.2.3.4", "xn--bcher-kva.example", "A.EXAMPLE.COM.",
            String(repeating: "a", count: 80) + ".one.test",
            String(repeating: "a", count: 80) + ".two.test",
            String(repeating: "a.", count: 40) + "com",
        ]
        var seen: [String: String] = [:]
        for host in hosts {
            let id = SessionSettingsModel.ruleId(forHost: host)
            #expect(id.count <= SessionSettingsModel.maxRuleIdLength, "\(host)")
            #expect(id.range(of: "^[a-z][a-z0-9-]*$", options: .regularExpression) != nil, "\(id)")
            if let other = seen[id], other != host.lowercased() {
                Issue.record("\(host) and \(other) share the id \(id)")
            }
            seen[id] = host.lowercased()
        }
        // The same host always gets the same id, whatever its case.
        #expect(
            SessionSettingsModel.ruleId(forHost: "Api.Example.com")
                == SessionSettingsModel.ruleId(forHost: "api.example.com"))
        #expect(SessionSettingsModel.ruleId(forHost: "localhost") == "allow-localhost")
        #expect(
            SessionSettingsModel.ruleId(forHost: "*.example.com")
                != SessionSettingsModel.ruleId(forHost: "example.com"))
    }

    @Test func hostsWithBidiOrControlCharactersAreShownAsEscapes() {
        let rule = RunPolicyRule(id: "x", host: "evil\u{202E}moc.test", methods: ["G\u{0}ET"])
        #expect(SessionSettingsText.ruleTitle(rule) == "evil<U+202E>moc.test")
        #expect(SessionSettingsText.ruleDetail(rule) == "G<U+0000>ET")
    }

    @Test func aFailedLoadKeepsTheOldPolicyAndSaysSo() async {
        struct Down: RunPolicyClient {
            func setNetworkMode(runId: String, mode: NetworkMode) async throws
                -> SetNetworkModeReply
            { throw CancellationError() }
            func setAgentPermissions(runId: String, mode: AgentPermissionMode) async throws
                -> SetAgentPermissionsReply
            { throw CancellationError() }
            func setAgentModel(runId: String, model: String?, effort: String?) async throws
                -> SetAgentModelReply
            { throw CancellationError() }
            func runPolicy(runId: String) async throws -> RunPolicyReply {
                throw CancellationError()
            }
            func addHost(runId: String, ruleId: String, host: String) async throws
                -> AllowRuleReply
            { throw CancellationError() }
            func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply {
                throw CancellationError()
            }
        }
        let model = SessionSettingsModel(client: Down(), runId: "r")
        await model.load()
        #expect(model.policy == nil)
        #expect(model.errorText == SessionSettingsModel.loadFailed)
    }

    // MARK: The two pickers (ruling E42)

    @Test func theNetworkModeChangesOnlyAfterConfirmationAndReload() async {
        let (model, client) = make()
        await model.load()
        model.requestNetworkMode(.open)
        // Asked, not sent; the run still shows its own mode.
        #expect(model.pendingNetworkMode == .open)
        #expect(client.modes.isEmpty && model.policy?.networkMode == .allowlist)
        #expect(
            SessionSettingsText.networkConfirmation(for: .open)
                == "Every host becomes reachable for this run.")
        #expect(
            SessionSettingsText.networkConfirmation(for: .allowlist)
                == "Open connections outside the rules are closed.")
        await model.confirmNetworkMode()
        #expect(client.modes == [.open] && client.reads == 2)
        #expect(model.policy?.networkMode == .open && model.pendingNetworkMode == nil)
    }

    @Test func cancellingTheConfirmationSendsNothing() async {
        let (model, client) = make()
        await model.load()
        model.requestNetworkMode(.open)
        model.cancelNetworkMode()
        await model.confirmNetworkMode()
        #expect(client.modes.isEmpty && model.pendingNetworkMode == nil)
    }

    @Test func aRefusedNetworkSwitchKeepsTheModeAndShowsTheSentence() async {
        let (model, client) = make()
        await model.load()
        client.refuse(AviaryError(.invalidState, message: "A helper did not take the mode."))
        model.requestNetworkMode(.open)
        await model.confirmNetworkMode()
        #expect(model.errorText == "A helper did not take the mode.")
        #expect(model.policy?.networkMode == .allowlist)
    }

    @Test func aNetworkModeThatIsNotChangeableHasNoPicker() async {
        let (model, client) = make(changeable: false)
        await model.load()
        #expect(!model.canSwitchNetwork)
        model.requestNetworkMode(.open)
        #expect(model.pendingNetworkMode == nil)
        await model.confirmNetworkMode()
        #expect(client.modes.isEmpty)
        let (ended, _) = make(live: false)
        await ended.load()
        #expect(!ended.canSwitchNetwork)
        // The permission setting is saved for the project, so an ended run can change it.
        #expect(ended.canSetPermissions)
    }

    @Test func pickingTheModeInForceAsksNothing() async {
        let (model, _) = make()
        await model.load()
        model.requestNetworkMode(.allowlist)
        #expect(model.pendingNetworkMode == nil)
    }

    @Test func theAgentPermissionsChangeAfterTheReload() async {
        let (model, client) = make()
        await model.load()
        #expect(model.canSetPermissions)
        await model.setAgentPermissions(.acceptEdits)
        #expect(client.permissions == [.acceptEdits] && client.reads == 2)
        #expect(model.policy?.agentPermissionMode == .acceptEdits)
        await model.setAgentPermissions(.acceptEdits)
        #expect(client.permissions.count == 1)
        #expect(
            SessionSettingsText.permissionsNextStart == "Applies at the next start of the agent")
    }

    @Test func aRefusedPermissionChangeKeepsTheValue() async {
        let (model, client) = make()
        await model.load()
        client.refuse(AviaryError(.invalidState, message: "The project file cannot be saved."))
        await model.setAgentPermissions(.skip)
        #expect(model.errorText == "The project file cannot be saved.")
        #expect(model.policy?.agentPermissionMode == .ask)
    }

    @Test func anEndedRunCanSetThePermissions() async {
        let (model, client) = make(live: false)
        await model.load()
        await model.setAgentPermissions(.skip)
        #expect(client.permissions == [.skip] && model.policy?.agentPermissionMode == .skip)
    }

    @Test func thePickerOffersAskAndSkipAndShowsAnAcceptEditsReply() {
        #expect(SessionSettingsText.permissionModes == [.ask, .skip])
        #expect(SessionSettingsText.permissionOptions(current: .ask) == [.ask, .skip])
        #expect(
            SessionSettingsText.permissionOptions(current: .acceptEdits) == [
                .ask, .skip, .acceptEdits,
            ])
        #expect(SessionSettingsText.agentPermissionMode(.acceptEdits) == "Accept edits")
    }

    @Test func openModeFixesThePermissions() async {
        let (model, client) = make(fixedByOpen: true)
        await model.load()
        #expect(!model.canSetPermissions)
        await model.setAgentPermissions(.skip)
        #expect(client.permissions.isEmpty)
        #expect(SessionSettingsText.permissionsFixed == "Fixed by open network mode")
    }

    // MARK: Wording, the Allowed part and Allow all hosts

    @Test func theAgentPermissionsShowPlainWords() {
        #expect(SessionSettingsText.agentPermissionMode(.ask) == "Ask each time")
        #expect(SessionSettingsText.agentPermissionMode(.skip) == "Allow all")
        #expect(SessionSettingsText.permissionsHelp.contains("without asking"))
        #expect(SessionSettingsText.permissionsHelp.contains("cannot leave the VM"))
        // The stored values do not change (ruling E41).
        #expect(
            AgentPermissionMode.ask.rawValue == "ask" && AgentPermissionMode.skip.rawValue == "skip"
        )
    }

    @Test func equalRulesAreOneRowWithAllTheirIds() {
        let rules = [
            RunPolicyRule(
                id: "a", host: "docs.example.com", methods: ["GET", "POST"], removable: true),
            RunPolicyRule(
                id: "b", host: "Docs.Example.com", methods: ["POST", "get"], removable: true),
            RunPolicyRule(id: "c", host: "docs.example.com", port: 8080, removable: true),
            RunPolicyRule(
                id: "d", host: "docs.example.com", methods: ["GET", "POST"], hasCredential: true),
            RunPolicyRule(
                id: "e", host: "docs.example.com", methods: ["GET", "POST"], removable: false),
        ]
        let merged = SessionSettingsText.mergedRules(rules)
        #expect(merged.map(\.ids) == [["a", "b", "e"], ["c"], ["d"]])
        // One rule of the row cannot be removed, so the row cannot either.
        #expect(merged[0].removable == false && merged[1].removable)
        #expect(merged[0].title == "docs.example.com" && merged[1].title == "docs.example.com:8080")
    }

    @Test func removingAMergedRowRemovesEachId() async {
        let client = FakePolicyClient(
            RunPolicyReply(
                live: true, profile: "p", networkMode: .allowlist,
                rules: [
                    RunPolicyRule(id: "a", host: "x.test", removable: true),
                    RunPolicyRule(id: "b", host: "x.test", removable: true),
                ], credentialSlots: [], filesystemMode: .isolated, changeApplyMode: nil,
                agentPermissionMode: .ask, agentPermissionsFixedByOpenMode: false,
                networkModeChangeable: true))
        let model = SessionSettingsModel(client: client, runId: "r")
        await model.load()
        await model.remove(ruleIds: ["a", "b"])
        #expect(client.removed == ["a", "b"])
        #expect(model.policy?.rules.isEmpty == true)
    }

    @Test func aMergedRemovalThatFailsHalfwayShowsWhatIsLeftAndTheSentence() async {
        let (model, client) = make()
        await model.load()
        // "added" is removable, "base" is not: nothing is sent for the pair.
        await model.remove(ruleIds: ["added", "base"])
        #expect(client.removed.isEmpty)
        client.refuse(AviaryError(.invalidState, message: "The helper is gone."))
        await model.remove(ruleIds: ["added"])
        #expect(model.errorText == "The helper is gone.")
        #expect(model.policy?.rules.count == 3)
    }

    @Test func allowAllHostsIsTheSwitchToOpenModeWithItsConfirmation() async {
        let (model, client) = make()
        await model.load()
        #expect(model.canAllowAll)
        model.allowAllHosts()
        #expect(model.pendingNetworkMode == .open && client.modes.isEmpty)
        await model.confirmNetworkMode()
        #expect(client.modes == [.open] && model.policy?.networkMode == .open)
        // In open mode the button is gone and the first row says so.
        #expect(!model.canAllowAll)
        #expect(SessionSettingsText.openModeRow == "All hosts are allowed (open mode)")
    }

    /// SwiftUI dismisses the dialog (and so cancels) before the button's task runs; the mode the
    /// button showed is still sent (owner's run, 7 December 2026: "Switch to Open" did nothing).
    @Test func theDialogsModeIsSentAfterTheDismissalCancelled() async {
        let (model, client) = make()
        await model.load()
        model.allowAllHosts()
        model.cancelNetworkMode()
        await model.confirmNetworkMode(.open)
        #expect(client.modes == [.open] && model.policy?.networkMode == .open)
    }

    @Test func noAllowAllHostsWhenTheModeIsFixed() async {
        let (model, _) = make(changeable: false)
        await model.load()
        #expect(!model.canAllowAll)
    }

    /// Owner's request, 7 December 2026: one button allows what installing packages needs.
    @Test func allowPackageRegistriesAddsEachMissingHostOnce() async {
        let (model, client) = make()
        await model.load()
        #expect(model.canAllowRegistries)
        await model.allowPackageRegistries()
        #expect(client.added == SessionSettingsModel.packageRegistries)
        #expect(model.missingRegistries.isEmpty && !model.canAllowRegistries)
        await model.allowPackageRegistries()
        #expect(client.added.count == SessionSettingsModel.packageRegistries.count)
    }

    /// Owner's request, 8 December 2026: the list covers every common language, Ubuntu,
    /// GitHub and GitLab; each host passes the same check as a typed host and gets its own id.
    @Test func everyRegistryHostIsValidAndHasItsOwnRule() {
        let hosts = SessionSettingsModel.packageRegistries
        for host in hosts {
            guard case .valid = SessionSettingsModel.check(host: host) else {
                Issue.record("not a valid host: \(host)")
                continue
            }
        }
        #expect(Set(hosts).count == hosts.count)
        #expect(Set(hosts.map(SessionSettingsModel.ruleId(forHost:))).count == hosts.count)
        for needed in [
            "pypi.org", "registry.npmjs.org", "crates.io", "proxy.golang.org", "rubygems.org",
            "repo.maven.apache.org", "api.nuget.org", "packagist.org", "archive.ubuntu.com",
            "github.com", "gitlab.com",
        ] {
            #expect(hosts.contains(needed))
        }
    }

    @Test func aRefusalStopsTheRegistriesAndShows() async {
        let (model, client) = make()
        await model.load()
        client.refuse(AviaryError(.invalidState, message: "no"))
        await model.allowPackageRegistries()
        #expect(client.added.isEmpty && model.errorText == "no")
    }

    @Test func noRegistriesButtonInOpenModeOrWhenFixed() async {
        let (fixed, _) = make(live: false)
        await fixed.load()
        #expect(!fixed.canAllowRegistries)
        let (open, _) = make()
        await open.load()
        open.allowAllHosts()
        await open.confirmNetworkMode()
        #expect(!open.canAllowRegistries)
    }
}
