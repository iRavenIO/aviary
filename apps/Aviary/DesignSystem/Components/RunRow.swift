import SwiftUI

/// What a RunRow shows. A plain model so the design system does not depend on the daemon.
public struct RunRowModel: Identifiable, Sendable {
    public let id: String
    public let agentName: String
    public let agentColor: Color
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

    public init(
        id: String, agentName: String, agentColor: Color, projectName: String, state: RunState,
        queueReason: QueueReason? = nil, elapsed: TimeInterval? = nil,
        endedAgo: TimeInterval? = nil, change: ChangeStatus = .none, toReview: Int = 0,
        applied: Int = 0, automatically: Bool = false, filesDirect: Bool = false,
        networkOpen: Bool = false, guestRoot: Bool = false
    ) {
        self.id = id
        self.agentName = agentName
        self.agentColor = agentColor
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
    // Spec 5.2: Review changes is offered on an Isolated workspace, which is any run that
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
    }

    /// Run states and postures for previews and tests.
    public static var fixtures: [RunRowModel] {
        [
            RunRowModel(
                id: "r1", agentName: "Claude Code", agentColor: Color.av.agentClaudeCode,
                projectName: "dutch-learning", state: .running, elapsed: 754,
                change: .pending, toReview: 12),
            RunRowModel(
                id: "r2", agentName: "Codex", agentColor: Color.av.agentCodex,
                projectName: "aviary", state: .completed, endedAgo: 2280, change: .applied,
                applied: 12, networkOpen: true),
            RunRowModel(
                id: "r3", agentName: "Droid", agentColor: Color.av.agentDroid,
                projectName: "notes", state: .failed, endedAgo: 7300, change: .discarded,
                filesDirect: true, networkOpen: true, guestRoot: true),
            RunRowModel(
                id: "r4", agentName: "Claude Code", agentColor: Color.av.agentClaudeCode,
                projectName: "site", state: .queued, queueReason: .memory),
        ]
    }
}

/// Status square, title "Agent · project", subtitle with state icon, state and duration,
/// change status chip, one icon per relaxed posture segment, agent pill and a menu (5.2).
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
        HStack(spacing: Tokens.Spacing.m) {
            StatusSquare(
                state: model.state, agent: model.agentColor, queueReason: model.queueReason)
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
            agentPill
            // A page whose build has no action for the menu items hides the menu, so the row
            // shows no control that does nothing.
            if showsMenu { menu }
        }
        .padding(.horizontal, Tokens.Spacing.m)
        .frame(height: Tokens.RowHeight.runsList)
        .background(
            selected ? Color.av.bgRaised : Color.av.bgCard,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.card)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            showsChange
                ? model.spoken
                : ([model.title, model.subtitle] + model.icons.map(\.spoken)).joined(
                    separator: ". ")
        )
        .accessibilityAction(named: "Open") { onAction(.open) }
        .confirmationDialog(
            "Delete this run?", isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { onAction(.delete) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var subtitleView: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            if let symbol = model.state.symbol {
                Image(systemName: symbol)
                    .foregroundStyle(
                        model.state == .running ? Color.av.stateRunning : Color.av.textSecondary)
            } else {
                ProgressView().controlSize(.mini)
            }
            Text(model.subtitle)
        }
        .avTextStyle("caption")
        .foregroundStyle(Color.av.textSecondary)
        .lineLimit(1)
    }

    private var agentPill: some View {
        Text(model.agentName)
            .avTextStyle("badge")
            .foregroundStyle(model.agentColor)
            .padding(.horizontal, Tokens.Spacing.s)
            .padding(.vertical, Tokens.Spacing.xs)
            .background(model.agentColor.opacity(ComponentMetrics.tintOpacity), in: Capsule())
            .accessibilityHidden(true)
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
    // Spec is silent: size of the relaxed posture icons in a run row. The row is 56 pt tall
    // and its caption text is 11 pt, so the icons match the caption.
    fileprivate static let postureIconSize = 12.0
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
