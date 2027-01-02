import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Observation
import SwiftUI

/// Identifier of the main window.
enum AppWindow {
    static let main = "main"
}

/// Which page the main window shows. The menu bar popover writes to it (Settings opens the
/// window on the Settings page).
@MainActor @Observable final class AppNavigation {
    var page: SidebarPage = .runs {
        didSet { if page != .settings { settingsTab = .general } }
    }
    /// The part Settings opens on.
    private(set) var settingsTab: SettingsTab = .general
    /// The run the session page shows; nil lets the page pick the newest run.
    var selectedRunId: String?
    /// Whether the person wants the sidebar open. The window may still show the rail while it
    /// is too narrow (`SidebarLayout.mode`).
    var sidebarOpen = true
    /// Whether the person wants the Runs page's right panel open. Kept
    /// here, as the sidebar's state is, so it outlives a visit to another page.
    var rightPanelShown = true
    /// Whether the person wants the Runs page's run list open. Hiding it keeps the
    /// open run.
    var runListShown = true
    /// Whether the right panel is open over the page, in a window too narrow for its column.
    var rightPanelOver = false
    /// The side of the Runs page opened last; it stays where both do not fit.
    private(set) var keptSide: ShellSide = .trailing
    /// Where the choices that outlive a restart are kept; nil keeps none.
    @ObservationIgnored private let defaults: UserDefaults?

    init(page: SidebarPage = .runs, defaults: UserDefaults? = nil) {
        self.page = page
        self.defaults = defaults
        if let defaults { runListShown = RunListVisibility.stored(in: defaults) }
    }

    /// Opens Settings on one of its parts.
    func openSettings(_ tab: SettingsTab = .general) {
        settingsTab = tab
        page = .settings
    }

    /// What the window shows at its width.
    func columns(windowWidth: CGFloat) -> ShellColumns {
        ShellColumns(
            windowWidth: windowWidth, sidebarOpen: sidebarOpen, runListShown: runListShown,
            rightPanelShown: rightPanelShown, rightPanelOver: rightPanelOver, keeps: keptSide)
    }

    /// The run list's toggle.
    func showRunList(_ shown: Bool) {
        runListShown = shown
        if let defaults { RunListVisibility.store(shown, in: defaults) }
        if shown { keptSide = .runList }
    }

    /// The right panel's toggle. In a narrow window it opens the panel over the page and leaves
    /// the choice for a wide one alone.
    func showRightPanel(_ shown: Bool, windowWidth: CGFloat) {
        guard windowWidth >= SidebarLayout.rightPanelColumnFrom else {
            rightPanelOver = shown
            return
        }
        rightPanelShown = shown
        if shown { keptSide = .trailing }
    }

    /// Goes to the Runs page at the newest run with the sidebar collapsed.
    func openNewestRun(in model: AppModel) {
        page = .runs
        selectedRunId = model.newestRunId
        sidebarOpen = false
        if let id = selectedRunId { model.selectedRunID = id }
    }
}

/// Opens the main window. The root view hands over its `OpenWindowAction`; before
/// that, or when it fails to make a window, the existing window with the main identifier is used.
@MainActor final class MainWindowOpener {
    static let shared = MainWindowOpener()

    /// Set by `RootView` when it appears.
    var action: (() -> Void)?
    /// The app menu's `openWindow`, captured when SwiftUI builds the menu at launch
    /// (`AviaryApp`). The menu exists before any window, so this works when the main window
    /// was never opened.
    private var menuOpen: OpenWindowAction?

    /// Keeps the app menu's `openWindow`. Called from a menu item's body.
    func capture(_ open: OpenWindowAction) { menuOpen = open }

    /// The main window, if one exists.
    var existingWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.contains(AppWindow.main) == true }
    }

    func show() {
        // A window cannot show while the app is an accessory app.
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if let window = existingWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let action {
            action()
        } else if let menuOpen {
            menuOpen(id: AppWindow.main)
        } else {
            openFromWindowMenu()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The last way, only if the app menu was not built yet: SwiftUI lists each `Window` scene
    /// in the Window menu, and its item opens the window.
    private func openFromWindowMenu() {
        guard let menu = NSApp.windowsMenu ?? NSApp.mainMenu?.item(withTitle: "Window")?.submenu,
            let item = menu.items.first(where: { $0.title == "Aviary" }), let selector = item.action
        else { return }
        NSApp.sendAction(selector, to: item.target, from: item)
    }
}

/// The card of a full apply: "Applied 2 files to my-project." with Undo and "Open
/// review". Undo shows only while the apply can be undone; a failed Undo shows its sentence.
struct AppliedNoticeCard: View {
    let notice: AppliedNotice
    var undoing = false
    var failure: String?
    let onUndo: () -> Void
    let onOpenReview: () -> Void

    /// The card floats over the page at this width at most: a line of reading text.
    static let maxWidth: CGFloat = Tokens.Reading.width

    private var message: String {
        if undoing { return "Undoing. The files go back to what they were before the apply." }
        if let failure { return failure }
        return notice.applyId == nil
            ? "Open the review to see the files."
            : "Undo puts the files back as they were before the apply."
    }

    private var failed: Bool { failure != nil && !undoing }

    var body: some View {
        NoticeCard(
            title: notice.text, message: message,
            symbol: (failed ? Tokens.Icons.State.failed : .done).symbol,
            tone: failed ? Color.av.degraded : Color.av.stateRunning
        ) {
            if notice.applyId != nil {
                Button("Undo", action: onUndo)
                    .buttonStyle(.secondaryPill(busy: undoing))
                    .disabled(undoing)
                    .accessibilityLabel("Undo the apply")
            }
            CardLink("Open review", action: onOpenReview)
        }
        .frame(maxWidth: Self.maxWidth)
        .floatingShadow()
    }
}

/// The main window: the flat ground (`bgWindow`), the sidebar (open or as the rail)
/// and the page under the title row with its toggles. The window shows its own buttons and no
/// title.
/// The widths are in `ShellColumns`: in a narrow window the sidebar is the rail and the right
/// panel opens over the page. What the person chose stays in `AppNavigation`. A split view is not
/// used: it squeezed its sidebar column below the width the labels need.
/// One model is made by the app and passed down.
struct RootView: View {
    let model: AppModel
    @Bindable var navigation: AppNavigation
    @State private var windowButtons = WindowButtons()

    init(model: AppModel, navigation: AppNavigation = AppNavigation()) {
        self.model = model
        self.navigation = navigation
    }

    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var openedAtStart = false
    private var notices: AppliedNotices { AppliedNotices.shared }
    @State private var undoingNotice = false
    @State private var noticeFailure: String?

    var body: some View {
        GeometryReader { proxy in
            let columns = navigation.columns(windowWidth: proxy.size.width)
            let runs = navigation.page == .runs
            HStack(spacing: 0) {
                sidebar(columns.sidebar)
                VStack(spacing: 0) {
                    // The toggles sit in a row above the page, beside the
                    // window's own buttons. The run list's and the right panel's show on the
                    // Runs page only, the panel's at every width.
                    ShellPanelBar(
                        sidebarShown: sidebarShown(columns.sidebar),
                        runListShown: runs ? runListShown(columns) : nil,
                        rightPanelShown: runs
                            ? rightPanelShown(columns, windowWidth: proxy.size.width) : nil,
                        lead: windowButtons.lead(sidebarWidth: columns.sidebar.width),
                        middle: windowButtons.toggleMiddle)
                    ServiceNotice(model: model)
                    // A page wider than its place is cut here and never moves the title row.
                    page(columns) {
                        navigation.showRunList(
                            !navigation.columns(windowWidth: proxy.size.width).runList)
                    }
                    .frame(
                        minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity,
                        alignment: .topLeading
                    )
                    .environment(\.serviceReachable, model.service.isRunning)
                    .clipped()
                    // Over the page at the top right, where nobody types.
                    .overlay(alignment: .topTrailing) {
                        if let notice = notices.current {
                            appliedNotice(notice)
                                .transition(.opacity)
                        }
                    }
                    .animation(
                        .av(Tokens.Motion.open, reduceMotion: reduceMotion),
                        value: notices.current)
                }
            }
            .animation(.av(Tokens.Motion.open, reduceMotion: reduceMotion), value: columns)
            .onChange(of: columns.rightPanel) { _, place in
                // The panel over the page is of the moment: it does not come back by itself
                // when the window gets narrow again.
                if place != .over { navigation.rightPanelOver = false }
            }
            .onChange(of: navigation.page) { navigation.rightPanelOver = false }
            .onChange(of: model.account?.showsAccount == true) { _, show in
                if show { navigation.page = .settings }
            }
            .environment(\.closedKeys, model.closedKeys)
        }
        .background {
            // The reader draws nothing; the ground lies over it.
            ZStack {
                WindowButtonsReader(buttons: $windowButtons)
                Color.av.bgWindow.ignoresSafeArea()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        // The least size counts the strip of the window's buttons, so it stands inside the line
        // below; outside it the page would be pushed down by half the strip.
        .frame(minWidth: SidebarLayout.windowMinWidth, minHeight: SidebarLayout.windowMinHeight)
        .ignoresSafeArea(.container, edges: .top)
        // The window keeps its own close, minimise and zoom buttons. It shows no
        // title and no bar behind them, so nothing lies over the page.
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .onAppear {
            MainWindowOpener.shared.action = { openWindow(id: AppWindow.main) }
            // Opening the app goes to the newest run, once.
            guard !openedAtStart else { return }
            openedAtStart = true
            navigation.openNewestRun(in: model)
        }
        .onChange(of: navigation.selectedRunId) { _, id in
            if let id { model.selectedRunID = id }
        }
        // The access request sheet shows over any page, one request at a time.
        .sheet(isPresented: accessShown) {
            if let request = model.access.current {
                AccessRequestSheet(
                    request: request, runTitle: accessRunTitle(request),
                    countText: model.access.countText,
                    onAnswer: { answer in
                        Task { await model.access.answer(answer, id: request.id) }
                    }
                )
                .interactiveDismissDisabled()
                .id(request.id)
            }
        }
        // The notice of a full apply stays for 30 s.
        .task(id: notices.current) {
            guard let notice = notices.current else { return }
            undoingNotice = false
            noticeFailure = nil
            await notices.expire(notice)
        }
    }

    /// The request the sheet shows. A dismissal is not an answer: the sheet cannot be dismissed
    /// without a button (Deny is the escape key).
    private var accessShown: Binding<Bool> {
        Binding(get: { model.access.hasOpen }, set: { _ in })
    }

    private func accessRunTitle(_ request: AccessRequest) -> String {
        guard let run = model.runs.first(where: { $0.id == request.runId }) else {
            return "Run \(request.runId)"
        }
        let name = RunNaming.name(run, agent: RunsRowMapper.agentName(run.agentId))
        return run.place.map { "\(name), on \(RunPlaceText.name($0))" } ?? name
    }

    private func appliedNotice(_ notice: AppliedNotice) -> some View {
        AppliedNoticeCard(
            notice: notice, undoing: undoingNotice, failure: noticeFailure,
            onUndo: { undo(notice) },
            onOpenReview: {
                openWindow(id: ReviewWindowID.scene, value: notice.runId)
                notices.clear(notice)
            }
        )
        .padding(.horizontal, Tokens.Spacing.contentPadding)
        .padding(.top, Tokens.Spacing.s)
    }

    private func undo(_ notice: AppliedNotice) {
        guard !undoingNotice, let applyId = notice.applyId else { return }
        undoingNotice = true
        Task {
            let failure = await AppliedUndo.run(
                client: model.changesClient, runId: notice.runId, applyId: applyId)
            model.changes.invalidate(notice.runId)
            undoingNotice = false
            if let failure { noticeFailure = failure } else { notices.clear(notice) }
        }
    }

    /// The shared toggle shows whether a sidebar is drawn, open or as the rail of a narrow
    /// window, so it can always close what is there.
    private func sidebarShown(_ mode: SidebarMode) -> Binding<Bool> {
        Binding(
            get: { mode != .hidden },
            set: { navigation.sidebarOpen = $0 })
    }

    /// The run list's toggle shows what the page shows, and writes what the person chooses.
    private func runListShown(_ columns: ShellColumns) -> Binding<Bool> {
        Binding(get: { columns.runList }, set: { navigation.showRunList($0) })
    }

    private func rightPanelShown(_ columns: ShellColumns, windowWidth: CGFloat) -> Binding<Bool> {
        Binding(
            get: { columns.rightPanel != .closed },
            set: { navigation.showRightPanel($0, windowWidth: windowWidth) })
    }

    /// The numbers beside the places of the sidebar.
    private var sidebarCounts: SidebarCounts {
        SidebarCounts(
            activeRuns: model.activeRunCount,
            runsToReview: model.runs.filter { model.changes.chip(for: $0).toReview > 0 }.count)
    }

    /// The open sidebar, the rail of a narrow window, or nothing when
    /// the person closed it. Both leave the strip of the window's buttons free.
    @ViewBuilder private func sidebar(_ mode: SidebarMode) -> some View {
        switch mode {
        case .full:
            SidebarView(
                selection: $navigation.page, counts: sidebarCounts, version: model.appVersion,
                lock: model.actionLock
            )
            .padding(.top, windowButtons.sidebarStrip)
            .frame(width: SidebarLayout.fullWidth)
            .transition(.move(edge: .leading).combined(with: .opacity))
        case .rail:
            SidebarRail(
                selection: $navigation.page, counts: sidebarCounts, lock: model.actionLock
            )
            .padding(.top, windowButtons.sidebarStrip)
            .transition(.move(edge: .leading).combined(with: .opacity))
        case .hidden:
            EmptyView()
        }
    }

    @ViewBuilder private func page(
        _ columns: ShellColumns, toggleRunList: @escaping () -> Void
    ) -> some View {
        switch navigation.page {
        case .dashboard:
            DashboardPage(model: model) { navigation.page = $0 }
        case .runs:
            // The page gets what fits, so it never closes a side by itself and never writes
            // over the person's choice.
            RunsPage(
                model: model, runListShown: .constant(columns.runList),
                rightPanelShown: .constant(columns.rightPanel == .column),
                rightPanelOver: columns.rightPanel == .over,
                onCloseOver: { navigation.rightPanelOver = false },
                onToggleRunList: toggleRunList,
                onOpenImages: { navigation.page = .images })
        case .images: ImagesPage(model: model)
        case .settings: SettingsPage(model: model, tab: navigation.settingsTab)
        case .review: ReviewPage(model: model, open: { navigation.page = $0 })
        case .activity:
            ActivityPage(
                model: model.activity, events: model.changesClient as? any EventsClient,
                loader: model.changesClient as? any EventBlobLoading, newRun: newRun,
                openRun: { runId in
                    model.selectedRunID = runId
                    navigation.page = .runs
                })
        case .network:
            AllNetworkPage(
                model: model.network, events: model.changesClient as? any EventsClient,
                loader: model.changesClient as? any EventBlobLoading, newRun: newRun,
                openRules: { navigation.openSettings(.network) })
        case .context:
            ContextPage(
                model: ContextPageModel(client: model.changesClient as? any McpServersClient),
                projects: Array(Set(model.runs.map(\.cwd))).sorted(), newRun: newRun)
        case .memory:
            MemoryPage(
                model: MemoryPageModel(
                    client: model.changesClient as? any MemoryClient,
                    agentName: RunsRowMapper.agentName),
                newRun: newRun)
        }
    }

    /// Opens the New Run sheet on the Runs page, as the Dashboard does.
    private func newRun() {
        navigation.page = .runs
        model.newRunShown = true
    }
}

extension View {
    /// Applies a text style of `Tokens.textStyles` by name.
    func avStyle(_ name: String) -> some View { font(Font.av(Tokens.textStyle(name))) }
}
