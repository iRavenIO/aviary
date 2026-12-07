import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The run's Settings tab (rulings L1 and L6 of the wave 12 plan of M5): the run's settings in
/// groups, each with its value, the level it came from and, where it can be saved for the
/// project, a control. A save holds from the next start or Resume.
struct RunSettingsTab: View {
    let model: RunSettingsModel
    let choices: RunSettingChoices
    /// The open panel of "Add folder…"; tests pass a fake.
    let picker: any FolderPicking
    /// The run's events, oldest first: the live states of the forwarded ports come from them.
    let events: [Event]
    /// Whether the field behind "Other" of the Model picker is open (task G-6).
    @State private var otherModelShown = false

    /// With no countries in `choices`, the picker offers those of the app's map data.
    init(
        model: RunSettingsModel, choices: RunSettingChoices = RunSettingChoices(),
        picker: any FolderPicking = OpenPanelFolderPicker(), events: [Event] = []
    ) {
        self.model = model
        var choices = choices
        if choices.countries.isEmpty, let map = GeoDataLoader.shared?.map {
            choices.countries = RunSettingCountries.list(map: map)
        }
        self.choices = choices
        self.picker = picker
        self.events = events
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(RunSettingsText.header)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: model.runId) { await model.load() }
        // A golden image failure rises from the bottom (owner's request, 6 December 2026).
        .toast(model.goldenError, token: model.goldenFailures)
        .sheet(isPresented: $otherModelShown) {
            RunSettingsOtherModelForm(model: model, isShown: $otherModelShown)
        }
    }

    @ViewBuilder private var content: some View {
        if let error = model.loadError, !model.isLoaded {
            Text(verbatim: error)
                .avStyle("body")
                .foregroundStyle(Color.av.errorWord)
        } else if !model.isLoaded {
            Text(RunSettingsText.loading)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
        } else {
            let sections = model.sections(choices: choices)
            AvScroll {
                VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                    // Short cards share a row, two or three by the width (owner's request,
                    // 7 December 2026); a card with a list of rules keeps the full width.
                    LazyVGrid(
                        columns: [
                            GridItem(
                                .adaptive(minimum: Self.cardMinWidth), spacing: Tokens.Spacing.l,
                                alignment: .top)
                        ],
                        alignment: .leading, spacing: Tokens.Spacing.l
                    ) {
                        ForEach(sections.filter { !Self.isWide($0) }) { section in
                            sectionView(section)
                        }
                    }
                    ForEach(sections.filter(Self.isWide)) { section in
                        sectionView(section)
                    }
                }
                .padding(.bottom, Tokens.Spacing.l)
            }
        }
    }

    private func sectionView(_ section: RunSettingSection) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(section.group.rawValue)
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                if section.group == .folders { projectFolderRow }
                ForEach(section.items) { item in itemView(item) }
                if section.group == .image, model.showsGoldenRow { goldenRow }
                if section.group == .folders {
                    Text(RunSettingsText.foldersNote)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                }
                ForEach(Self.notes(for: section.group), id: \.self) { note in
                    Text(verbatim: note)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Tokens.Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        }
    }

    /// The narrowest a card in the grid gets before the grid drops a column.
    static let cardMinWidth: CGFloat = 400

    /// A card that keeps the full width: it holds a list of rules or folders.
    static func isWide(_ section: RunSettingSection) -> Bool {
        section.group == .firewall || section.group == .ports || section.group == .folders
            || section.items.contains {
                if case .list = $0.control { return true }
                return $0.control == .folders
            }
    }

    /// The fixed texts under the Firewall and Ports groups (rulings M1, M6, M7, M9).
    static func notes(for group: RunSettingGroup) -> [String] {
        switch group {
        case .firewall:
            [
                RunSettingsText.firewallNote, RunSettingsText.bypassNote,
                NetworkMapText.credit, RunSettingsText.nextStart,
            ]
        case .ports: [RunSettingsText.portsNote, RunSettingsText.nextStart]
        default: []
        }
    }

    private var projectFolderRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            name(RunSettingsText.projectFolder)
            Text(verbatim: RunSettingsText.middleCut(model.projectPath))
                .font(Font.av(Tokens.textStyle("mono")))
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func itemView(_ item: RunSettingItem) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                name(item.title)
                Text(verbatim: item.value)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                    .help(item.value)
                LevelTag(text: item.level)
                Spacer(minLength: Tokens.Spacing.s)
                control(item)
            }
            if item.control == .folders { folderList }
            if case .list(let kind) = item.control {
                RunSettingListEditor(
                    model: model, key: item.key, title: item.title, kind: kind,
                    entries: kind == .ports
                        ? model.portEntries(events: events)
                        : model.entries(item.key, countries: choices.countries),
                    countries: choices.countries
                )
                .padding(.leading, Self.nameWidth + Tokens.Spacing.s)
            } else if item.key == .ports {
                RunSettingListEditor.readOnlyPorts(model.portEntries(events: events))
                    .padding(.leading, Self.nameWidth + Tokens.Spacing.s)
            }
            ForEach(item.help, id: \.self) { line in
                Text(verbatim: line)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let saved = item.savedNext {
                Text(verbatim: saved)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            if let error = item.error {
                Text(verbatim: error)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.errorWord)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// "Golden image for this project" (premium plan E6c): Newest, None or a tag of this
    /// project and agent. A pick saves at once through `setCustomImageChoice`. A tag is cut in
    /// the middle, with the full value in the help text.
    private var goldenRow: some View {
        let options = model.goldenOptions
        let selection = model.goldenChoice?.rawValue ?? ""
        let current = model.goldenChoice.map(GoldenChoiceText.label) ?? RunSettingsText.notSet
        return VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                name(GoldenChoiceText.title)
                Text(verbatim: current)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(current)
                Spacer(minLength: Tokens.Spacing.s)
                SettingsMenu(
                    GoldenChoiceText.title,
                    picker: SettingsPicker(
                        options: options.map { ($0.rawValue, GoldenChoiceText.label($0)) },
                        selection: selection, unavailable: [],
                        onPick: { id in
                            guard id != selection, let choice = CustomImageChoice(rawValue: id)
                            else { return }
                            Task { await model.saveGoldenChoice(choice) }
                        }),
                    disabled: model.goldenSaving)
            }
            ForEach([GoldenChoiceText.help, GoldenChoiceText.notRead], id: \.self) { line in
                Text(verbatim: line)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func name(_ text: String) -> some View {
        Text(text)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .frame(width: Self.nameWidth, alignment: .leading)
    }

    /// The width of the names column, as in wave 12.
    static let nameWidth: CGFloat = 120

    @ViewBuilder private func control(_ item: RunSettingItem) -> some View {
        let busy = model.savingKey != nil
        switch item.control {
        case .readOnly, .list:
            EmptyView()
        case .picker(let given, let selection):
            let options = item.key == .agentModel ? modelOptions(selection) : given
            let title = options.first { $0.id == selection }?.title ?? item.value
            // Task G-3: a long title is cut, so the value beside it keeps its room.
            SettingsMenu(
                item.title,
                picker: SettingsPicker(
                    options: options.map { ($0.id, $0.title) }, selection: selection,
                    unavailable: Set(options.filter { !$0.available }.map(\.id)),
                    onPick: pick(item.key, selection, options)),
                disabled: busy
            ) {
                Text(verbatim: title)
                    .font(Font.av(Tokens.textStyle("body")))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: Tokens.Panel.valueMaxWidth, alignment: .trailing)
            }
            .help(title)
        case .stepper(let range, let unit, let value, let changed):
            HStack(spacing: Tokens.Spacing.xs) {
                Stepper(
                    value: Binding(get: { value }, set: { model.setDraft(item.key, $0) }),
                    in: range
                ) {
                    Text(verbatim: unit.map { "\(value) \($0)" } ?? "\(value)")
                        .font(Font.av(Tokens.textStyle("mono")))
                }
                .fixedSize()
                .accessibilityLabel(item.title)
                Button(RunSettingsText.save) { Task { await model.saveDraft(item.key) } }
                    .buttonStyle(.secondaryPill)
                    .disabled(busy || !changed)
            }
        case .folders:
            Button(RunSettingsText.addFolder) {
                Task { await model.addFolders(using: picker) }
            }
            .buttonStyle(.secondaryPill)
            .disabled(busy || model.projectFolders.count >= ProjectSettingLimits.maxVolumes)
        }
    }

    /// A pick saves at once; the picker shows the saved value after the rows are read again.
    /// A value the daemon marks unavailable is never saved.
    private func pick(_ key: RunSettingKey, _ selection: String, _ options: [RunSettingOption])
        -> (String) -> Void
    {
        { id in
            if key == .agentModel, id == SessionSettingsText.otherModelId {
                otherModelShown = true
                return
            }
            guard id != selection,
                options.first(where: { $0.id == id })?.available ?? true
            else { return }
            Task { await model.save(key, value: id.isEmpty ? nil : id) }
        }
    }

    /// Task G-6: the Model picker offers the session panel's list from the one function,
    /// "Other" included; "Other" opens the field of `RunSettingsOtherModelForm`.
    private func modelOptions(_ selection: String) -> [RunSettingOption] {
        SessionSettingsText.modelOptions(
            entries: choices.models, current: selection.isEmpty ? nil : selection
        )
        .map { RunSettingOption(id: $0.id, title: $0.title) }
    }

    /// The project's further folders, one per line, each with Remove.
    @ViewBuilder private var folderList: some View {
        let folders = model.projectFolders
        if folders.isEmpty {
            Text(RunSettingsText.noFolders)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
        } else {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                ForEach(folders, id: \.self) { path in
                    HStack(spacing: Tokens.Spacing.s) {
                        Text(verbatim: RunSettingsText.middleCut(path))
                            .font(Font.av(Tokens.textStyle("mono")))
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Tokens.Spacing.s)
                        Button(RunSettingsText.removeFolder) {
                            Task { await model.removeFolder(path) }
                        }
                        .buttonStyle(.chip)
                        .disabled(model.savingKey != nil)
                        .accessibilityLabel("Remove \(path)")
                    }
                }
            }
            .padding(.leading, Self.nameWidth + Tokens.Spacing.s)
        }
    }
}

/// The quiet tag of the level a value came from. The Context tab draws it too.
struct LevelTag: View {
    let text: String

    var body: some View {
        Text(text)
            .avStyle("caption")
            .foregroundStyle(Color.av.textTertiary)
            .padding(.horizontal, Tokens.Spacing.xs)
            .overlay(Capsule().strokeBorder(Color.av.separator, lineWidth: 1))
            .fixedSize()
            .accessibilityLabel("From \(text)")
    }
}

/// The open panel for folders: folders only, several at once. It answers the chosen paths; the
/// daemon reads the folders.
struct OpenPanelFolderPicker: FolderPicking {
    func pickFolders() async -> [String] {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = "Add"
        panel.message = "Choose folders the run can read."
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.map { $0.path(percentEncoded: false) }
    }
}

/// The notice of a changed Mac copy (ruling L7), above the tab's content like the drop line.
struct MacCopyNoticeLine: View {
    let notice: MacCopyNotice
    @State private var expanded: Bool

    init(notice: MacCopyNotice, expanded: Bool = false) {
        self.notice = notice
        self._expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: notice.line)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                if !notice.paths.isEmpty {
                    Button(expanded ? MacCopyNotice.hideFiles : MacCopyNotice.showFiles) {
                        expanded.toggle()
                    }
                    .buttonStyle(.plain)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.accent)
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(notice.paths.enumerated()), id: \.offset) { _, path in
                        Text(verbatim: path)
                            .font(Font.av(Tokens.textStyle("mono")))
                            .foregroundStyle(Color.av.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let more = notice.moreLine {
                        Text(verbatim: more)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                    }
                }
            }
        }
    }
}

/// The small form behind "Other" in the Settings tab's Model picker (task G-6): the session
/// panel's form, saved for the project. The name is checked with the daemon's pattern before it
/// is sent; a failed check or a refusal shows as one sentence and the form stays open.
struct RunSettingsOtherModelForm: View {
    let model: RunSettingsModel
    @Binding var isShown: Bool
    @State private var input = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text(SessionSettingsText.otherModelTitle)
                .avStyle("title")
            TextField(SessionSettingsText.otherModelPrompt, text: $input)
                .aviaryField()
                .onSubmit { Task { await submit() } }
                .accessibilityLabel("Model name")
            if let error {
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
                Button("Cancel", role: .cancel) { isShown = false }
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await submit() } }
                    .buttonStyle(.primaryPill)
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        model.savingKey != nil
                            || input.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(Tokens.Spacing.l)
        .frame(width: 340)
    }

    private func submit() async {
        guard model.savingKey == nil else { return }
        switch SessionSettingsModel.check(modelName: input) {
        case .invalid(let reason):
            error = reason
        case .valid(let name):
            error = nil
            await model.save(.agentModel, value: name)
            if let refused = model.rowErrors[.agentModel] {
                error = refused
                return
            }
            isShown = false
        }
    }
}
