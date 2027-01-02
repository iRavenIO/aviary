import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The New Run sheet (remaining tasks, group N): what the agent should
/// do, then the folder, the agent, the network and the files; under "More" the other run-level
/// overrides of `aviary run`. Each override stays at "Default" (not sent) until the person picks a
/// value. What makes the run less safe is said above the buttons, never only inside "More". The
/// daemon judges the request; its refusal shows in the sheet.
struct NewRunSheet: View {
    let agents: [NewRunAgent]
    /// The daemon's refusal of the last Start, or nil.
    let errorText: String?
    let busy: Bool
    /// Where the last choices of each folder are kept.
    var defaults: UserDefaults = .standard
    let onStart: (NewRunChoice) -> Void
    let onCancel: () -> Void
    let signInNeeded: Bool
    let onOpenAccount: () -> Void
    /// What to say about the SSH key of a folder before the run starts.
    let sshNotice: (String) async -> String?
    /// The clusters of the person. Nil: the sheet is for this Mac only.
    let places: PlacesModel?
    /// Which sign-in of an agent pays for a run on a cluster, in one sentence.
    let signInNote: (String) async -> String?

    @Environment(\.closedKeys) private var closed
    @AppStorage(AppPresence.openAtLoginKey) private var openAtLogin = false
    @State private var choice: NewRunChoice
    @State private var moreShown: Bool
    @State private var cpusText = ""
    @State private var memoryText = ""
    @State private var modelText = ""
    @State private var sshText: String?
    @State private var signInText: String?
    /// The folder whose Direct mount waits for the person's confirmation.
    @State private var confirmingFolder: String?
    @FocusState private var taskFocused: Bool
    @FocusState private var hostsFocused: Bool
    @Environment(\.dialogWords) private var words
    @Environment(\.avStaticLayout) private var staticLayout

    static let width: CGFloat = 560
    static let scrollBarRoom = Tokens.Spacing.l
    /// One width for every menu and field beside a label.
    static let controlWidth = 280.0
    /// The most height of the sheet: that of the least window.
    static let mostHeight = SidebarLayout.windowMinHeight
    /// The title of a choice that is not sent.
    static let defaultTitle = "Default"

    init(
        agents: [NewRunAgent], choice: NewRunChoice = NewRunChoice(), errorText: String? = nil,
        busy: Bool = false, moreShown: Bool = false, defaults: UserDefaults = .standard,
        onStart: @escaping (NewRunChoice) -> Void, onCancel: @escaping () -> Void,
        signInNeeded: Bool = false, onOpenAccount: @escaping () -> Void = {},
        sshNotice: @escaping (String) async -> String? = { _ in nil },
        places: PlacesModel? = nil,
        signInNote: @escaping (String) async -> String? = { _ in nil }
    ) {
        self.agents = agents
        self.errorText = errorText
        self.busy = busy
        self.defaults = defaults
        self.onStart = onStart
        self.onCancel = onCancel
        self.signInNeeded = signInNeeded
        self.onOpenAccount = onOpenAccount
        self.sshNotice = sshNotice
        self.places = places
        self.signInNote = signInNote
        var first = choice
        if first.agentId == nil { first.agentId = agents.first?.id }
        _choice = State(initialValue: first)
        _moreShown = State(initialValue: moreShown)
        _cpusText = State(initialValue: choice.cpus.map(String.init) ?? "")
        _memoryText = State(initialValue: choice.memory ?? "")
        _modelText = State(initialValue: choice.model ?? "")
    }

    private var agent: NewRunAgent? { agents.first { $0.id == choice.agentId } }

    var body: some View {
        // Higher than the least window, the fields scroll; the warnings and the buttons stay in view.
        CappedHeight(most: staticLayout ? .infinity : Self.mostHeight) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
                Text(verbatim: words("New Run"))
                    .avStyle("dialogTitle")
                    .layoutPriority(1)
                    .foregroundStyle(Color.av.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                ScrollViewReader { scroll in
                    AvScroll {
                        // The ring of the keyboard focus reaches past a field.
                        form.padding(Tokens.Spacing.xs)
                            .padding(.trailing, Self.scrollBarRoom)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    // The rows that open stand below what the sheet can show.
                    .onChange(of: moreShown, initial: true) { _, shown in
                        guard shown else { return }
                        DispatchQueue.main.async { scroll.scrollTo(Self.moreRow, anchor: .top) }
                    }
                }
                .padding(-Tokens.Spacing.xs)
                // The scroll bar stands in the margin of the sheet, beside the fields.
                .padding(.trailing, -Self.scrollBarRoom)
                if signInNeeded {
                    NoticeCard(
                        title: AccountText.signInRequired, symbol: "person.crop.circle",
                        tone: Color.av.degraded
                    ) {
                        Button(words("Open Account"), action: onOpenAccount)
                            .buttonStyle(.primaryPill)
                    }
                    .layoutPriority(1)
                }
                footer.layoutPriority(1)
            }
            .padding(Tokens.Spacing.xl)
            .frame(width: Self.width, alignment: .leading)
        }
        .background(Color.av.bgPopover)
        .onAppear { taskFocused = true }
        .sheet(
            isPresented: Binding(
                get: { confirmingFolder != nil }, set: { if !$0 { confirmingFolder = nil } })
        ) {
            DirectShareConfirmView(
                folder: confirmingFolder ?? "",
                onConfirm: {
                    if let folder = confirmingFolder {
                        DirectShareConfirmation.remember(folder: folder, in: defaults)
                    }
                    confirmingFolder = nil
                    onStart(choice.without(closed))
                },
                onCancel: { confirmingFolder = nil })
        }
    }

    /// What makes the run less safe, in the order of the fields. It stands outside of what scrolls.
    static func warnings(_ remembered: NewRunChoice, under closed: ClosedKeys = ClosedKeys())
        -> [String]
    {
        let choice = remembered.standing(under: closed)
        return (choice.opensNetwork ? [NewRunChoice.openNetworkWarning] : [])
            + (choice.placeId != nil && choice.liveFolder == true ? [RunPlaceText.liveWarning] : [])
            + (DirectShareConfirmation.impliesDirect(choice)
                ? [DirectShareConfirmation.caption] : [])
            + (choice.runsAsRoot ? [NewRunChoice.rootWarning] : [])
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            ForEach(Self.warnings(choice, under: closed), id: \.self) { warning($0) }
            if let errorText { warning(errorText) }
            buttons
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xl) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                Text(verbatim: words(Self.taskTitle))
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                // Return is a new line here; Command-Return starts the run.
                TextEditor(text: $choice.task)
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .scrollContentBackground(.hidden)
                    .focused($taskFocused)
                    .padding(Tokens.Spacing.s)
                    .frame(height: Self.taskHeight)
                    .overlay(alignment: .topLeading) {
                        if choice.task.isEmpty {
                            Text(verbatim: words(Self.taskPrompt))
                                .avStyle("body")
                                .foregroundStyle(Color.av.textTertiary)
                                .padding(.vertical, Tokens.Spacing.s)
                                // The text of an editor begins a little inside of it.
                                .padding(.horizontal, Tokens.Spacing.m)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .fieldFrame(focused: taskFocused)
                    .accessibilityLabel(Self.taskTitle)
            }
            // One grid, so the labels and the fields of both groups stand in the same two columns.
            Grid(
                alignment: .leadingFirstTextBaseline, horizontalSpacing: Tokens.Spacing.m,
                verticalSpacing: Tokens.Spacing.m
            ) {
                mainRows
                GridRow { moreButton.id(Self.moreRow).gridCellColumns(2) }
                if moreShown { moreRows }
            }
        }
    }

    // Room for four lines.
    private static let taskHeight = 80.0
    private static let moreRow = "more"
    static let taskTitle = "What should the agent do?"
    static let taskPrompt = "For example: fix the rounding error in the checkout total"

    /// The control of a key, or the value and who closed it.
    @ViewBuilder private func closable<Control: View>(
        _ key: String, @ViewBuilder control: () -> Control
    ) -> some View {
        if let lock = closed[key] {
            ClosedValue(lock.value, note: lock.by)
                .frame(width: Self.controlWidth, alignment: .leading)
        } else {
            control()
        }
    }

    @ViewBuilder private var mainRows: some View {
        row("Folder") { folderButton }
            .task(id: choice.folder) {
                sshText = nil
                if let folder = choice.folder { sshText = await sshNotice(folder) }
            }
        if let sshText, !onCluster { NoteLine(text: sshText, kind: .warning) }
        if let places { placeRows(places) }
        row("Agent") {
            menu(
                "Agent", agents.map { ($0.id, $0.title) }, selection: choice.agentId ?? "",
                pick: pickAgent)
        }
        row("Network") {
            closable(NewRunChoice.Key.network) {
                optionMenu(
                    "Network",
                    SessionSettingsText.networkModes.map {
                        ($0, SessionSettingsText.networkModeOption($0, agent: agent?.title))
                    },
                    selection: $choice.networkMode)
            }
        }
        if choice.networkMode == nil, choice.profile == nil, closed[NewRunChoice.Key.network] == nil
        {
            wide { note(Self.networkNote) }
        }
        if choice.hostsStandWithNetwork { hostsRow }
        if onCluster { clusterFilesRows } else { filesRows }
    }

    private var onCluster: Bool { choice.placeId != nil }

    @ViewBuilder private var filesRows: some View {
        row("Files") {
            closable(NewRunChoice.Key.files) {
                optionMenu(
                    "Files", FilesystemMode.allCases.map { ($0, RunSettingsText.filesTitle($0)) },
                    selection: $choice.filesystemMode)
            }
        }
        if choice.filesystemMode == nil, choice.profile == nil,
            closed[NewRunChoice.Key.files] == nil
        {
            wide { note(Self.filesNote) }
        }
    }

    /// What "Default" gives (`SecurityProfile.builtInDefault` of the daemon).
    static let networkNote =
        "Default follows your settings and the project's. Without one, the network is open."
    static let filesNote =
        "Default follows your settings and the project's. Without one, the agent works in a copy."

    /// Opens and closes the other choices.
    private var moreButton: some View {
        Button {
            moreShown.toggle()
        } label: {
            HStack(spacing: Tokens.Spacing.s) {
                Image(systemName: moreShown ? "chevron.down" : "chevron.right")
                    .frame(width: Tokens.Spacing.l)
                    .accessibilityHidden(true)
                Text(verbatim: words("More"))
            }
        }
        .buttonStyle(.secondaryPill)
        .accessibilityLabel("More choices")
        .accessibilityValue(moreShown ? "Open" : "Closed")
    }

    private func start() {
        if DirectShareConfirmation.needsConfirmation(
            choice.standing(under: closed), defaults: defaults)
        {
            confirmingFolder = choice.folder
        } else {
            onStart(choice.without(closed))
        }
    }

    // MARK: A cluster

    private static let addPlace = "+"

    @ViewBuilder private func placeRows(_ places: PlacesModel) -> some View {
        row("Runs on") {
            menu(
                "Runs on",
                [("", RunPlaceText.thisMac)] + places.places.map { ($0.id, Self.title($0)) }
                    + [(Self.addPlace, RunPlaceText.add)],
                selection: choice.placeId ?? ""
            ) { id in
                if id == Self.addPlace {
                    addCluster(places)
                } else {
                    choice.placeId = id.isEmpty ? nil : id
                }
            }
        }
        .task {
            await places.load()
            dropGonePlace(places)
        }
        .onChange(of: choice.placeId) { dropGonePlace(places) }
        if let text = places.errorText { NoteLine(text: text, kind: .warning) }
        if onCluster {
            wide {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    note(RunPlaceText.preview)
                    if let signInText { note(signInText) }
                }
            }
            .task(id: choice.agentId) {
                signInText = nil
                if let agent = choice.agentId { signInText = await signInNote(agent) }
            }
            row("Level") {
                menu(
                    "Level",
                    RunLevel.allCases.reversed().map { ($0.rawValue, RunPlaceText.levelTitle($0)) },
                    selection: (choice.level ?? .vm).rawValue
                ) { choice.level = RunLevel(rawValue: $0) }
            }
            wide { note(RunPlaceText.levelNote(choice.level ?? .vm)) }
        }
    }

    /// A kept choice can name a cluster that the person removed.
    private func dropGonePlace(_ places: PlacesModel) {
        if places.isLoaded, !places.places.contains(where: { $0.id == choice.placeId }) {
            choice.placeId = nil
        }
    }

    static func title(_ place: RunPlace) -> String { EventRows.safe(place.name, limit: 64) }

    @ViewBuilder private var clusterFilesRows: some View {
        row("Files") {
            closable(NewRunChoice.Key.files) {
                menu(
                    "Files", [("", RunPlaceText.copyTitle), ("live", RunPlaceText.liveTitle)],
                    selection: choice.liveFolder == true ? "live" : ""
                ) { choice.liveFolder = $0 == "live" ? true : nil }
            }
        }
        row("SSH key") {
            menu(
                "SSH key", [("", "Not for this run"), ("key", "The run may ask for it")],
                selection: choice.placeSSHKey == true ? "key" : ""
            ) { choice.placeSSHKey = $0 == "key" ? true : nil }
        }
        if choice.placeSSHKey == true { wide { note(RunPlaceText.sshNote) } }
    }

    private func addCluster(_ places: PlacesModel) {
        guard let path = PlacesSection.choosePlaceFile() else { return }
        Task {
            if let new = await places.add(path: path, name: "") { choice.placeId = new.id }
        }
    }

    private var folderButton: some View {
        Button {
            chooseFolder()
        } label: {
            Text(verbatim: choice.folder.map(Self.homeCut) ?? words("Choose a folder\u{2026}"))
                .truncationMode(.middle)
                .aviaryMenuField(fills: true)
        }
        .buttonStyle(.plain)
        .help(choice.folder ?? "")
        .accessibilityLabel("Project folder")
        .accessibilityValue(choice.folder ?? "None")
    }

    /// The path with `~` for the home folder.
    static func homeCut(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    @ViewBuilder private var modelControl: some View {
        if let models = agent?.models, !models.isEmpty {
            optionMenu("Model", models.map { ($0, $0) }, selection: $choice.model)
        } else {
            field("Model", text: $modelText)
                .onChange(of: modelText) { _, text in
                    let trimmed = text.trimmingCharacters(in: .whitespaces)
                    choice.model = trimmed.isEmpty ? nil : trimmed
                }
        }
    }

    @ViewBuilder private var hostsRow: some View {
        if let lock = closed[NewRunChoice.Key.allow] {
            row("Allowed hosts") {
                ClosedValue(lock.value, note: lock.by)
                    .frame(width: Self.controlWidth, alignment: .leading)
            }
        } else {
            hostsEditor
        }
    }

    private var hostsEditor: some View {
        GridRow(alignment: .top) {
            label("Allowed hosts")
                .frame(minHeight: Tokens.Control.height)
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                // One host for each line, so Return is a new line here and does not start the run.
                TextEditor(text: $choice.allowText)
                    .avStyle("mono")
                    .foregroundStyle(Color.av.textPrimary)
                    .scrollContentBackground(.hidden)
                    .focused($hostsFocused)
                    .padding(Tokens.Spacing.s)
                    .frame(height: Self.hostsHeight)
                    .fieldFrame(focused: hostsFocused)
                    .accessibilityLabel("Allowed hosts, one per line")
                note("One host per line, as host or host:port. Added to the project's hosts.")
            }
            .frame(width: Self.controlWidth, alignment: .leading)
        }
    }

    // Room for three hosts.
    private static let hostsHeight = 64.0

    @ViewBuilder private var moreRows: some View {
        row("Model") {
            closable(NewRunChoice.Key.model) { modelControl }
        }
        row("Effort") {
            closable(NewRunChoice.Key.effort) {
                optionMenu(
                    "Effort", (agent?.effortLevels ?? []).map { ($0, $0) },
                    selection: $choice.effort)
            }
        }
        if !choice.hostsStandWithNetwork { hostsRow }
        if !onCluster { localRows }
    }

    /// What only a run on this Mac has.
    @ViewBuilder private var localRows: some View {
        row("User in the VM") {
            closable(NewRunChoice.Key.guestUser) {
                optionMenu(
                    "User in the VM", NewRunChoice.guestUsers.map { ($0, $0) },
                    selection: $choice.guestUser)
            }
        }
        row("Changes") {
            closable(NewRunChoice.Key.changes) {
                optionMenu(
                    "Changes",
                    ChangeApplyMode.allCases.map { ($0, SessionSettingsText.changeApplyMode($0)) },
                    selection: $choice.changeApply)
            }
        }
        row("CPUs") {
            closable(NewRunChoice.Key.cpus) {
                field("CPUs", text: $cpusText)
                    .onChange(of: cpusText) { _, text in
                        let trimmed = text.trimmingCharacters(in: .whitespaces)
                        // A text that is not a number is kept as 0, so Start says why it is off.
                        choice.cpus = trimmed.isEmpty ? nil : (Int(trimmed) ?? 0)
                    }
            }
        }
        row("Memory") {
            closable(NewRunChoice.Key.memory) {
                field("Memory", text: $memoryText, prompt: "Default, or a size such as 8 GB")
                    .onChange(of: memoryText) { _, text in
                        let trimmed = text.trimmingCharacters(in: .whitespaces)
                        choice.memory = trimmed.isEmpty ? nil : trimmed
                    }
            }
        }
        row(KeepRunningText.title) {
            closable(NewRunChoice.Key.keepRunning) {
                optionMenu(
                    KeepRunningText.title, [(true, "On"), (false, "Off")],
                    selection: $choice.keepRunning)
            }
        }
        if choice.keepRunning == true { keepRunningRows }
        row("Security profile") {
            closable(NewRunChoice.Key.profile) {
                optionMenu(
                    "Security profile", NewRunChoice.profiles.map { ($0, $0) },
                    selection: $choice.profile)
            }
        }
        row("Browser sign-ins") {
            if let lock = closed.off(.browser) {
                ClosedValue(lock.value, note: lock.by)
                    .frame(width: Self.controlWidth, alignment: .leading)
            } else {
                menu(
                    "Where the browser's sign-ins stay",
                    NewRunChoice.BrowserScope.allCases.map { ($0.rawValue, $0.title) },
                    selection: choice.browserScope.rawValue
                ) { id in
                    if let scope = NewRunChoice.BrowserScope(rawValue: id) {
                        choice.browserScope = scope
                    }
                }
            }
        }
    }

    @ViewBuilder private var keepRunningRows: some View {
        row(KeepRunningText.ruleTitle) {
            closable(NewRunChoice.Key.restart) {
                optionMenu(
                    KeepRunningText.ruleTitle,
                    RestartRule.allCases.map { ($0, KeepRunningText.rule($0)) },
                    selection: $choice.restart)
            }
        }
        wide {
            VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                note(
                    choice.restart == .never
                        ? KeepRunningText.noticeNever : KeepRunningText.notice)
                if let hint = KeepRunningText.hint(openAtLogin: openAtLogin, rule: choice.restart) {
                    note(hint)
                }
            }
        }
    }

    private var buttons: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            // The reason has its own line, so it is never cut beside the buttons.
            if let blocker = choice.without(closed).startBlocker { note(blocker) }
            HStack(spacing: Tokens.Spacing.s) {
                Button(words("Cancel"), action: onCancel)
                    .buttonStyle(.secondaryPill)
                    .keyboardShortcut(.cancelAction)
                Spacer(minLength: Tokens.Spacing.s)
                Button(words("Start")) { if !busy { start() } }
                    .buttonStyle(.primaryPill(busy: busy))
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Start the run (Command-Return)")
                    .disabled(!choice.without(closed).canStart || signInNeeded)
            }
        }
    }

    // MARK: The two columns

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control)
        -> some View
    {
        GridRow {
            label(title)
            control().frame(width: Self.controlWidth, alignment: .leading)
        }
    }

    private func label(_ title: String) -> some View {
        Text(verbatim: words(title))
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// What stands under a field and has no label.
    private func wide<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        GridRow {
            Color.clear.frame(width: 0, height: 0)
            content().frame(width: Self.controlWidth, alignment: .leading)
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: words(text))
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.av.errorWord)
                .accessibilityHidden(true)
            Text(verbatim: words(text))
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func field(_ title: String, text: Binding<String>, prompt: String? = nil) -> some View {
        TextField(title, text: text, prompt: Text(verbatim: words(prompt ?? Self.defaultTitle)))
            .labelsHidden()
            .aviaryField()
            .accessibilityLabel(title)
    }

    private func menu(
        _ title: String, _ options: [(id: String, title: String)], selection: String,
        pick: @escaping (String) -> Void
    ) -> some View {
        let picker = SettingsPicker(options: options, selection: selection, onPick: pick)
        return SettingsMenu(title, picker: picker, fills: true) {
            Text(verbatim: picker.selectedTitle)
                .avStyle("body")
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .help(picker.selectedTitle)
    }

    /// A menu whose first entry, "Default", is nil: nothing is sent for it. The id of an entry is
    /// its place in the list.
    private func optionMenu<Value: Equatable>(
        _ title: String, _ options: [(value: Value, title: String)], selection: Binding<Value?>
    ) -> some View {
        let chosen = options.firstIndex { $0.value == selection.wrappedValue }
        let entries =
            [(id: "", title: Self.defaultTitle)]
            + options.enumerated().map { (id: String($0.offset), title: $0.element.title) }
        return menu(title, entries, selection: chosen.map(String.init) ?? "") { id in
            selection.wrappedValue = Int(id).map { options[$0].value }
        }
    }

    /// A new agent clears the model and the effort, which belong to the agent's definition.
    private func pickAgent(_ id: String) {
        guard id != choice.agentId else { return }
        choice.agentId = id
        choice.model = nil
        choice.effort = nil
        modelText = ""
    }

    /// The Mac's open panel, folders only. A folder with kept choices brings them back.
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the project folder for the new run."
        if let folder = choice.folder { panel.directoryURL = URL(fileURLWithPath: folder) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pick(folder: url.resolvingSymlinksInPath().path)
    }

    private func pick(folder: String) {
        if var kept = NewRunChoice.remembered(folder: folder, in: defaults),
            kept.agentId.map({ id in agents.contains { $0.id == id } }) == true
        {
            kept.folder = folder
            kept.task = choice.task
            choice = kept
            cpusText = kept.cpus.map(String.init) ?? ""
            memoryText = kept.memory ?? ""
            modelText = kept.model ?? ""
            if kept.hasMoreChoices { moreShown = true }
        } else {
            choice.folder = folder
        }
    }
}
