import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The New Run sheet (remaining tasks, group N): the project folder, the agent, the model and
/// the effort; under "More" the run-level overrides of `aviary run`. Each override stays at
/// "Default" (not sent) until the person picks a value. The daemon judges the request; its
/// refusal shows in the sheet.
struct NewRunSheet: View {
    let agents: [NewRunAgent]
    /// The daemon's refusal of the last Start, or nil.
    let errorText: String?
    let busy: Bool
    /// Where the last choices of each folder are kept.
    var defaults: UserDefaults = .standard
    let onStart: (NewRunChoice) -> Void
    let onCancel: () -> Void

    @State private var choice: NewRunChoice
    @State private var moreShown: Bool
    @State private var cpusText = ""
    @State private var memoryText = ""
    @State private var modelText = ""
    /// The folder whose Direct mount waits for the person's confirmation.
    @State private var confirmingFolder: String?

    static let width: CGFloat = 560
    /// The title of a choice that is not sent.
    static let defaultTitle = "Default"

    init(
        agents: [NewRunAgent], choice: NewRunChoice = NewRunChoice(), errorText: String? = nil,
        busy: Bool = false, moreShown: Bool = false, defaults: UserDefaults = .standard,
        onStart: @escaping (NewRunChoice) -> Void, onCancel: @escaping () -> Void
    ) {
        self.agents = agents
        self.errorText = errorText
        self.busy = busy
        self.defaults = defaults
        self.onStart = onStart
        self.onCancel = onCancel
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
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            Text("New Run")
                .avStyle("title")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            folderRow
            Grid(
                alignment: .leading, horizontalSpacing: Tokens.Spacing.m,
                verticalSpacing: Tokens.Spacing.s
            ) {
                GridRow {
                    label("Agent")
                    Picker("Agent", selection: agentBinding) {
                        ForEach(agents) { Text(verbatim: $0.title).tag($0.id) }
                    }
                    .labelsHidden()
                }
                GridRow {
                    label("Model")
                    modelControl
                }
                GridRow {
                    label("Effort")
                    optionPicker(
                        "Effort", (agent?.effortLevels ?? []).map { ($0, $0) },
                        selection: $choice.effort)
                }
            }
            DisclosureGroup("More", isExpanded: $moreShown) { more }
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
            ForEach(choice.warnings, id: \.self) { warning in
                Label {
                    Text(verbatim: warning)
                        .avStyle("bodyStrong")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .foregroundStyle(Color.av.errorWord)
                .accessibilityElement(children: .combine)
            }
            if let errorText {
                Text(verbatim: errorText)
                    .avStyle("body")
                    .foregroundStyle(Color.av.errorWord)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            buttons
        }
        .padding(Tokens.Spacing.l)
        .frame(width: Self.width, alignment: .leading)
        .background(Color.av.bgWindow)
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
                    onStart(choice)
                },
                onCancel: { confirmingFolder = nil })
        }
    }

    private func start() {
        if DirectShareConfirmation.needsConfirmation(choice, defaults: defaults) {
            confirmingFolder = choice.folder
        } else {
            onStart(choice)
        }
    }

    private var folderRow: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(verbatim: choice.folder ?? "No folder chosen")
                .avStyle("mono")
                .foregroundStyle(
                    choice.folder == nil ? Color.av.textTertiary : Color.av.textPrimary
                )
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(choice.folder ?? "")
            Button("Choose Folder\u{2026}") { chooseFolder() }
                .buttonStyle(.secondaryPill)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Project folder: \(choice.folder ?? "none")")
    }

    @ViewBuilder private var modelControl: some View {
        if let models = agent?.models, !models.isEmpty {
            optionPicker("Model", models.map { ($0, $0) }, selection: $choice.model)
        } else {
            TextField(Self.defaultTitle, text: $modelText)
                .textFieldStyle(.roundedBorder)
                .onChange(of: modelText) { _, text in
                    let trimmed = text.trimmingCharacters(in: .whitespaces)
                    choice.model = trimmed.isEmpty ? nil : trimmed
                }
        }
    }

    private var more: some View {
        Grid(
            alignment: .leading, horizontalSpacing: Tokens.Spacing.m,
            verticalSpacing: Tokens.Spacing.s
        ) {
            GridRow {
                label("Network")
                optionPicker(
                    "Network",
                    SessionSettingsText.networkModes.map {
                        ($0, SessionSettingsText.networkModeOption($0, agent: agent?.title))
                    },
                    selection: $choice.networkMode)
            }
            GridRow(alignment: .top) {
                label("Allowed hosts")
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    TextEditor(text: $choice.allowText)
                        .avStyle("mono")
                        .frame(height: 56)
                        .fieldFrame(focused: false)
                        .accessibilityLabel("Allowed hosts, one per line")
                    Text("One host per line, as host or host:port. Added to the project's hosts.")
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            GridRow {
                label("Files")
                optionPicker(
                    "Files",
                    FilesystemMode.allCases.map { ($0, SessionSettingsText.filesystemMode($0)) },
                    selection: $choice.filesystemMode)
            }
            if DirectShareConfirmation.impliesDirect(choice) {
                GridRow {
                    Color.clear.frame(width: 0, height: 0)
                    Text(verbatim: DirectShareConfirmation.caption)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            GridRow {
                label("Guest user")
                optionPicker(
                    "Guest user", NewRunChoice.guestUsers.map { ($0, $0) },
                    selection: $choice.guestUser)
            }
            GridRow {
                label("Changes")
                optionPicker(
                    "Changes",
                    ChangeApplyMode.allCases.map { ($0, SessionSettingsText.changeApplyMode($0)) },
                    selection: $choice.changeApply)
            }
            GridRow {
                label("CPUs")
                TextField(Self.defaultTitle, text: $cpusText)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: cpusText) { _, text in
                        let trimmed = text.trimmingCharacters(in: .whitespaces)
                        // A text that is not a number is kept as 0, so Start says why it is off.
                        choice.cpus = trimmed.isEmpty ? nil : (Int(trimmed) ?? 0)
                    }
            }
            GridRow {
                label("Memory")
                TextField("Default, such as 8GB", text: $memoryText)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: memoryText) { _, text in
                        let trimmed = text.trimmingCharacters(in: .whitespaces)
                        choice.memory = trimmed.isEmpty ? nil : trimmed
                    }
            }
            GridRow {
                label("Profile")
                optionPicker(
                    "Profile", NewRunChoice.profiles.map { ($0, $0) }, selection: $choice.profile)
            }
        }
        .padding(.top, Tokens.Spacing.s)
    }

    private var buttons: some View {
        HStack(spacing: Tokens.Spacing.s) {
            if let blocker = choice.startBlocker {
                Text(verbatim: blocker)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
            Spacer(minLength: Tokens.Spacing.s)
            Button("Cancel", action: onCancel)
                .buttonStyle(.secondaryPill)
                .keyboardShortcut(.cancelAction)
            Button(busy ? "Starting\u{2026}" : "Start") { start() }
                .buttonStyle(.primaryPill)
                .keyboardShortcut(.defaultAction)
                .disabled(!choice.canStart || busy)
        }
        .lineLimit(1)
    }

    private func label(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .gridColumnAlignment(.trailing)
    }

    /// A picker whose first entry, "Default", is nil: nothing is sent for it.
    private func optionPicker<Value: Hashable>(
        _ title: String, _ options: [(Value, String)], selection: Binding<Value?>
    ) -> some View {
        Picker(title, selection: selection) {
            Text(verbatim: Self.defaultTitle).tag(Value?.none)
            ForEach(options, id: \.0) { option in
                Text(verbatim: option.1).tag(Value?.some(option.0))
            }
        }
        .labelsHidden()
        .accessibilityLabel(title)
    }

    /// A new agent clears the model and the effort, which belong to the agent's definition.
    private var agentBinding: Binding<String> {
        Binding(
            get: { choice.agentId ?? "" },
            set: { id in
                guard id != choice.agentId else { return }
                choice.agentId = id
                choice.model = nil
                choice.effort = nil
                modelText = ""
            })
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
