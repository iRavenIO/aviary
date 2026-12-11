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
/// window on the Settings page, spec 5.1 and ruling S14).
@MainActor @Observable final class AppNavigation {
    var page: SidebarPage = .runs
    /// The run the session page shows; nil lets the page pick the newest run.
    var selectedRunId: String?
    /// Whether the person wants the sidebar open. The window may still show the rail while it
    /// is too narrow (`SidebarLayout.mode`).
    var sidebarOpen = true
    /// Whether the Runs page's right panel is open (finding F4, ruling H1). Kept here, as the
    /// sidebar's state is, so it outlives a visit to another page.
    var rightPanelShown = true
    /// Whether the Runs page's run list is open (ruling H1). Hiding it keeps the open run.
    var runListShown = true
    init(page: SidebarPage = .runs) { self.page = page }

    /// Goes to the Runs page at the newest run with the sidebar collapsed (ruling E73).
    func openNewestRun(in model: AppModel) {
        page = .runs
        selectedRunId = model.newestRunId
        sidebarOpen = false
        if let id = selectedRunId { model.selectedRunID = id }
    }
}

/// Opens the main window (ruling E73). The root view hands over its `OpenWindowAction`; before
/// that, or when it fails to make a window, the existing window with the main identifier is used.
@MainActor final class MainWindowOpener {
    static let shared = MainWindowOpener()

    /// Set by `RootView` when it appears.
    var action: (() -> Void)?
    /// The app menu's `openWindow`, captured when SwiftUI builds the menu at launch
    /// (`AviaryApp`). The menu exists before any window, so this works when the main window
    /// was never opened (B1).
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

/// The card of a full apply (C64): "Applied 2 files to my-project." with Undo and "Open
/// review". Undo shows only while the apply can be undone; a failed Undo shows its sentence.
struct AppliedNoticeCard: View {
    let notice: AppliedNotice
    var undoing = false
    var failure: String?
    let onUndo: () -> Void
    let onOpenReview: () -> Void

    var body: some View {
        ZStack(alignment: .trailing) {
            NoticeCard(
                title: notice.text,
                message: failure
                    ?? (notice.applyId == nil
                        ? "Open the review to see the files."
                        : "Undo puts the files back as they were before the apply."),
                symbol: failure == nil ? "checkmark.circle" : "exclamationmark.triangle",
                tone: failure == nil ? Color.av.accent : Color.av.errorWord)
            HStack(spacing: Tokens.Spacing.s) {
                if notice.applyId != nil {
                    Button("Undo", action: onUndo)
                        .buttonStyle(.secondaryPill(busy: undoing))
                        .disabled(undoing)
                        .accessibilityLabel("Undo the apply")
                }
                Button("Open review", action: onOpenReview)
                    .buttonStyle(.secondaryPill)
            }
            .padding(.trailing, Tokens.Spacing.m)
        }
    }
}

/// The main window (spec 5.1): the window's one ground (`WindowBackdrop`), the sidebar (open or
/// as the rail) and the page. The right panel is a column of the Runs page, not of the window
/// (ruling H1). The window shows its own buttons and no title (ruling E100): the panel toggles
/// are in a row above the page.
/// The open sidebar has a fixed width and becomes the rail by itself while the window is too
/// narrow for it (`SidebarLayout`), so no label is ever cut. A split view is not used: it
/// squeezed its sidebar column below the width the labels need.
/// One model is made by the app and passed down.
struct RootView: View {
    let model: AppModel
    @Bindable var navigation: AppNavigation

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
            let mode = SidebarLayout.mode(
                chosenOpen: navigation.sidebarOpen, windowWidth: proxy.size.width,
                pageMinWidth: SidebarLayout.pageMinWidth)
            HStack(spacing: 0) {
                sidebar(mode)
                VStack(spacing: 0) {
                    // Rulings E100 and H1: the toggles sit in a thin row above the page, level
                    // with the window's own buttons. The run list's and the right panel's show
                    // on the Runs page only.
                    let runs = navigation.page == .runs
                    ShellPanelBar(
                        sidebarShown: sidebarShown(mode),
                        runListShown: runs ? $navigation.runListShown : nil,
                        rightPanelShown: runs ? $navigation.rightPanelShown : nil,
                        clearsWindowButtons: mode != .full)
                    ServiceNotice(model: model)
                    if let notice = notices.current {
                        appliedNotice(notice)
                    }
                    page
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .environment(\.serviceReachable, model.service.isRunning)
                }
            }
            .animation(.av(Tokens.Motion.hover, reduceMotion: reduceMotion), value: mode)
        }
        .background { WindowBackdrop() }
        .ignoresSafeArea(.container, edges: .top)
        // Ruling E100: the window keeps its own close, minimise and zoom buttons. It shows no
        // title and no bar behind them, so nothing lies over the page.
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // Spec 4.5 and `SidebarLayout`: the window holds at least the rail and a page.
        .frame(minWidth: SidebarLayout.windowMinWidth, minHeight: SidebarLayout.windowMinHeight)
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
        // C7: the access request sheet shows over any page, one request at a time.
        .sheet(isPresented: accessShown) {
            if let request = model.access.current {
                AccessRequestSheet(
                    request: request, runTitle: accessRunTitle(request),
                    countText: model.access.countText,
                    onAnswer: { answer in Task { await model.access.answer(answer) } }
                )
                .interactiveDismissDisabled()
                .id(request.id)
            }
        }
        // C64: the notice of a full apply stays for 30 s.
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
        return "\(RunsRowMapper.agentName(run.agentId)) run in \(run.projectId)"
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
        .padding(.bottom, Tokens.Spacing.s)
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
    /// window, so it can always close what is there (owner's request, 6 December 2026).
    private func sidebarShown(_ mode: SidebarMode) -> Binding<Bool> {
        Binding(
            get: { mode != .hidden },
            set: { navigation.sidebarOpen = $0 })
    }

    /// The open sidebar, the rail of a window too narrow for it (plan 3.2 and ruling G2), or
    /// nothing when the owner closed it. Both start below the window's top strip, so the
    /// window's buttons stay clear.
    @ViewBuilder private func sidebar(_ mode: SidebarMode) -> some View {
        switch mode {
        case .full:
            SidebarView(
                selection: $navigation.page, activeRunCount: model.activeRunCount,
                version: model.appVersion
            )
            .padding(.top, ShellPanelMetrics.barHeight)
            .frame(width: SidebarLayout.fullWidth)
            .transition(.move(edge: .leading).combined(with: .opacity))
        case .rail:
            SidebarRail(selection: $navigation.page, activeRunCount: model.activeRunCount)
                .padding(.top, ShellPanelMetrics.barHeight)
                .transition(.move(edge: .leading).combined(with: .opacity))
        case .hidden:
            EmptyView()
        }
    }

    @ViewBuilder private var page: some View {
        switch navigation.page {
        case .dashboard:
            DashboardPage(model: model) { navigation.page = $0 }
        case .runs:
            RunsPage(
                model: model, runListShown: $navigation.runListShown,
                rightPanelShown: $navigation.rightPanelShown)
        case .images: ImagesPage(model: model)
        case .settings: SettingsPage(model: model)
        case .review: ReviewPage(model: model)
        case .activity:
            ActivityPage(
                model: model.activity, events: model.changesClient as? any EventsClient,
                loader: model.changesClient as? any EventBlobLoading
            ) { runId in
                model.selectedRunID = runId
                navigation.page = .runs
            }
        case .network:
            AllNetworkPage(
                model: model.network, events: model.changesClient as? any EventsClient,
                loader: model.changesClient as? any EventBlobLoading
            ) { navigation.page = $0 }
        case .context:
            ContextPage(
                model: ContextPageModel(client: model.changesClient as? any McpServersClient),
                projects: Array(Set(model.runs.map(\.cwd))).sorted())
        case .memory:
            MemoryPage(model: MemoryPageModel(client: model.changesClient as? any MemoryClient))
        }
    }
}

extension View {
    /// Applies a typography style of spec 4.4 by name: font, upper case and tracking.
    func avStyle(_ name: String) -> some View {
        let style = Tokens.textStyle(name)
        return
            self
            .font(Font.av(style))
            .textCase(style.uppercase ? .uppercase : nil)
            .tracking(style.tracking)
    }
}

/// Page title in the `title` style, padded like the content area (spec 4.5).
struct PageHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .avStyle("title")
            .foregroundStyle(Color.av.textPrimary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A centred empty state: one message, no action (the actions of spec 5.22 belong to
/// pages that M0 hides, or to buttons that would do nothing yet).
struct EmptyState: View {
    let message: Text

    var body: some View {
        message
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(Tokens.Spacing.contentPadding)
    }
}
