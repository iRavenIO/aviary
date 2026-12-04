import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Session settings part of the right panel: the texts come from `SessionSettingsText`, the
/// changes go through `SessionSettingsModel`. A picker shows the run's own value until the
/// daemon has answered and the policy was read again.
struct SessionSettingsView: View {
    @Bindable var model: SessionSettingsModel

    var body: some View {
        if let policy = model.policy {
            SessionSettingsPanel(
                rows: SessionSettingsText.lines(policy).map {
                    KeyValueRow(key: $0.key, value: $0.value)
                },
                notes: notes(policy), pickers: pickers(policy),
                rules: SessionSettingsText.mergedRules(policy.rules).map {
                    SettingsRule(
                        ids: $0.ids, title: $0.title, detail: $0.detail,
                        hasCredential: $0.hasCredential, addedDuringRun: $0.addedDuringRun,
                        removable: $0.removable)
                },
                canChange: model.canChange, isBusy: model.isBusy, errorText: model.errorText,
                hostInput: $model.hostInput,
                onAllow: { Task { await model.addHost() } },
                onRemove: { ids in Task { await model.remove(ruleIds: ids) } },
                openModeNote: policy.networkMode == .open ? SessionSettingsText.openModeRow : nil,
                onAllowAll: model.canAllowAll ? { model.allowAllHosts() } : nil
            )
            .confirmationDialog(
                "Switch the network mode?", isPresented: confirming, titleVisibility: .visible
            ) {
                if let mode = model.pendingNetworkMode {
                    Button("Switch to \(SessionSettingsText.networkMode(mode))") {
                        Task { await model.confirmNetworkMode() }
                    }
                }
                Button("Cancel", role: .cancel) { model.cancelNetworkMode() }
            } message: {
                if let mode = model.pendingNetworkMode {
                    Text(SessionSettingsText.networkConfirmation(for: mode))
                }
            }
        } else if let error = model.errorText {
            Text(verbatim: error)
                .avStyle("caption")
                .foregroundStyle(Color.av.errorWord)
        }
    }

    private var confirming: Binding<Bool> {
        Binding(
            get: { model.pendingNetworkMode != nil },
            set: { if !$0 { model.cancelNetworkMode() } })
    }

    private func notes(_ policy: RunPolicyReply) -> [String: String] {
        var out: [String: String] = [:]
        if !model.canSwitchNetwork {
            out[SessionSettingsText.networkKey] = SessionSettingsText.networkFixed
        }
        if policy.agentPermissionsFixedByOpenMode {
            out[SessionSettingsText.permissionsKey] = SessionSettingsText.permissionsFixed
        } else if model.canSetPermissions {
            out[SessionSettingsText.permissionsKey] =
                SessionSettingsText.permissionsHelp + "\n"
                + SessionSettingsText.permissionsNextStart
        }
        // One caption for the two pickers, under the last of them (ruling G3).
        if model.canSetEffort {
            out[SessionSettingsText.effortKey] = SessionSettingsText.modelNextStart
        } else if model.canSetModel {
            out[SessionSettingsText.modelKey] = SessionSettingsText.modelNextStart
        }
        return out
    }

    private func pickers(_ policy: RunPolicyReply) -> [String: SettingsPicker] {
        var out: [String: SettingsPicker] = [:]
        if model.canSwitchNetwork {
            out[SessionSettingsText.networkKey] = SettingsPicker(
                options: SessionSettingsText.networkModes.map {
                    ($0.rawValue, SessionSettingsText.networkMode($0))
                },
                selection: policy.networkMode.rawValue,
                onPick: { id in
                    if let mode = NetworkMode(rawValue: id) { model.requestNetworkMode(mode) }
                })
        }
        if model.canSetPermissions {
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
        if let models = policy.agentModels {
            out[SessionSettingsText.modelKey] = SettingsPicker(
                options: SessionSettingsText.agentOptions(list: models, current: policy.agentModel),
                selection: policy.agentModel ?? "",
                onPick: { id in Task { await model.setAgentModel(id) } })
        }
        if let levels = policy.agentEffortLevels {
            out[SessionSettingsText.effortKey] = SettingsPicker(
                options: SessionSettingsText.agentOptions(
                    list: levels, current: policy.agentEffort),
                selection: policy.agentEffort ?? "",
                onPick: { id in Task { await model.setAgentEffort(id) } })
        }
        return out
    }
}
