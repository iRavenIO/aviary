import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The menu bar panel: a header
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
    /// The panel's own words as they are shown. Tests pass longer ones.
    var words: (String) -> String = { $0 }

    // The panel's width and the raven's side in the header.
    static let width = 340.0
    private static let ravenSide = 26.0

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
                .avStyle("dialogTitle")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            // Refresh keeps its shortcut as a small button in the header.
            IconButton(symbol: Self.symbol("Refresh"), label: "Refresh", kind: .quiet) {
                dismiss()
                Task { await model.refresh() }
            }
            .keyboardShortcut("r", modifiers: .command)
            .help("Refresh (\u{2318}R)")
        }
    }

    // MARK: Cards

    /// Shown only while the background service starts or is away, with the words of
    /// `ServiceNotice`.
    var serviceCard: PanelCard? {
        switch model.service {
        case .running: return nil
        case .starting, .building:
            return PanelCard(
                symbol: "gearshape.2", title: words("Background service"),
                value: words("Starting"),
                detail: words(
                    model.daemonRecovering
                        ? DaemonInfo.startingText : ServiceNotice.startingText),
                sign: .working)
        case .unreachable(let reason):
            return PanelCard(
                symbol: "gearshape.2", title: words("Background service"),
                value: words("Not running"), detail: words(reason),
                sign: .state(Tokens.Icons.State.failed.symbol, "degraded"),
                actionTitle: words(ServiceNotice.retryTitle),
                action: { Task { await model.retryService() } })
        }
    }

    /// Whether the app has heard from the service: before that it knows no run and no image, and
    /// a "none" would not be true.
    private var known: Bool { model.service.isRunning }
    private static let unknown = "Not known yet"

    private var runsCard: PanelCard {
        let summary = PanelSummary.runs(model.activeRuns, agentName: DashboardPage.agentName)
        let told = known || !model.runs.isEmpty
        return PanelCard(
            symbol: "play", title: words("Runs"),
            value: words(told ? summary.value : Self.unknown),
            detail: summary.detail, open: { openNewestActiveRun() })
    }

    private var reviewCount: Int {
        model.changes.chips.values.reduce(0) { $0 + $1.toReview }
    }

    private var reviewCard: PanelCard {
        let told = known || reviewCount > 0
        return PanelCard(
            symbol: "checkmark.circle", title: words("Changes to review"),
            value: words(told ? PanelSummary.review(count: reviewCount) : Self.unknown),
            detail: nil, open: { show(.review) })
    }

    private var baseCard: PanelCard {
        let summary = PanelSummary.baseImage(
            state: model.baseState, isBuilding: model.isBuilding,
            buildLines: model.buildLog.count, error: model.baseBuildError)
        let told = known || model.baseState != nil || model.baseBuildError != nil
        return PanelCard(
            symbol: "shippingbox", title: words("Base image"),
            value: words(told ? summary.value : Self.unknown),
            detail: told ? summary.detail.map(words) : nil,
            sign: told
                ? Self.baseSign(
                    state: model.baseState, isBuilding: model.isBuilding,
                    failed: model.baseBuildError != nil) : nil,
            open: { show(.images) })
    }

    /// The sign beside the base image's word, for the same states as `PanelSummary.baseImage`.
    static func baseSign(state: BaseImageState?, isBuilding: Bool, failed: Bool) -> PanelCard.Sign {
        if isBuilding || state == .building { return .working }
        if failed { return .state(Tokens.Icons.State.failed.symbol, "degraded") }
        switch state {
        case .current?, .building?: return .state(Tokens.Icons.State.done.symbol, "stateRunning")
        case .outOfDate?: return .state("clock.arrow.circlepath", "relaxed")
        case .missing?, nil: return .state("questionmark.circle", "degraded")
        }
    }

    private var agentsCard: PanelCard {
        let lines = PanelSummary.agents(
            setup?.agents ?? Self.agents, stored: setup?.credentials)
        return PanelCard(
            symbol: "person.crop.circle", title: words("Agents"),
            value: words(lines.first ?? "None"),
            detail: lines.dropFirst().map(words).joined(separator: ", "),
            open: { show(.settings) })
    }

    private var diskCard: PanelCard {
        PanelCard(
            symbol: "internaldrive", title: words("Disk"),
            value: words(PanelSummary.disk(freeBytes: model.freeDiskBytes)),
            detail: words("On this Mac's disk"))
    }

    /// The agents in the app's bundle, read once, for a panel with no setup model.
    private static let agents = SetupModel.builtInAgents()

    // MARK: Actions

    private var actions: some View {
        VStack(spacing: Tokens.Spacing.s) {
            // Beside each other, and under each other where the words need the room.
            ViewThatFits(in: .horizontal) {
                EqualColumns(spacing: Tokens.Spacing.s) { mainActions }
                VStack(spacing: Tokens.Spacing.s) { mainActions }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    settingsButton
                    Spacer(minLength: Tokens.Spacing.s)
                    quitButton
                }
                VStack(spacing: Tokens.Spacing.xs) {
                    settingsButton
                    quitButton
                }
            }
        }
    }

    @ViewBuilder private var mainActions: some View {
        // Group N: New Run opens the window's Runs page with the New Run sheet.
        Button {
            show(.runs)
            model.newRunShown = true
        } label: {
            actionLabel("New Run", symbol: "plus")
        }
        .buttonStyle(.primaryPill)
        .help("New Run (\u{2318}N)")
        .keyboardShortcut("n", modifiers: .command)
        Button {
            showWindow()
        } label: {
            actionLabel("Open Aviary", symbol: Self.symbol("Open"))
        }
        .buttonStyle(.secondaryPill)
        .help("Open Aviary (\u{2318}O)")
        .keyboardShortcut("o", modifiers: .command)
    }

    /// Large buttons with the words in the middle. The
    /// shortcut still works; it is in the button's help, not in its label.
    private func actionLabel(_ title: String, symbol: String) -> some View {
        label(title, symbol: symbol).frame(maxWidth: .infinity)
    }

    private func label(_ title: String, symbol: String) -> some View {
        HStack(spacing: Tokens.Spacing.xs) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(words(title))
        }
    }

    private var settingsButton: some View {
        Button {
            show(.settings)
        } label: {
            label("Settings\u{2026}", symbol: Self.symbol("Settings"))
        }
        .buttonStyle(.quietPill)
        .help("Settings\u{2026} (\u{2318},)")
        .keyboardShortcut(",", modifiers: .command)
    }

    private var quitButton: some View {
        Button {
            NSApp.terminate(nil)
        } label: {
            label("Quit Aviary", symbol: Self.symbol("Quit"))
        }
        .buttonStyle(.quietPill)
        .help("Quit Aviary (\u{2318}Q)")
        .keyboardShortcut("q", modifiers: .command)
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

/// One card of the panel: an icon, the title, the main value with the sign of its state,
/// and a line under it. With `open` the whole card is a button; with `actionTitle` it carries
/// one small button.
struct PanelCard: View {
    /// What stands before the value: work that goes on, or a state as a symbol with the name of
    /// its colour token. The value says the state in words.
    enum Sign: Equatable {
        case working
        case state(String, String)
    }

    let symbol: String
    let title: String
    let value: String
    let detail: String?
    var sign: Sign?
    var actionTitle: String?
    var action: (() -> Void)?
    var open: (() -> Void)?

    init(
        symbol: String, title: String, value: String, detail: String?,
        sign: Sign? = nil, actionTitle: String? = nil, open: (() -> Void)? = nil,
        action: (() -> Void)? = nil
    ) {
        self.symbol = symbol
        self.title = title
        self.value = value
        self.detail = detail
        self.sign = sign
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
                .buttonStyle(PanelCardButtonStyle())
                .accessibilityLabel(spokenLabel)
        } else {
            content
                .modifier(PanelCardFrame(hovered: false, focused: false))
                .accessibilityElement(children: actionTitle == nil ? .ignore : .contain)
                .accessibilityLabel(spokenLabel)
        }
    }

    private var content: some View {
        HStack(alignment: .center, spacing: Tokens.Spacing.m) {
            Image(systemName: symbol)
                .font(.av(symbol: Tokens.SymbolSize.large))
                .foregroundStyle(Color.av.textSecondary)
                .frame(width: Tokens.Spacing.xl)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
                    signView
                    Text(value)
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                }
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .buttonStyle(.secondaryPill)
                        .padding(.top, Tokens.Spacing.xs)
                }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if open != nil {
                Image(systemName: "chevron.right")
                    .font(.av(symbol: Tokens.SymbolSize.small))
                    .foregroundStyle(Color.av.textTertiary)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var signView: some View {
        switch sign {
        case .working:
            // A symbol, not a ring that turns: the word beside it says that work goes on.
            Image(systemName: "hourglass")
                .font(.av(symbol: Tokens.SymbolSize.regular))
                .foregroundStyle(Color.av.textSecondary)
                .accessibilityHidden(true)
        case .state(let symbol, let token):
            Image(systemName: symbol)
                .font(.av(symbol: Tokens.SymbolSize.regular))
                .foregroundStyle(Color.av.named(token))
                .accessibilityHidden(true)
        case nil: EmptyView()
        }
    }
}

/// The card of the panel: a line around `bgCard`, a light under the pointer and the ring of the
/// keyboard focus.
private struct PanelCardFrame: ViewModifier {
    let hovered: Bool
    let focused: Bool

    // The focus ring is 2 pt.
    private static let focusWidth = 2.0

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
        content
            .padding(Tokens.Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    shape.fill(Color.av.bgCard)
                    if hovered { shape.fill(Color.av.quietHover) }
                }
            }
            .overlay(
                shape.strokeBorder(
                    focused ? Color.av.focusRing : Color.av.separator,
                    lineWidth: focused ? Self.focusWidth : PageLayout.cardBorder)
            )
            .contentShape(shape)
    }
}

private struct PanelCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: Configuration
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovered = false

        var body: some View {
            configuration.label
                .modifier(
                    PanelCardFrame(hovered: hovered || configuration.isPressed, focused: focused)
                )
                .onHover { hovered = $0 }
                .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: hovered)
                .focusEffectDisabled()
        }
    }
}

/// Views beside each other, each as wide as the widest needs, or wider in more room. Its ideal
/// width is what all of them need, so `ViewThatFits` takes it only where no word is cut.
private struct EqualColumns: Layout {
    let spacing: CGFloat

    private func size(_ subviews: Subviews) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let count = CGFloat(subviews.count)
        return CGSize(
            width: (sizes.map(\.width).max() ?? 0) * count + spacing * max(0, count - 1),
            height: sizes.map(\.height).max() ?? 0)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = size(subviews)
        return CGSize(width: proposal.width ?? ideal.width, height: ideal.height)
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let count = CGFloat(max(subviews.count, 1))
        let width = (bounds.width - spacing * (count - 1)) / count
        for (index, view) in subviews.enumerated() {
            view.place(
                at: CGPoint(x: bounds.minX + CGFloat(index) * (width + spacing), y: bounds.minY),
                proposal: ProposedViewSize(width: width, height: bounds.height))
        }
    }
}

/// Which clicks on the menu bar item show the popover.
enum StatusClick {
    /// True for a plain left click. A right click, a
    /// two-finger click and a Control-click do nothing. The window opens from the panel's
    /// "Open Aviary".
    static func opensPopover(type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
        type == .leftMouseUp && !modifiers.contains(.control)
    }
}
