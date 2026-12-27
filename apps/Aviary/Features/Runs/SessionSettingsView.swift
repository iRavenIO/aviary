import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Session settings part of the right panel: the texts come from `SessionSettingsText`, the
/// changes go through `SessionSettingsModel`. A picker shows the run's own value until the
/// daemon has answered and the policy was read again. The rows sit in closed groups.
struct SessionSettingsView: View {
    @Bindable var model: SessionSettingsModel
    /// The titles of the open groups; kept while the panel lives.
    @State private var openGroups: Set<String>
    /// The group drawn first in the list (the run's Background tasks), shown even before the
    /// policy is read.
    let leadingGroup: SettingsLeadingGroup?

    init(
        model: SessionSettingsModel, openGroups: Set<String> = [],
        leadingGroup: SettingsLeadingGroup? = nil
    ) {
        self.model = model
        self._openGroups = State(initialValue: openGroups)
        self.leadingGroup = leadingGroup
    }

    /// The titles of the closed groups. New words, after the Settings tab's
    /// own groups.
    static let runGroup = "Run"
    static let networkGroup = "Network"
    static let agentGroup = "Agent"

    @Environment(\.closedKeys) private var closed

    /// The keys this panel would offer a picker for.
    static let closedRows = [
        (path: NewRunChoice.Key.network, title: "Network"),
        (path: "run.agent.skipPermissions", title: "Permissions"),
    ]

    var body: some View {
        if let policy = model.policy {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                panel(policy)
                ForEach(Self.closedRows, id: \.path) { row in
                    if let lock = closed[row.path] {
                        ClosedValue("\(row.title): \(lock.value)", note: lock.by)
                    }
                }
            }
            .confirmationDialog(
                "Switch the network mode?", isPresented: confirming,
                titleVisibility: .visible
            ) {
                if let mode = model.pendingNetworkMode {
                    Button("Switch to \(SessionSettingsText.networkMode(mode))") {
                        Task { await model.confirmNetworkMode(mode) }
                    }
                }
                Button("Cancel", role: .cancel) { model.cancelNetworkMode() }
            } message: {
                if let mode = model.pendingNetworkMode {
                    Text(SessionSettingsText.networkConfirmation(for: mode))
                }
            }
        } else if let leadingGroup {
            SessionSettingsPanel(
                rows: [], rules: [], canChange: false, errorText: model.errorText,
                hostInput: .constant(""), leadingGroup: leadingGroup, openGroups: $openGroups)
        } else if let error = model.errorText {
            ResultLine(text: error, tone: .failure)
        }
    }

    private func panel(_ policy: RunPolicyReply) -> some View {
        let lines = SessionSettingsText.lines(policy)
        let rules = SessionSettingsText.mergedRules(policy.rules)
        return SessionSettingsPanel(
            rows: lines.map { KeyValueRow(key: $0.key, value: $0.value) },
            notes: notes(policy), pickers: pickers(policy),
            rules: rules.map {
                SettingsRule(
                    ids: $0.ids, title: $0.title, detail: $0.detail,
                    hasCredential: $0.hasCredential, addedDuringRun: $0.addedDuringRun,
                    removable: $0.removable)
            },
            canChange: model.canChange, isBusy: model.isBusy, errorText: nil,
            canAddHosts: Self.canAddHosts(policy, closed: closed),
            canRemoveHosts: closed[.networkAllow] == nil,
            hostInput: $model.hostInput,
            onAllow: { Task { await model.addHost() } },
            onRemove: { ids in Task { await model.remove(ruleIds: ids) } },
            openModeNote: policy.networkMode == .open ? SessionSettingsText.openModeRow : nil,
            onAllowAll: model.canAllowAll && closed[NewRunChoice.Key.network] == nil
                ? { model.allowAllHosts() } : nil,
            onAllowRegistries: model.canAllowRegistries
                && Self.canAddHosts(policy, closed: closed)
                ? { Task { await model.allowPackageRegistries() } } : nil,
            groups: Self.groups(lines: lines, policy: policy, ruleCount: rules.count),
            leadingGroup: leadingGroup, openGroups: $openGroups,
            nextStartRules: model.canSetNextHosts
                ? SessionSettingsText.mergedRules(policy.nextStartRules ?? []).map {
                    SettingsRule(
                        ids: $0.ids, title: $0.title, detail: $0.detail,
                        hasCredential: $0.hasCredential, removable: $0.removable)
                } : nil
        )
    }

    /// No host is added to a closed list, and none where the network is closed to blocked.
    static func canAddHosts(_ policy: RunPolicyReply, closed: ClosedKeys) -> Bool {
        closed[.networkAllow] == nil
            && !(closed[NewRunChoice.Key.network] != nil && policy.networkMode == .blocked)
    }

    /// The groups and their one-line summaries: the run's fixed values, the network with its
    /// rules, and the agent's permissions.
    static func groups(lines: [SessionLine], policy: RunPolicyReply, ruleCount: Int)
        -> [SettingsGroup]
    {
        let value = { (key: String) in lines.first { $0.key == key }?.value }
        let runKeys = ["Profile", "Files", "Changes", "Credentials"]
        let runSummary = ["Profile", "Files"].compactMap(value).joined(separator: " \u{00B7} ")
        let mode = SessionSettingsText.networkMode(policy.networkMode)
        let networkSummary =
            policy.live == false && policy.nextStartNetworkMode != nil
                && policy.nextStartNetworkMode != policy.networkMode
            ? SessionSettingsText.nextStart(
                network: policy.nextStartNetworkMode ?? policy.networkMode)
            : policy.networkMode != .allowlist
                ? mode : "\(mode) \u{00B7} \(ruleCount) \(ruleCount == 1 ? "rule" : "rules")"
        return [
            SettingsGroup(title: runGroup, summary: runSummary, keys: runKeys),
            SettingsGroup(
                title: networkGroup, summary: networkSummary,
                keys: [SessionSettingsText.networkKey], holdsRules: true),
            SettingsGroup(
                title: agentGroup,
                summary: SessionSettingsText.agentPermissionMode(policy.agentPermissionMode),
                keys: [SessionSettingsText.permissionsKey]),
        ]
    }

    private var confirming: Binding<Bool> {
        Binding(
            get: { model.pendingNetworkMode != nil },
            set: { if !$0 { model.cancelNetworkMode() } })
    }

    private func notes(_ policy: RunPolicyReply) -> [String: String] {
        var out: [String: String] = [:]
        if model.canSetNextNetwork {
            out[SessionSettingsText.networkKey] = SessionSettingsText.networkNextStartNote
        } else if !model.canSwitchNetwork {
            out[SessionSettingsText.networkKey] = SessionSettingsText.networkFixed
        }
        if policy.agentPermissionsFixedByOpenMode {
            out[SessionSettingsText.permissionsKey] = SessionSettingsText.permissionsFixed
        } else if model.canSetPermissions, closed[.agentPermissions] == nil {
            out[SessionSettingsText.permissionsKey] =
                SessionSettingsText.permissionsHelp + "\n"
                + SessionSettingsModel.permissionFacts(
                    started: model.startPermissionMode, next: policy.agentPermissionMode,
                    now: model.permissionMode, asked: model.permissionModeAsked,
                    notTaken: model.liveNotTaken, refusal: model.liveRefusal)
        }
        return out
    }

    private func pickers(_ policy: RunPolicyReply) -> [String: SettingsPicker] {
        var out: [String: SettingsPicker] = [:]
        if model.canSwitchNetwork, closed[NewRunChoice.Key.network] == nil {
            out[SessionSettingsText.networkKey] = SettingsPicker(
                options: SessionSettingsText.networkModes.map {
                    (
                        $0.rawValue,
                        SessionSettingsText.networkModeOption(
                            $0, agent: SessionSettingsText.agentName(id: model.agentId))
                    )
                },
                selection: policy.networkMode.rawValue,
                onPick: { id in
                    if let mode = NetworkMode(rawValue: id) { model.requestNetworkMode(mode) }
                })
        }
        if model.canSetNextNetwork, closed[NewRunChoice.Key.network] == nil,
            let next = policy.nextStartNetworkMode
        {
            out[SessionSettingsText.networkKey] = SettingsPicker(
                options: SessionSettingsText.networkModes.map {
                    (
                        $0.rawValue,
                        SessionSettingsText.networkModeOption(
                            $0, agent: SessionSettingsText.agentName(id: model.agentId))
                    )
                },
                selection: next.rawValue,
                onPick: { id in
                    if let mode = NetworkMode(rawValue: id) {
                        Task { await model.setNextStartNetworkMode(mode) }
                    }
                })
        }
        if model.canSetPermissions, closed[.agentPermissions] == nil {
            out[SessionSettingsText.permissionsKey] = SettingsPicker(
                options: SessionSettingsText.permissionOptions(current: policy.agentPermissionMode)
                    .map {
                        ($0.rawValue, SessionSettingsText.agentPermissionMode($0))
                    },
                selection: policy.agentPermissionMode.rawValue,
                onPick: { id in
                    if let mode = AgentPermissionMode(rawValue: id) {
                        Task { await model.setAgentPermissions(mode) }
                    }
                })
        }
        return out
    }
}
