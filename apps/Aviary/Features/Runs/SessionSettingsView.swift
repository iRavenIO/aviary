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
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                panel(policy)
                if let list = model.modelList { modelListRow(list) }
            }
            // Plan ruling I1: the list is read when the picker first shows; the catalog asks
            // the agent once per start of the app.
            .task(id: model.usesModelCatalog) { await model.loadModelList() }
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
            .sheet(isPresented: enteringOther) { OtherModelForm(model: model) }
        } else if let error = model.errorText {
            Text(verbatim: error)
                .avStyle("caption")
                .foregroundStyle(Color.av.errorWord)
        }
    }

    private func panel(_ policy: RunPolicyReply) -> some View {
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
    }

    /// Where the Model picker's list came from, with the reason in a tooltip, and Refresh,
    /// which asks the agent again (plan ruling I1).
    private func modelListRow(_ list: AgentModelList) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Text(
                verbatim: SessionSettingsText.modelListKey + ": "
                    + SessionSettingsText.modelListCaption(list.source)
            )
            .avStyle("caption")
            .foregroundStyle(Color.av.textTertiary)
            .help(SessionSettingsText.modelListReason(list.source))
            .accessibilityHint(SessionSettingsText.modelListReason(list.source))
            Spacer(minLength: Tokens.Spacing.xs)
            Button(SessionSettingsText.modelListRefresh) {
                Task { await model.loadModelList(refresh: true) }
            }
            .controlSize(.small)
            .disabled(model.isReadingModelList)
            .accessibilityLabel("Refresh the model list")
        }
    }

    private var confirming: Binding<Bool> {
        Binding(
            get: { model.pendingNetworkMode != nil },
            set: { if !$0 { model.cancelNetworkMode() } })
    }

    private var enteringOther: Binding<Bool> {
        Binding(
            get: { model.isEnteringOtherModel },
            set: { if !$0 { model.cancelOtherModel() } })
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
        if policy.agentModels != nil {
            out[SessionSettingsText.modelKey] = SettingsPicker(
                options: model.modelOptions,
                selection: model.modelSelection,
                onPick: { id in Task { await model.pickModel(id) } })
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

/// The small form behind "Other" in the Model picker (ruling H2): one field for any model
/// name. The name is checked with the daemon's pattern before it is sent; a failed check or a
/// refusal shows as one sentence and the form stays open.
struct OtherModelForm: View {
    @Bindable var model: SessionSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(SessionSettingsText.otherModelTitle)
                .avStyle("title")
            TextField(SessionSettingsText.otherModelPrompt, text: $model.otherModelInput)
                .textFieldStyle(.roundedBorder)
                .onSubmit { Task { await model.submitOtherModel() } }
                .accessibilityLabel("Model name")
            if let error = model.otherModelError {
                Text(verbatim: error)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.errorWord)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(SessionSettingsText.modelNextStart)
                .avStyle("caption")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.cancelOtherModel() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await model.submitOtherModel() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        model.isBusy
                            || model.otherModelInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(Tokens.Spacing.l)
        .frame(width: 340)
    }
}
