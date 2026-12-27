import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The run's Settings tab: the run's settings in
/// groups, one card each under another. A row says its name, the level the value came from and the
/// value once: as a control where it can be saved for the project, else as a word. A save holds from
/// the next start or Resume, which the first line says for all.
struct RunSettingsTab: View {
    @Environment(\.closedKeys) private var closed
    let model: RunSettingsModel
    let choices: RunSettingChoices
    /// The open panel of "Add folder…"; tests pass a fake.
    let picker: any FolderPicking
    /// The run's events, oldest first: the live states of the forwarded ports come from them.
    let events: [Event]
    @Environment(\.dialogWords) private var words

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
        VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
            Text(verbatim: words(RunSettingsText.header))
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: model.runId) { await model.load() }
        // A golden image failure rises from the bottom.
        .toast(model.goldenError, token: model.goldenFailures)
    }

    @ViewBuilder private var content: some View {
        if let error = model.loadError, !model.isLoaded {
            ProblemStateView(
                .failed, title: RunSettingsText.loadFailed,
                message: error == RunSettingsText.loadFailed
                    ? "Reading changes nothing: the settings stay as they are." : error,
                actionTitle: "Try again", action: { Task { await model.load() } }
            )
            .fillsPage()
        } else if !model.isLoaded {
            LoadingStateView(sentence: RunSettingsText.loading, shape: .rows(6))
                .frame(maxHeight: .infinity)
        } else {
            AvScroll {
                VStack(alignment: .leading, spacing: Tokens.Spacing.cardGap) {
                    ForEach(model.sections(choices: choices)) { sectionView($0) }
                }
                .frame(maxWidth: Self.columnWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, Tokens.Spacing.xl)
            }
        }
    }

    private func sectionView(_ section: RunSettingSection) -> some View {
        SectionCard(words(section.group.rawValue)) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                if section.group == .folders { projectFolderRow }
                ForEach(section.items) { item in itemView(item) }
                if section.group == .image, model.showsGoldenRow {
                    if let lock = closed.off(.customImages) {
                        ClosedValue(lock.value, note: lock.by)
                    } else {
                        goldenRow
                    }
                }
                let notes = Self.notes(for: section.group)
                if !notes.isEmpty {
                    VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                        ForEach(notes, id: \.self) { note($0) }
                    }
                }
            }
        } accessory: {
            EmptyView()
        }
    }

    /// The one column of cards is at most this wide, so a control stays near its label.
    static let columnWidth = 720.0
    /// One width for every menu and field beside a label.
    static let controlWidth = 224.0

    /// The fixed texts under the Firewall and Ports groups.
    static func notes(for group: RunSettingGroup) -> [String] {
        switch group {
        case .firewall:
            [
                RunSettingsText.firewallNote, RunSettingsText.bypassNote,
                NetworkMapText.credit,
            ]
        case .ports: [RunSettingsText.portsNote]
        case .folders: [RunSettingsText.foldersNote]
        default: []
        }
    }

    private var projectFolderRow: some View {
        line(RunSettingsText.projectFolder) {
            value(Formatting.homePath(RunSettingsText.middleCut(model.projectPath)), style: "mono")
                .help(model.projectPath)
        }
        .frame(minHeight: Tokens.Control.height)
    }

    /// One setting: its name and the level its value came from, and at the right the control, which
    /// shows the value, or the value alone. What does not fit in one line stands below.
    @ViewBuilder private func itemView(_ item: RunSettingItem) -> some View {
        if item.locked {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                line(item.title, level: item.level) { EmptyView() }
                ClosedValue(item.value, note: item.policyText ?? ClosedKeys.unnamedPolicy)
            }
        } else {
            openItem(item)
        }
    }

    private func openItem(_ item: RunSettingItem) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            line(item.title, level: item.level) {
                control(item)
            }
            if item.control == .folders { folderList }
            if case .list(let kind) = item.control {
                RunSettingListEditor(
                    model: model, key: item.key, title: item.title, kind: kind,
                    entries: kind == .ports
                        ? model.portEntries(events: events)
                        : model.entries(item.key, countries: choices.countries),
                    countries: choices.countries)
            } else if item.key == .ports {
                RunSettingListEditor.readOnlyPorts(model.portEntries(events: events))
            }
            if let policy = item.policyText { note(policy) }
            ForEach(item.help, id: \.self) { note($0) }
            // The control shows what the project has saved; with a refusal or another saved value the
            // person must see what this run really has.
            if let error = item.error {
                ResultLine(text: words(error), tone: .failure)
            }
            if let value = Self.runValue(item) { note(value) }
        }
    }

    /// What this run has, where the control may show something else: another value is saved for the
    /// next start, or a save was refused.
    static func runValue(_ item: RunSettingItem) -> String? {
        guard item.savedNext != nil || item.error != nil else { return nil }
        return RunSettingsText.usesNow(
            item.value.components(separatedBy: ", ").map(Formatting.homePath)
                .joined(separator: ", "))
    }

    private func line<Control: View>(
        _ title: String, level: String? = nil, locked: Bool = false, lockText: String? = nil,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: Tokens.Spacing.m) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: words(title))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let level { LevelTag(text: level) }
                if locked {
                    LineIcon("lock")
                        .foregroundStyle(Color.av.textSecondary)
                        .accessibilityHidden(false)
                        .accessibilityLabel("Locked by policy")
                        .help(lockText ?? "Locked by policy")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control()
        }
        .frame(minHeight: Tokens.Control.height)
    }

    /// A value without a control, at the right as a control is.
    private func value(_ text: String, style: String = "body") -> some View {
        Text(verbatim: text)
            .avStyle(style)
            .foregroundStyle(Color.av.textPrimary)
            .lineLimit(2)
            .truncationMode(.middle)
            .multilineTextAlignment(.trailing)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: words(text))
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "Golden image for this project": Newest, None or a tag of this
    /// project and agent. A pick saves at once through `setCustomImageChoice`. A tag is cut in
    /// the middle, with the full value in the help text.
    private var goldenRow: some View {
        let options = model.goldenOptions
        let selection = model.goldenChoice?.rawValue ?? ""
        let current = model.goldenChoice.map(GoldenChoiceText.label) ?? RunSettingsText.notSet
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            line(GoldenChoiceText.title) {
                menu(
                    GoldenChoiceText.title, value: current,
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
            ForEach([GoldenChoiceText.help, GoldenChoiceText.notRead], id: \.self) { note($0) }
        }
    }

    private func menu(_ title: String, value: String, picker: SettingsPicker, disabled: Bool)
        -> some View
    {
        SettingsMenu(title, picker: picker, disabled: disabled, fills: true) {
            Text(verbatim: value)
                .avStyle("body")
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: Self.controlWidth)
        .help(value)
    }

    @ViewBuilder private func control(_ item: RunSettingItem) -> some View {
        let busy = model.savingKey != nil
        switch item.control {
        case .readOnly:
            if item.key == .ports { EmptyView() } else { value(item.value).help(item.value) }
        case .list:
            EmptyView()
        case .picker(let options, let selection):
            menu(
                item.title,
                value: options.first { $0.id == selection }?.title ?? item.value,
                picker: SettingsPicker(
                    options: options.map { ($0.id, $0.title) }, selection: selection,
                    unavailable: Set(options.filter { !$0.available }.map(\.id)),
                    onPick: pick(item.key, selection, options)),
                disabled: busy)
        case .stepper(let range, let unit, let value, let changed):
            HStack(spacing: Tokens.Spacing.s) {
                Stepper(
                    value: Binding(get: { value }, set: { model.setDraft(item.key, $0) }),
                    in: range
                ) {
                    Text(verbatim: unit.map { "\(value) \($0)" } ?? "\(value)")
                        .avStyle("body")
                        .monospacedDigit()
                        .foregroundStyle(Color.av.textPrimary)
                }
                .fixedSize()
                .accessibilityLabel(item.title)
                Button(words(RunSettingsText.save)) { Task { await model.saveDraft(item.key) } }
                    .buttonStyle(.secondaryPill)
                    .disabled(busy || !changed)
            }
            .fixedSize()
        case .toggle(let isOn):
            // The title stands at the left of the row, so the switch draws no words of its own.
            Toggle(
                isOn: Binding(
                    get: { isOn },
                    set: { value in
                        Task { await model.save(item.key, value: value ? "true" : "false") }
                    })
            ) { EmptyView() }
            .toggleStyle(.aviary)
            .accessibilityLabel(item.title)
            .disabled(busy)
        case .folders:
            Button(words(RunSettingsText.addFolder)) {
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
            guard id != selection,
                options.first(where: { $0.id == id })?.available ?? true
            else { return }
            Task { await model.save(key, value: id.isEmpty ? nil : id) }
        }
    }

    /// The project's further folders, one per line, each with Remove.
    @ViewBuilder private var folderList: some View {
        let folders = model.projectFolders
        if folders.isEmpty {
            note(RunSettingsText.noFolders)
        } else {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                ForEach(folders, id: \.self) { path in
                    HStack(spacing: Tokens.Spacing.s) {
                        Text(verbatim: Formatting.homePath(RunSettingsText.middleCut(path)))
                            .avStyle("mono")
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(path)
                        Button(words(RunSettingsText.removeFolder)) {
                            Task { await model.removeFolder(path) }
                        }
                        .buttonStyle(.secondaryPill)
                        .fixedSize()
                        .disabled(model.savingKey != nil)
                        .accessibilityLabel("Remove \(path)")
                    }
                }
            }
        }
    }
}

/// The quiet tag of the level a value came from. The Context tab draws it too.
struct LevelTag: View {
    let text: String

    var body: some View {
        OriginBadge(word: text, spoken: "From \(text)")
            .fixedSize()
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

/// The notice of a changed Mac copy, above the tab's content like the drop line.
/// It also says how many files the run took from the Mac, and lists the files
/// changed on both sides, each with "Keep the agent's" (no action) and "Take the Mac's".
struct MacCopyNoticeLine: View {
    let notice: MacCopyNotice
    /// Takes the Mac's version of one path; returns a plain sentence when it failed.
    let onTake: (@MainActor (String) async -> String?)?
    @State private var expanded: Bool
    /// The conflicts the person answered here: kept for the agent, or taken.
    @State private var answered: Set<String> = []
    @State private var failure: String?

    init(
        notice: MacCopyNotice, expanded: Bool = false,
        onTake: (@MainActor (String) async -> String?)? = nil
    ) {
        self.notice = notice
        self.onTake = onTake
        self._expanded = State(initialValue: expanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            if let synced = notice.syncedLine {
                Text(verbatim: synced)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
            }
            if let incomplete = notice.incompleteLine {
                Text(verbatim: incomplete)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            conflictList
            if notice.count > 0 { changedLine }
        }
    }

    @ViewBuilder private var conflictList: some View {
        let open = notice.conflicts.filter { !answered.contains($0) }
        if !open.isEmpty {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                Text(verbatim: MacCopyNotice.conflictsTitle)
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                ForEach(open, id: \.self) { path in
                    HStack(spacing: Tokens.Spacing.s) {
                        Text(verbatim: RunSettingsText.middleCut(path))
                            .font(Font.av(Tokens.textStyle("mono")))
                            .foregroundStyle(Color.av.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(path)
                        Spacer(minLength: Tokens.Spacing.s)
                        Button(MacCopyNotice.keepAgents) { answered.insert(path) }
                            .buttonStyle(.secondaryPill)
                            .accessibilityLabel("\(MacCopyNotice.keepAgents) version of \(path)")
                        if let onTake {
                            Button(MacCopyNotice.takeMacs) {
                                Task {
                                    failure = await onTake(path)
                                    if failure == nil { answered.insert(path) }
                                }
                            }
                            .buttonStyle(.secondaryPill)
                            .accessibilityLabel("\(MacCopyNotice.takeMacs) version of \(path)")
                        }
                    }
                }
                if let failure {
                    Text(verbatim: failure)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
        }
    }

    private var changedLine: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.s) {
                Text(verbatim: notice.line)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if !notice.paths.isEmpty {
                    Button(expanded ? MacCopyNotice.hideFiles : MacCopyNotice.showFiles) {
                        expanded.toggle()
                    }
                    .buttonStyle(.plain)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.link)
                }
            }
            if expanded {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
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
