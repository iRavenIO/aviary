import AppKit
import AviaryAppCore
import AviaryDesignSystem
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
    var sidebarVisibility: NavigationSplitViewVisibility = .all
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
        sidebarVisibility = .detailOnly
        if let id = selectedRunId { model.selectedRunID = id }
    }
}

/// Opens the main window (ruling E73). The root view hands over its `OpenWindowAction`; before
/// that, or when it fails to make a window, the existing window with the main identifier is used.
@MainActor final class MainWindowOpener {
    static let shared = MainWindowOpener()

    /// Set by `RootView` when it appears.
    var action: (() -> Void)?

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
        } else {
            action?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// The main window (spec 5.1): a NavigationSplitView with the sidebar and one content column.
/// The content column is a NavigationStack. The right panel is a column of the Runs page, not
/// of the window (ruling H1). The window shows its own buttons and no title (ruling E100): the
/// panel toggles are in a row above the page.
/// One model is made by the app and passed down.
struct RootView: View {
    let model: AppModel
    @Bindable var navigation: AppNavigation

    init(model: AppModel, navigation: AppNavigation = AppNavigation()) {
        self.model = model
        self.navigation = navigation
    }

    @Environment(\.openWindow) private var openWindow
    @State private var openedAtStart = false

    /// The sidebar's visibility as shown or hidden, for the shared toggle.
    private var sidebarShown: Binding<Bool> {
        Binding(
            get: { navigation.sidebarVisibility != .detailOnly },
            set: { navigation.sidebarVisibility = $0 ? .all : .detailOnly })
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $navigation.sidebarVisibility) {
            SidebarView(selection: $navigation.page, activeRunCount: model.activeRunCount)
                .shellPanelWidth(.leading)
                // The shared toggles of `ShellPanelBar` replace the system's.
                .toolbar(removing: .sidebarToggle)
        } detail: {
            NavigationStack {
                HStack(spacing: 0) {
                    // Plan 3.2 and ruling G2: closed, the sidebar stays as a rail of tiles. The
                    // split view hides its column fully, so the rail is part of this column,
                    // below the top row and so clear of the window's buttons.
                    if !sidebarShown.wrappedValue {
                        SidebarRail(
                            selection: $navigation.page, activeRunCount: model.activeRunCount
                        )
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    Group {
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
                            ActivityPage(model: model.activity) { runId in
                                model.selectedRunID = runId
                                navigation.page = .runs
                            }
                        case .network:
                            AllNetworkPage(model: model.network) { navigation.page = $0 }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                // Rulings E100 and H1: the toggles sit in a thin row above the page. The run
                // list's and the right panel's show on the Runs page only.
                .safeAreaInset(edge: .top, spacing: 0) {
                    let runs = navigation.page == .runs
                    ShellPanelBar(
                        sidebarShown: sidebarShown,
                        runListShown: runs ? $navigation.runListShown : nil,
                        rightPanelShown: runs ? $navigation.rightPanelShown : nil,
                        clearsWindowButtons: !sidebarShown.wrappedValue)
                }
                .background(Color.av.bgWindow.ignoresSafeArea())
                // The row lies in the window's top strip, level with the window's own buttons.
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        // Ruling E100: the window keeps its own close, minimise and zoom buttons. It shows no
        // title and no bar behind them, so nothing lies over the page.
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // Spec 4.5: main window 1280 x 800 at first launch (set by the scene), minimum 1024 x 680.
        .frame(minWidth: 1024, minHeight: 680)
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
