import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The top block of the session panel (ruling G11 of the premium plan): the model with its
/// picker and cost mark, the context meter and the effort as a level bar with its picker.
/// Without settings (or before they are read) it shows the model the agent reported.
struct SessionTopBlock: View {
    let settings: SessionSettingsModel?
    let meter: ContextMeter
    /// The model the agent's events name; shown when no picker applies.
    let reportedModel: String?
    /// The agent's prices by model. Spec is silent: no agent definition holds prices yet, so
    /// the caller passes none and no cost mark shows.
    var prices: [String: Double] = [:]
    /// The model Auto chose at the start (amendment C69), from the run's `advisor` event.
    var autoPick: ModelAutoPickNote? = nil
    /// The run's settings, for the context size ladder (owner's request, 6 December 2026).
    var runSettings: RunSettingsModel? = nil
    /// The effort the newest main request used, read by the gateway (amendment C76).
    var usedEffort: String? = nil
    /// The context window the newest main request reported, in tokens.
    var usedWindow: Int64? = nil

    var body: some View {
        if let settings, let policy = settings.policy {
            SessionTopLive(
                model: settings, policy: policy, meter: meter, reportedModel: reportedModel,
                prices: prices, autoPick: autoPick, runSettings: runSettings,
                usedEffort: usedEffort, usedWindow: usedWindow)
        } else {
            SessionTopCard(
                model: SessionTopModel(
                    name: reportedModel.map(ModelName.short) ?? SessionText.notReported,
                    costFactor: SessionSettingsText.modelCostFactor(
                        model: reportedModel, prices: prices),
                    help: reportedModel.map { EventRows.safe($0, limit: 64) }),
                meter: meter, effort: nil
            ) {
                if let autoPick { AutoPickLine(note: autoPick) }
            }
        }
    }
}

/// The line under the model that names the model Auto chose and why (amendment C69).
struct AutoPickLine: View {
    let note: ModelAutoPickNote

    var body: some View {
        Text(verbatim: note.line)
            .avStyle("caption")
            .foregroundStyle(Color.av.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(note.line)
    }
}

/// The top block once the policy is read: the Model and Effort pickers sit in it (ruling G3).
private struct SessionTopLive: View {
    @Bindable var model: SessionSettingsModel
    let policy: RunPolicyReply
    let meter: ContextMeter
    let reportedModel: String?
    let prices: [String: Double]
    let autoPick: ModelAutoPickNote?
    let runSettings: RunSettingsModel?
    let usedEffort: String?
    let usedWindow: Int64?

    private var isAuto: Bool { policy.agentModel == SessionSettingsText.autoModelId }

    var body: some View {
        SessionTopCard(
            model: topModel, meter: meter, effort: topEffort, contextSize: topContextSize,
            note: model.canSetModel || model.canSetEffort
                ? SessionSettingsText.modelNextStart : nil,
            isBusy: model.isBusy
        ) {
            // The Auto line only while the model is Auto (owner's test, 6 December 2026).
            if isAuto, let autoPick { AutoPickLine(note: autoPick) }
            if let list = model.modelList { modelListRow(list) }
        }
        // Plan ruling I1: the list is read when the picker first shows; the catalog asks the
        // agent once per start of the app.
        .task(id: model.usesModelCatalog) { await model.loadModelList() }
        .sheet(isPresented: enteringOther) { OtherModelForm(model: model) }
    }

    private var topModel: SessionTopModel {
        guard policy.agentModels != nil else {
            // No model can be set for this agent: the one its events name, as before.
            return SessionTopModel(
                name: reportedModel.map(ModelName.short) ?? SessionText.notReported,
                costFactor: SessionSettingsText.modelCostFactor(
                    model: reportedModel, prices: prices),
                help: reportedModel.map { EventRows.safe($0, limit: 64) })
        }
        let factor = SessionSettingsText.modelCostFactor(
            model: policy.agentModel ?? reportedModel, prices: prices)
        let picker = SettingsPicker(
            options: model.modelOptions, selection: model.modelSelection,
            onPick: { id in Task { await model.pickModel(id) } })
        // The model's own name, never the long choice text; with Auto or Default the model the
        // run uses (owner's request, 6 December 2026).
        let shownName = SessionSettingsText.modelShownName(
            setting: policy.agentModel, running: shownModel)
        // The help text holds the full id; Default has none.
        let full = policy.agentModel.flatMap { $0.isEmpty ? nil : EventRows.safe($0, limit: 64) }
        // The model as a ladder by price (owner's request, 6 December 2026); with Auto the step
        // is the model Auto chose.
        let setting = policy.agentModel.flatMap { $0.isEmpty ? nil : $0 }
        let current = isAuto
            ? (autoPick?.model ?? reportedModel) : (setting ?? reportedModel)
        let ladder = SessionSettingsText.modelLadder(
            models: model.modelEntries.map(\.value), current: current
        ).map {
            SessionTopEffort(
                level: $0.level, count: $0.count, word: shownName, picker: picker)
        }
        return SessionTopModel(
            name: shownName, picker: picker, costFactor: factor, help: full, ladder: ladder)
    }

    private var topEffort: SessionTopEffort? {
        guard let levels = policy.agentEffortLevels else { return nil }
        // Amendment C75: with Auto the effort is Auto too and cannot be changed here.
        // The step the newest request really used is filled (owner's request, 6 December 2026).
        if isAuto {
            let used = usedEffort.flatMap { levels.contains($0) ? $0 : nil }
            return SessionTopEffort(
                level: SessionSettingsText.effortIndex(used, levels: levels), count: levels.count,
                word: SessionSettingsText.autoModelLabel(chosen: used))
        }
        return SessionTopEffort(
            level: SessionSettingsText.effortIndex(policy.agentEffort, levels: levels),
            count: levels.count, word: SessionSettingsText.agentValue(policy.agentEffort),
            picker: SettingsPicker(
                options: SessionSettingsText.agentOptions(
                    list: levels, current: policy.agentEffort),
                selection: policy.agentEffort ?? "",
                onPick: { id in Task { await model.setAgentEffort(id) } }))
    }

    /// The context size as a ladder (owner's request, 6 December 2026). With the Auto model,
    /// Aviary sets the size (amendment C76), so the row is locked and says Auto.
    private var topContextSize: SessionTopEffort? {
        guard let runSettings, let range = runSettings.contextSizeRange else { return nil }
        let choice = runSettings.contextSizeChoice
        let steps = ContextSizeChoices.ladderSteps(range: range, current: choice)
        guard !steps.isEmpty else { return nil }
        // Under Auto Aviary picks the size; the steps show the window the run reports.
        if isAuto, choice?.kind != .number {
            let level = usedWindow.flatMap { ContextSizeChoices.ladderLevel(Int($0), steps: steps) }
            return SessionTopEffort(level: level, count: steps.count, word: "Auto")
        }
        let step = ContextSizeChoices.ladderStep(choice, steps: steps)
        var options: [(id: String, title: String)] = [
            ("default", ContextSizeChoices.agentDefaultTitle)
        ]
        if runSettings.canLetAviaryDecideContextSize {
            options.append(("auto", ContextSizeChoices.aviaryDecidesTitle))
        }
        options += steps.map { (String($0), SessionText.tokens(Int64($0))) }
        if case .tokens(let n) = choice, !steps.contains(n) {
            options.append((String(n), SessionText.tokens(Int64(n))))
        }
        let picker =
            runSettings.canSaveContextSize
            ? SettingsPicker(
                options: options,
                selection: choice.map(ContextSizeChoices.pickerId) ?? "default",
                onPick: { id in
                    guard let new = ContextSizeChoices.choice(pickerId: id) else { return }
                    Task { await runSettings.saveContextSizeChoice(new) }
                }) : nil
        return SessionTopEffort(
            level: step.level, count: steps.count, word: step.word, picker: picker)
    }

    /// The model the run uses, short: the one Auto chose, else the one the events name.
    private var shownModel: String? {
        (autoPick?.model ?? reportedModel).map(ModelName.short)
    }

    /// Where the Model picker's list came from, with the reason in a tooltip, and Refresh,
    /// which asks the agent again (plan ruling I1).
    private func modelListRow(_ list: AgentModelList) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Text(
                verbatim: SessionSettingsText.modelListKey + ": "
                    + SessionSettingsText.modelListCaption(list)
            )
            .avStyle("caption")
            .foregroundStyle(Color.av.textTertiary)
            .help(SessionSettingsText.modelListReason(list.source))
            .accessibilityHint(SessionSettingsText.modelListReason(list.source))
            Spacer(minLength: Tokens.Spacing.xs)
            Button(SessionSettingsText.modelListRefresh) {
                Task { await model.loadModelList(refresh: true) }
            }
            .buttonStyle(.chip)
            .disabled(model.isReadingModelList)
            .accessibilityLabel("Refresh the model list")
        }
    }

    private var enteringOther: Binding<Bool> {
        Binding(
            get: { model.isEnteringOtherModel },
            set: { if !$0 { model.cancelOtherModel() } })
    }
}

/// The Session settings part of the right panel: the texts come from `SessionSettingsText`, the
/// changes go through `SessionSettingsModel`. A picker shows the run's own value until the
/// daemon has answered and the policy was read again. The Model and Effort rows sit in the top
/// block (`SessionTopBlock`); the rest sits in closed groups (ruling G11).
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

    /// The titles of the closed groups. Spec is silent: new words, after the Settings tab's
    /// own groups.
    static let runGroup = "Run"
    static let networkGroup = "Network"
    static let agentGroup = "Agent"

    var body: some View {
        if let policy = model.policy {
            panel(policy)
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
            Text(verbatim: error)
                .avStyle("caption")
                .foregroundStyle(Color.av.errorWord)
        }
    }

    private func panel(_ policy: RunPolicyReply) -> some View {
        let lines = SessionSettingsText.lines(policy).filter {
            $0.key != SessionSettingsText.modelKey && $0.key != SessionSettingsText.effortKey
        }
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
            hostInput: $model.hostInput,
            onAllow: { Task { await model.addHost() } },
            onRemove: { ids in Task { await model.remove(ruleIds: ids) } },
            openModeNote: policy.networkMode == .open ? SessionSettingsText.openModeRow : nil,
            onAllowAll: model.canAllowAll ? { model.allowAllHosts() } : nil,
            onAllowRegistries: model.canAllowRegistries
                ? { Task { await model.allowPackageRegistries() } } : nil,
            groups: Self.groups(lines: lines, policy: policy, ruleCount: rules.count),
            leadingGroup: leadingGroup, openGroups: $openGroups
        )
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
            policy.networkMode != .allowlist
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
        if !model.canSwitchNetwork {
            out[SessionSettingsText.networkKey] = SessionSettingsText.networkFixed
        }
        if policy.agentPermissionsFixedByOpenMode {
            out[SessionSettingsText.permissionsKey] = SessionSettingsText.permissionsFixed
        } else if model.canSetPermissions {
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
        if model.canSwitchNetwork {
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
                .aviaryField()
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
                .foregroundStyle(Color.av.textSecondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.cancelOtherModel() }
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await model.submitOtherModel() } }
                    .buttonStyle(.primaryPill)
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
