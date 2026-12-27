import SwiftUI

/// What a RunRow shows. A plain model so the design system does not depend on the daemon.
public struct RunRowModel: Identifiable, Sendable {
    public let id: String
    public let agentName: String
    public let projectName: String
    public let state: RunState
    public let queueReason: QueueReason?
    public let elapsed: TimeInterval?
    public let endedAgo: TimeInterval?
    public let change: ChangeStatus
    public let toReview: Int
    public let applied: Int
    public let automatically: Bool
    public let filesDirect: Bool
    public let networkOpen: Bool
    public let guestRoot: Bool
    /// An ended run with no hash chain: shows a small "Old log" tag.
    public let legacy: Bool

    public init(
        id: String, agentName: String, projectName: String, state: RunState,
        queueReason: QueueReason? = nil, elapsed: TimeInterval? = nil,
        endedAgo: TimeInterval? = nil, change: ChangeStatus = .none, toReview: Int = 0,
        applied: Int = 0, automatically: Bool = false, filesDirect: Bool = false,
        networkOpen: Bool = false, guestRoot: Bool = false, legacy: Bool = false
    ) {
        self.id = id
        self.agentName = agentName
        self.projectName = projectName
        self.state = state
        self.queueReason = queueReason
        self.elapsed = elapsed
        self.endedAgo = endedAgo
        self.change = change
        self.toReview = toReview
        self.applied = applied
        self.automatically = automatically
        self.filesDirect = filesDirect
        self.networkOpen = networkOpen
        self.guestRoot = guestRoot
        self.legacy = legacy
    }

    public var title: String { RunTitle.title(agent: agentName, project: projectName) }
    public var subtitle: String {
        RunRowText.subtitle(
            state: state, queueReason: queueReason, elapsed: elapsed, endedAgo: endedAgo)
    }
    public var icons: [RelaxedPostureIcon] {
        RunRowText.postureIcons(
            filesDirect: filesDirect, networkOpen: networkOpen, guestRoot: guestRoot)
    }
    // Review changes is offered on an Isolated workspace, which is any run that
    // does not write the folder directly.
    public var menuActions: [RunRowAction] {
        RunRowText.menu(state: state, isolatedWorkspace: !filesDirect)
    }
    public var changeText: String {
        ComponentText.changeSpoken(
            change, toReview: toReview, applied: applied, automatically: automatically)
    }
    public var spoken: String {
        RunRowText.spoken(title: title, subtitle: subtitle, change: changeText, icons: icons)
            + (legacy ? ". Old log, it cannot be checked" : "")
    }

    /// Run states and postures for previews and tests.
    public static var fixtures: [RunRowModel] {
        [
            RunRowModel(
                id: "r1", agentName: "Claude Code", projectName: "dutch-learning",
                state: .running, elapsed: 754, change: .pending, toReview: 12),
            RunRowModel(
                id: "r2", agentName: "Codex", projectName: "aviary", state: .completed,
                endedAgo: 2280, change: .applied, applied: 12, networkOpen: true),
            RunRowModel(
                id: "r3", agentName: "Droid", projectName: "notes", state: .failed,
                endedAgo: 7300, change: .discarded, filesDirect: true, networkOpen: true,
                guestRoot: true),
            RunRowModel(
                id: "r4", agentName: "Claude Code", projectName: "site", state: .queued,
                queueReason: .memory),
        ]
    }
}

/// A row of 52 pt: title "project · agent", the state's icon with the state and its duration
/// under it, change status, one icon per relaxed posture segment and a menu. The title
/// names the agent, so the row has no badge that says it again. A chosen row stands on
/// `chosen`. VoiceOver reads the row as one sentence.
public struct RunRow: View {
    let model: RunRowModel
    let selected: Bool
    let showsMenu: Bool
    let showsChange: Bool
    let onAction: (RunRowAction) -> Void
    @State private var confirmingDelete = false

    public init(
        _ model: RunRowModel, selected: Bool = false, showsMenu: Bool = true,
        showsChange: Bool = true,
        onAction: @escaping (RunRowAction) -> Void = { _ in }
    ) {
        self.model = model
        self.selected = selected
        self.showsMenu = showsMenu
        self.showsChange = showsChange
        self.onAction = onAction
    }

    public var body: some View {
        line
            .rowCardFrame(selected: selected)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                showsChange
                    ? model.spoken
                    : ([model.title, model.subtitle] + model.icons.map(\.spoken)).joined(
                        separator: ". ")
            )
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityAction(named: "Open") { onAction(.open) }
            .confirmationDialog(
                "Delete this run?", isPresented: $confirmingDelete, titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) { onAction(.delete) }
                Button("Cancel", role: .cancel) {}
            }
    }

    private var line: some View {
        HStack(spacing: Tokens.Spacing.m) {
            VStack(alignment: .leading, spacing: ComponentMetrics.tightPadding) {
                Text(model.title)
                    .avTextStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                    .lineLimit(1)
                subtitleView
            }
            Spacer(minLength: Tokens.Spacing.s)
            // A build that does not follow changes hides the chip, so it claims nothing.
            if showsChange {
                ChangeStatusChip(
                    model.change, toReview: model.toReview, applied: model.applied,
                    automatically: model.automatically)
            }
            ForEach(model.icons, id: \.self) { icon in
                Image(systemName: icon.symbol)
                    .font(.system(size: ComponentMetrics.postureIconSize))
                    .foregroundStyle(Color.av.relaxed)
                    .help(icon.tooltip)
                    .accessibilityHidden(true)
            }
            // A page whose build has no action for the menu items hides the menu, so the row
            // shows no control that does nothing.
            if showsMenu { menu }
        }
    }

    private var subtitleView: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            RunStateLine(model.state, model.subtitle)
            if model.legacy { LegacyTag() }
        }
    }

    private var menu: some View {
        Menu {
            ForEach(model.menuActions, id: \.self) { action in
                Button(action.rawValue, role: action == .delete ? .destructive : nil) {
                    if action == .delete { confirmingDelete = true } else { onAction(action) }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: ComponentMetrics.iconButtonSymbolSize))
                .foregroundStyle(Color.av.textSecondary)
                .frame(
                    width: ComponentMetrics.iconButtonSize, height: ComponentMetrics.iconButtonSize)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More actions")
    }
}

extension ComponentMetrics {
    // The relaxed posture icons of a run row have the size of its caption.
    fileprivate static let postureIconSize = Tokens.SymbolSize.regular
}

#Preview("RunRow · Dark") {
    PreviewPanel(scheme: .dark) { RunRowGallery() }
}

#Preview("RunRow · Light") {
    PreviewPanel(scheme: .light) { RunRowGallery() }
}

private struct RunRowGallery: View {
    var body: some View {
        VStack(spacing: Tokens.Spacing.s) {
            ForEach(RunRowModel.fixtures) { RunRow($0, selected: $0.id == "r1") }
        }
        .frame(width: 760)
    }
}

/// The small tag "Old log" of a run with no hash chain: it ended before the
/// chain existed, so its log cannot be checked.
public struct LegacyTag: View {
    public init() {}

    public var body: some View {
        Text("Old log")
            .avTextStyle("badge")
            .foregroundStyle(Color.av.textSecondary)
            .lineLimit(1)
            .badgeFrame(Color.av.quiet)
            .help("This run was recorded before the log was chained, so it cannot be checked.")
            .accessibilityLabel("Old log, it cannot be checked")
    }
}
