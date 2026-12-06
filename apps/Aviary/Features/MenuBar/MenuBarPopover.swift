import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The menu bar panel (spec 5.17, ruling S14; owner's review of 6 December 2026, B1): a header
/// with the raven and the name, a column of cards, then the actions. Each card has an icon tile,
/// a title, the main value and one line under it, all from data the app model already has.
/// A card that leads somewhere opens the window there.
struct MenuBarPopover: View {
    let model: AppModel
    var navigation: AppNavigation = AppNavigation()
    /// The setup model, for the agents' sign-in; nil shows "not checked yet".
    var setup: SetupModel?
    /// Closes the panel after an action.
    var dismiss: () -> Void = {}

    // Spec is silent: the panel's width and the raven's side in the header.
    static let width = 340.0
    private static let ravenSide = 26.0
    // Spec is silent: the heights of the large and the small action buttons.
    private static let actionHeight = 30.0
    private static let smallActionHeight = 28.0

    var body: some View {
        VStack(spacing: Tokens.Spacing.m) {
            header
            VStack(spacing: Tokens.Spacing.s) {
                if let service = serviceCard { service }
                runsCard
                reviewCard
                baseCard
                agentsCard
                diskCard
            }
            actions
        }
        .padding(Tokens.Spacing.m)
        .frame(width: Self.width)
        .background(Color.av.bgPopover)
        .task { await setup?.refresh() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Tokens.Spacing.s) {
            RavenMark().frame(width: Self.ravenSide, height: Self.ravenSide)
                .accessibilityHidden(true)
            Text("Aviary")
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            // Refresh keeps its shortcut (spec 4.7) as a small button in the header.
            Button {
                dismiss()
                Task { await model.refresh() }
            } label: {
                Image(systemName: Self.symbol("Refresh"))
                    .foregroundStyle(Color.av.textSecondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: .command)
            .help("Refresh")
            .accessibilityLabel("Refresh")
        }
    }

    // MARK: Cards

    /// Shown only while the background service starts or is away, with the words of
    /// `ServiceNotice`.
    private var serviceCard: PanelCard? {
        switch model.service {
        case .running: return nil
        case .starting, .building:
            return PanelCard(
                symbol: "gearshape.2", tint: .slate, title: "Background service",
                value: "Starting", detail: ServiceNotice.startingText, busy: true)
        case .unreachable(let reason):
            return PanelCard(
                symbol: "gearshape.2", tint: .slate, title: "Background service",
                value: "Not running", detail: reason,
                actionTitle: ServiceNotice.retryTitle
            ) { Task { await model.retryService() } }
        }
    }

    private var runsCard: PanelCard {
        let summary = PanelSummary.runs(model.activeRuns, agentName: DashboardPage.agentName)
        return PanelCard(
            symbol: "play.circle", tint: .blue, title: "Runs", value: summary.value,
            detail: summary.detail, open: { openNewestActiveRun() })
    }

    private var reviewCount: Int {
        model.changes.chips.values.reduce(0) { $0 + $1.toReview }
    }

    private var reviewCard: PanelCard {
        PanelCard(
            symbol: "checklist", tint: .amber, title: "Changes to review",
            value: PanelSummary.review(count: reviewCount), detail: nil,
            open: { show(.review) })
    }

    private var baseCard: PanelCard {
        let summary = PanelSummary.baseImage(
            state: model.baseState, isBuilding: model.isBuilding,
            buildLines: model.buildLog.count, error: model.baseBuildError)
        return PanelCard(
            symbol: "shippingbox", tint: .teal, title: "Base image", value: summary.value,
            detail: summary.detail, busy: model.isBuilding, open: { show(.images) })
    }

    private var agentsCard: PanelCard {
        let lines = PanelSummary.agents(
            setup?.agents ?? Self.agents, stored: setup?.credentials)
        return PanelCard(
            symbol: "person.crop.circle", tint: .violet, title: "Agents",
            value: lines.first ?? "None", detail: lines.dropFirst().joined(separator: ", "),
            open: { show(.settings) })
    }

    private var diskCard: PanelCard {
        PanelCard(
            symbol: "internaldrive", tint: .cyan, title: "Disk",
            value: PanelSummary.disk(freeBytes: model.freeDiskBytes),
            detail: "Free on this Mac's disk")
    }

    /// The agents in the app's bundle, read once, for a panel with no setup model.
    private static let agents = SetupModel.builtInAgents()

    // MARK: Actions

    private var actions: some View {
        VStack(spacing: Tokens.Spacing.s) {
            HStack(spacing: Tokens.Spacing.s) {
                // A run starts in a terminal, so the window has no new-run flow: New Run opens
                // the Runs page, which says how to start one.
                Button {
                    show(.runs)
                } label: {
                    actionLabel("New Run", symbol: "plus", key: "N")
                }
                .buttonStyle(.primaryPill)
                .keyboardShortcut("n", modifiers: .command)
                Button {
                    showWindow()
                } label: {
                    actionLabel("Open Aviary", symbol: Self.symbol("Open"), key: "O")
                }
                .buttonStyle(.secondaryPill)
                .keyboardShortcut("o", modifiers: .command)
            }
            HStack {
                smallButton("Settings\u{2026}", symbol: Self.symbol("Settings"), key: ",") {
                    show(.settings)
                }
                Spacer(minLength: Tokens.Spacing.s)
                smallButton("Quit Aviary", symbol: Self.symbol("Quit"), key: "q") {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func actionLabel(_ title: String, symbol: String, key: String) -> some View {
        // Owner's request, 7 December 2026: large buttons with the words in the middle. The
        // shortcut still works; it is in the button's help, not in its label.
        HStack(spacing: Tokens.Spacing.xs) {
            Image(systemName: symbol)
            Text(title).lineLimit(1)
        }
        .avStyle("bodyStrong")
        .frame(maxWidth: .infinity, minHeight: Self.actionHeight)
        .contentShape(Rectangle())
        .help(title + " (\u{2318}" + key + ")")
    }

    private func smallButton(
        _ title: String, symbol: String, key: KeyEquivalent, run: @escaping () -> Void
    ) -> some View {
        Button(action: run) {
            HStack(spacing: Tokens.Spacing.xs) {
                Image(systemName: symbol)
                Text(title)
            }
            .avStyle("caption")
            .foregroundStyle(Color.av.textPrimary)
            .padding(.horizontal, Tokens.Spacing.m)
            .frame(minHeight: Self.smallActionHeight)
            .background(Capsule().fill(Color.av.textPrimary.opacity(0.08)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(title + " (\u{2318}" + String(key.character).uppercased() + ")")
        .keyboardShortcut(key, modifiers: .command)
    }

    private func openNewestActiveRun() {
        let newest = PanelSummary.newestActive(model.activeRuns)
        if let newest {
            navigation.page = .runs
            navigation.selectedRunId = newest.id
            navigation.sidebarOpen = false
            model.selectedRunID = newest.id
        } else {
            navigation.openNewestRun(in: model)
        }
        showWindow()
    }

    private func show(_ page: SidebarPage) {
        navigation.page = page
        showWindow()
    }

    private func showWindow() {
        dismiss()
        MainWindowOpener.shared.show()
    }

    private static func symbol(_ item: String) -> String {
        Tokens.Icons.menuBarActions.first { $0.item == item }?.symbol ?? "questionmark"
    }
}

/// One card of the panel: an icon tile, the title, the main value and one line under it.
/// With `open` the whole card is a button; with `actionTitle` it carries one small button.
struct PanelCard: View {
    let symbol: String
    let tint: CategoryTint
    let title: String
    let value: String
    let detail: String?
    var busy = false
    var actionTitle: String?
    var action: (() -> Void)?
    var open: (() -> Void)?

    init(
        symbol: String, tint: CategoryTint, title: String, value: String, detail: String?,
        busy: Bool = false, actionTitle: String? = nil, open: (() -> Void)? = nil,
        action: (() -> Void)? = nil
    ) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.value = value
        self.detail = detail
        self.busy = busy
        self.actionTitle = actionTitle
        self.open = open
        self.action = action
    }

    /// What VoiceOver reads for the card.
    var spokenLabel: String {
        [title + ": " + value, detail].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: ". ")
    }

    var body: some View {
        if let open {
            Button(action: open) { content }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spokenLabel)
                .accessibilityAddTraits(.isButton)
        } else {
            content
                .accessibilityElement(children: actionTitle == nil ? .ignore : .combine)
                .accessibilityLabel(spokenLabel)
        }
    }

    private var content: some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.m) {
            IconTile(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                HStack(spacing: Tokens.Spacing.xs) {
                    Text(value)
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                    if busy { ProgressView().controlSize(.mini) }
                }
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.secondaryPill)
            } else if open != nil {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(Color.av.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(Tokens.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.av.bgCard,
            in: RoundedRectangle(cornerRadius: Tokens.Radius.row, style: .continuous)
        )
        .cardElevation()
        .contentShape(Rectangle())
    }
}

/// Which clicks on the menu bar item show the popover (ruling E73).
enum StatusClick {
    /// True for a plain left click (owner's request, 7 December 2026). A right click, a
    /// two-finger click and a Control-click do nothing. The window opens from the panel's
    /// "Open Aviary".
    static func opensPopover(type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
        type == .leftMouseUp && !modifiers.contains(.control)
    }
}
