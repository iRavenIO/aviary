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
    private(set) var agentModelCalls: [(model: String?, effort: String?)] = []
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

    func setAgentModel(runId: String, model: String?, effort: String?) async throws
        -> SetAgentModelReply
    {
        try lock.withLock {
            if let refusal { throw refusal }
            agentModelCalls.append((model, effort))
            if let model { policy.agentModel = model.isEmpty ? nil : model }
            if let effort { policy.agentEffort = effort.isEmpty ? nil : effort }
            return SetAgentModelReply(
                runId: runId, model: policy.agentModel, effort: policy.agentEffort)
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

/// The Model and Effort pickers (ruling G3, amendment C33).
@MainActor @Suite struct SessionModelPickerTests {
    private static func policy(
        model: String? = nil, effort: String? = nil, models: [String]? = ["alpha", "beta"],
        levels: [String]? = ["low", "high"]
    ) -> RunPolicyReply {
        RunPolicyReply(
            live: true, profile: "standard", networkMode: .allowlist, rules: [],
            credentialSlots: [], filesystemMode: .isolated, changeApplyMode: .manual,
            agentPermissionMode: .ask, networkModeChangeable: true, agentModel: model,
            agentEffort: effort, agentModels: models, agentEffortLevels: levels)
    }

    private func make(_ policy: RunPolicyReply) async -> (SessionSettingsModel, FakePolicyClient) {
        let client = FakePolicyClient(policy)
        let model = SessionSettingsModel(client: client, runId: "r")
        await model.load()
        return (model, client)
    }

    @Test func nilListsHideThePickers() async {
        let (model, client) = await make(Self.policy(models: nil, levels: nil))
        #expect(!model.canSetModel && !model.canSetEffort)
        #expect(
            !SessionSettingsText.lines(model.policy!).map(\.key).contains {
                $0 == SessionSettingsText.modelKey || $0 == SessionSettingsText.effortKey
            })
        await model.setAgentModel("alpha")
        await model.setAgentEffort("low")
        #expect(client.agentModelCalls.isEmpty)
    }

    @Test func oneListShowsOnlyItsPicker() async {
        let (model, _) = await make(Self.policy(levels: nil))
        #expect(model.canSetModel && !model.canSetEffort)
        #expect(SessionSettingsText.lines(model.policy!).last?.key == SessionSettingsText.modelKey)
    }

    @Test func anOlderDaemonsReplyHasNoPickers() async throws {
        let json = """
            {"live":true,"profile":"standard","networkMode":"allowlist","rules":[],
             "credentialSlots":[],"filesystemMode":"isolated","agentPermissionMode":"ask",
             "agentPermissionsFixedByOpenMode":false,"networkModeChangeable":true}
            """
        let old = try JSONDecoder().decode(RunPolicyReply.self, from: Data(json.utf8))
        #expect(old.agentModel == nil && old.agentEffort == nil)
        #expect(old.agentModels == nil && old.agentEffortLevels == nil)
        let (model, _) = await make(old)
        #expect(!model.canSetModel && !model.canSetEffort)
    }

    @Test func settingTheModelSendsOnlyTheModel() async {
        let (model, client) = await make(Self.policy())
        await model.setAgentModel("beta")
        #expect(client.agentModelCalls.count == 1)
        #expect(client.agentModelCalls.first?.model == "beta")
        #expect(client.agentModelCalls.first?.effort == nil)
        #expect(model.policy?.agentModel == "beta")
        #expect(model.errorText == nil)
        // The same value again sends nothing.
        await model.setAgentModel("beta")
        #expect(client.agentModelCalls.count == 1)
    }

    @Test func settingTheEffortSendsOnlyTheEffort() async {
        let (model, client) = await make(Self.policy())
        await model.setAgentEffort("high")
        #expect(client.agentModelCalls.count == 1)
        #expect(client.agentModelCalls.first?.model == nil)
        #expect(client.agentModelCalls.first?.effort == "high")
        #expect(model.policy?.agentEffort == "high")
        let line = SessionSettingsText.lines(model.policy!).last
        #expect(line?.key == SessionSettingsText.effortKey && line?.value == "high")
    }

    @Test func defaultSendsAnEmptyValueAndClearsTheKey() async {
        let (model, client) = await make(Self.policy(model: "alpha", effort: "low"))
        await model.setAgentModel("")
        await model.setAgentEffort("")
        #expect(client.agentModelCalls.map(\.model) == ["", nil])
        #expect(client.agentModelCalls.map(\.effort) == [nil, ""])
        #expect(model.policy?.agentModel == nil && model.policy?.agentEffort == nil)
        #expect(SessionSettingsText.agentValue(model.policy?.agentModel) == "Default")
        // Default when nothing is stored sends nothing.
        await model.setAgentModel("")
        #expect(client.agentModelCalls.count == 2)
    }

    @Test func aStoredValueOutsideTheListIsItsOwnEntry() {
        let options = SessionSettingsText.agentOptions(list: ["alpha", "beta"], current: "gamma-1")
        #expect(options.map(\.id) == ["", "alpha", "beta", "gamma-1"])
        #expect(options.map(\.title) == ["Default", "alpha", "beta", "gamma-1"])
        let inList = SessionSettingsText.agentOptions(list: ["alpha", "beta"], current: "beta")
        #expect(inList.map(\.id) == ["", "alpha", "beta"])
        let none = SessionSettingsText.agentOptions(list: [], current: nil)
        #expect(none.map(\.id) == [""])
    }

    @Test func aRefusalShowsTheDaemonsSentenceAndKeepsTheStoredValue() async {
        let (model, client) = await make(Self.policy(model: "alpha", effort: "low"))
        client.refuse(AviaryError(.invalidState, message: "That effort level is not offered."))
        await model.setAgentEffort("high")
        await model.setAgentModel("beta")
        #expect(model.errorText == "That effort level is not offered.")
        #expect(model.policy?.agentModel == "alpha" && model.policy?.agentEffort == "low")
        #expect(!model.isBusy)
    }

    @Test func aStoredValueIsShownSafely() {
        #expect(SessionSettingsText.agentValue("a\u{202E}b") == "a<U+202E>b")
        #expect(SessionSettingsText.agentValue("") == "Default")
    }

    // MARK: Ruling H2: labels, "Other" and names outside the list

    @Test func theModelPickerHasLabelsAndOtherLast() {
        let list = ["opus", "haiku", "claude-opus-5-5", "claude-fable-5-2", "my-model"]
        let options = SessionSettingsText.modelOptions(
            entries: SessionSettingsText.modelEntries(list: list), current: nil)
        #expect(options.map(\.id) == [""] + list + [SessionSettingsText.otherModelId])
        #expect(
            options.map(\.title) == [
                "Default", "Opus", "Haiku", "Opus 5.5", "Fable 5.2", "my-model", "Other",
            ])
    }

    @Test func aStoredNameOutsideTheListShowsAsItselfBeforeOther() {
        let options = SessionSettingsText.modelOptions(
            entries: SessionSettingsText.modelEntries(list: ["opus"]),
            current: "claude-opus-4-1[1m]")
        #expect(
            options.map(\.id) == [
                "", "opus", "claude-opus-4-1[1m]", SessionSettingsText.otherModelId,
            ])
        #expect(options[2].title == "Opus 4.1 1M")
        // A stored name that the list holds is not repeated.
        let inList = SessionSettingsText.modelOptions(
            entries: SessionSettingsText.modelEntries(list: ["opus"]), current: "opus")
        #expect(inList.map(\.id) == ["", "opus", SessionSettingsText.otherModelId])
    }

    @Test func theOtherIdIsNeverAValidModelName() {
        #expect(
            SessionSettingsModel.check(modelName: SessionSettingsText.otherModelId)
                == .invalid(SessionSettingsText.otherModelInvalid))
    }

    @Test func theModelNameCheckFollowsTheDaemonsPattern() {
        for good in [
            "opus", "claude-opus-5-5", "claude-opus-4-1[1m]", "a.b_c", "4", "[x]",
            String(repeating: "a", count: 64),
        ] {
            #expect(SessionSettingsModel.check(modelName: good) == .valid(good), "\(good)")
        }
        #expect(SessionSettingsModel.check(modelName: "  opus \n") == .valid("opus"))
        #expect(
            SessionSettingsModel.check(modelName: "   ")
                == .invalid(SessionSettingsText.otherModelEmpty))
        for bad in [
            "-opus", "opus model", "op/us", "opus;rm", "\u{00E9}t\u{00E9}", "a\"b", "a\nb",
            String(repeating: "a", count: 65),
        ] {
            #expect(
                SessionSettingsModel.check(modelName: bad)
                    == .invalid(SessionSettingsText.otherModelInvalid), "\(bad)")
        }
    }

    @Test func pickingOtherOpensTheFieldAndSendsNothing() async {
        let (model, client) = await make(Self.policy(model: "alpha"))
        await model.pickModel(SessionSettingsText.otherModelId)
        #expect(model.isEnteringOtherModel)
        #expect(model.modelSelection == SessionSettingsText.otherModelId)
        #expect(client.agentModelCalls.isEmpty)
        model.cancelOtherModel()
        #expect(!model.isEnteringOtherModel && model.modelSelection == "alpha")
    }

    @Test func anInvalidOtherNameIsNotSent() async {
        let (model, client) = await make(Self.policy())
        await model.pickModel(SessionSettingsText.otherModelId)
        model.otherModelInput = "-rm"
        await model.submitOtherModel()
        #expect(client.agentModelCalls.isEmpty)
        #expect(model.otherModelError == SessionSettingsText.otherModelInvalid)
        #expect(model.isEnteringOtherModel)
    }

    @Test func aValidOtherNameIsSentAndClosesTheField() async {
        let (model, client) = await make(Self.policy())
        await model.pickModel(SessionSettingsText.otherModelId)
        model.otherModelInput = " claude-opus-4-1[1m] "
        await model.submitOtherModel()
        #expect(client.agentModelCalls.map(\.model) == ["claude-opus-4-1[1m]"])
        #expect(client.agentModelCalls.first?.effort == nil)
        #expect(model.policy?.agentModel == "claude-opus-4-1[1m]")
        #expect(!model.isEnteringOtherModel && model.otherModelError == nil)
        #expect(model.modelSelection == "claude-opus-4-1[1m]")
    }

    @Test func aRefusedOtherNameKeepsTheFieldOpenWithTheSentence() async {
        let (model, client) = await make(Self.policy(model: "alpha"))
        client.refuse(AviaryError(.invalidState, message: "The model name is not valid."))
        await model.pickModel(SessionSettingsText.otherModelId)
        model.otherModelInput = "gamma"
        await model.submitOtherModel()
        #expect(model.isEnteringOtherModel)
        #expect(model.otherModelError == "The model name is not valid.")
        #expect(model.policy?.agentModel == "alpha")
    }

    @Test func pickingAListEntryClosesTheField() async {
        let (model, client) = await make(Self.policy())
        await model.pickModel(SessionSettingsText.otherModelId)
        await model.pickModel("beta")
        #expect(!model.isEnteringOtherModel)
        #expect(client.agentModelCalls.map(\.model) == ["beta"])
        // The Other id itself is never sent.
        await model.setAgentModel(SessionSettingsText.otherModelId)
        #expect(client.agentModelCalls.count == 1)
    }
}

/// Plan ruling I1: the Model picker's list from the agent on this Mac.
@MainActor @Suite struct SessionModelListTests {
    private static func policy(model: String? = nil, models: [String]? = ["opus", "sonnet"])
        -> RunPolicyReply
    {
        RunPolicyReply(
            live: true, profile: "standard", networkMode: .allowlist, rules: [],
            credentialSlots: [], filesystemMode: .isolated, changeApplyMode: .manual,
            agentPermissionMode: .ask, networkModeChangeable: true, agentModel: model,
            agentEffort: nil, agentModels: models, agentEffortLevels: nil)
    }

    private static func catalog(_ runner: FakeCatalogRunner, installed: Bool = true)
        -> AgentModelCatalog
    {
        AgentModelCatalog(
            fallbackModels: ["opus", "sonnet"], runner: runner,
            home: URL(fileURLWithPath: "/nonexistent-aviary-test-home"), environment: [:],
            temporaryRoot: FileManager.default.temporaryDirectory,
            isExecutable: { installed && $0.path == "/usr/local/bin/claude" })
    }

    private static let answer = AgentModelCatalogTests.answer(
        "[" + AgentModelCatalogTests.model("default", "Default") + ","
            + AgentModelCatalogTests.model("claude-mythos-5-2", "Mythos 5.2") + ","
            + AgentModelCatalogTests.model("opus", "Opus") + "]")

    private func make(
        _ policy: RunPolicyReply, runner: FakeCatalogRunner, installed: Bool = true
    ) async -> SessionSettingsModel {
        let model = SessionSettingsModel(
            client: FakePolicyClient(policy), runId: "r",
            catalog: Self.catalog(runner, installed: installed))
        await model.load()
        return model
    }

    @Test func theFallbackShowsUntilTheListIsReadThenTheReadList() async {
        let runner = FakeCatalogRunner(lines: [Self.answer])
        let model = await make(Self.policy(), runner: runner)
        #expect(model.usesModelCatalog)
        #expect(model.modelList?.source == .builtIn(.asking))
        #expect(model.modelOptions.map(\.id) == ["", "auto", "opus", "sonnet", "*other"])
        #expect(runner.calls == 0)
        await model.loadModelList()
        #expect(model.modelList?.source == .claudeCode)
        #expect(
            model.modelOptions.map(\.id) == ["", "auto", "claude-mythos-5-2", "opus", "*other"])
        // Ruling K1: the agent's own name, with its own value beside it.
        #expect(
            model.modelOptions.map(\.title) == [
                "Default", "Auto (chosen on this Mac)", "Mythos 5.2", "Opus", "Other",
            ])
        #expect(
            SessionSettingsText.modelListCaption(model.modelList!.source)
                == "From Claude Code on this Mac")
        // The answer and the version call gave no version, so the caption names none.
        #expect(
            SessionSettingsText.modelListCaption(model.modelList!)
                == "From Claude Code on this Mac")
        // Shown again: not asked again. Refresh asks again.
        await model.loadModelList()
        #expect(runner.calls == 1)
        await model.loadModelList(refresh: true)
        #expect(runner.calls == 2)
    }

    @Test func aStoredNameOutsideTheReadListShowsAsItselfBeforeOther() async {
        let model = await make(
            Self.policy(model: "claude-old-1"), runner: FakeCatalogRunner(lines: [Self.answer]))
        await model.loadModelList()
        #expect(
            model.modelOptions.map(\.id) == [
                "", "auto", "claude-mythos-5-2", "opus", "claude-old-1", "*other",
            ])
    }

    @Test func pickingAReadEntrySendsItsValue() async {
        let client = FakePolicyClient(Self.policy())
        let model = SessionSettingsModel(
            client: client, runId: "r",
            catalog: Self.catalog(FakeCatalogRunner(lines: [Self.answer])))
        await model.load()
        await model.loadModelList()
        await model.pickModel("claude-mythos-5-2")
        #expect(client.agentModelCalls.map(\.model) == ["claude-mythos-5-2"])
        await model.pickModel("")
        #expect(client.agentModelCalls.map(\.model) == ["claude-mythos-5-2", ""])
    }

    @Test func eachFailureNamesItsReason() async {
        let notInstalled = await make(
            Self.policy(), runner: FakeCatalogRunner(lines: []), installed: false)
        await notInstalled.loadModelList()
        #expect(notInstalled.modelList?.source == .builtIn(.notInstalled))
        #expect(notInstalled.modelOptions.map(\.id) == ["", "auto", "opus", "sonnet", "*other"])
        let slow = await make(
            Self.policy(), runner: FakeCatalogRunner(lines: [], end: .timedOut))
        await slow.loadModelList()
        #expect(slow.modelList?.source == .builtIn(.timedOut))
        for source in [
            AgentModelListSource.builtIn(.notInstalled), .builtIn(.timedOut),
            .builtIn(.unreadable), .builtIn(.failed), .builtIn(.asking),
        ] {
            #expect(SessionSettingsText.modelListCaption(source) == "Built-in list")
            #expect(!SessionSettingsText.modelListReason(source).isEmpty)
        }
        #expect(
            SessionSettingsText.modelListReason(.builtIn(.notInstalled)).contains("not installed"))
        #expect(SessionSettingsText.modelListReason(.builtIn(.timedOut)).contains("20 seconds"))
        #expect(
            SessionSettingsText.modelListReason(.builtIn(.unreadable)).contains("could not be read")
        )
    }

    /// An agent whose definition names no reader keeps the daemon's list and starts nothing.
    @Test func anotherAgentKeepsItsOwnList() async {
        let runner = FakeCatalogRunner(lines: [Self.answer])
        let model = await make(Self.policy(models: ["gpt-x"]), runner: runner)
        #expect(!model.usesModelCatalog && model.modelList == nil)
        await model.loadModelList()
        #expect(runner.calls == 0)
        #expect(model.modelOptions.map(\.id) == ["", "auto", "gpt-x", "*other"])
        let none = SessionSettingsModel(
            client: FakePolicyClient(Self.policy()), runId: "r", catalog: nil)
        await none.load()
        await none.loadModelList()
        #expect(none.modelList == nil)
        #expect(none.modelOptions.map(\.id) == ["", "auto", "opus", "sonnet", "*other"])
    }

    /// Ruling K1: a label is made only for a name with none; the value is the agent's own and
    /// is what is sent; the caption names the version.
    @Test func ownNamesAndValuesAndTheVersionShow() async {
        let line =
            #"{"type":"control_response","response":{"subtype":"success","request_id":"r1","#
            + #""response":{"claude_code_version":"2.1.326","models":["#
            + #"{"value":"claude-opus-5-5","displayName":"Opus 5.5 (1M context)"},"#
            + #"{"value":"claude-haiku-4-5"},"#
            + #"{"value":"fable","displayName":"fable"}]}}}"#
        let client = FakePolicyClient(Self.policy())
        let model = SessionSettingsModel(
            client: client, runId: "r", catalog: Self.catalog(FakeCatalogRunner(lines: [line])))
        await model.load()
        await model.loadModelList()
        #expect(
            model.modelOptions.map(\.title) == [
                "Default", "Auto (chosen on this Mac)", "Opus 5.5", "Haiku 4.5", "fable", "Other",
            ])
        #expect(
            SessionSettingsText.modelListCaption(model.modelList!)
                == "From Claude Code 2.1.326 on this Mac")
        await model.pickModel("claude-opus-5-5")
        #expect(client.agentModelCalls.map(\.model) == ["claude-opus-5-5"])
        // The built-in list names no version.
        #expect(
            SessionSettingsText.modelListCaption(
                AgentModelList(entries: [], source: .builtIn(.timedOut), version: "1.0"))
                == "Built-in list")
    }

    @Test func theNameCheckIsTheOneOfTheOtherField() {
        #expect(SessionSettingsText.isModelName("claude-opus-4-1[1m]"))
        for bad in [" opus", "opus ", "a b", "a/b", "-a", String(repeating: "a", count: 65), ""] {
            #expect(!SessionSettingsText.isModelName(bad), "\(bad)")
        }
    }
}
