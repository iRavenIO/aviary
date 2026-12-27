import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

@testable import AviaryAppCore

/// The frame of the main window in a real window with its three buttons: the sizes and forms of
/// the iRaven design. The pictures go to `.build/render`.
@MainActor @Suite(.serialized) struct DesignFrameRenderTests {
    static let sizes: [CGSize] = [
        CGSize(width: 900, height: 600), CGSize(width: 1024, height: 700),
        CGSize(width: 1280, height: 800), CGSize(width: 1600, height: 1000),
    ]

    /// A window as the app makes it: its content goes up to the top edge, under the buttons.
    static func window<V: View>(_ view: V, size: CGSize, scheme: ColorScheme) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let host = NSHostingView(
            rootView: view.environment(\.avLoadingDelay, 0).environment(\.colorScheme, scheme))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(size)
        host.layoutSubtreeIfNeeded()
        return window
    }

    static func settle(_ window: NSWindow, milliseconds: Int = 900) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    /// Draws the window with its own buttons.
    static func picture(_ window: NSWindow, name: String, scheme: ColorScheme) throws {
        let frame = try #require(window.contentView?.superview)
        let rep = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        let folder = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(
            to: folder.appendingPathComponent(
                "frame-\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func runsAtEveryWidth(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        let navigation = AppNavigation()
        for size in Self.sizes {
            let window = Self.window(
                RootView(model: model, navigation: navigation), size: size, scheme: scheme)
            try await Self.settle(window)
            for sidebar in [true, false] {
                for panel in [true, false] {
                    navigation.sidebarOpen = sidebar
                    navigation.runListShown = true
                    navigation.showRightPanel(panel, windowWidth: size.width)
                    try await Self.settle(window)
                    let columns = navigation.columns(windowWidth: size.width)
                    #expect((columns.rightPanel != .closed) == panel)
                    let form = "\(columns.sidebar)-panel-\(panel ? "open" : "closed")"
                    try Self.picture(
                        window, name: "runs-\(Int(size.width))-\(form)", scheme: scheme)
                }
            }
            window.contentView = nil
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func dashboardAtEveryWidth(scheme: ColorScheme) async throws {
        let model = try await PageFixture.fullModel()
        for size in Self.sizes {
            let navigation = AppNavigation()
            let window = Self.window(
                RootView(model: model, navigation: navigation), size: size, scheme: scheme)
            try await Self.settle(window)
            navigation.sidebarOpen = true
            try await Self.settle(window)
            navigation.page = .dashboard
            // A window that is not on the screen moves on only when it is drawn.
            for _ in 0..<4 {
                try await Self.settle(window)
                window.displayIfNeeded()
            }
            try Self.picture(window, name: "dashboard-\(Int(size.width))", scheme: scheme)
            window.contentView = nil
        }
    }

    /// F8 in the whole window, F10 over the page and F11, the Runs page with no run.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func noticesInTheWindow(scheme: ColorScheme) async throws {
        let size = Self.sizes[0]
        let away = try await ModelFixture.model(service: .unreachable)
        let navigation = AppNavigation()
        let window = Self.window(
            RootView(model: away, navigation: navigation), size: size, scheme: scheme)
        try await Self.settle(window)
        navigation.sidebarOpen = true
        try await Self.settle(window)
        try Self.picture(window, name: "offline-empty", scheme: scheme)
        window.contentView = nil

        let model = try await PageFixture.fullModel()
        let notice = AppliedNotice(
            runId: "r-frame", project: "notes-api", count: 2, applyId: "ap1")
        AppliedNotices.shared.show(notice)
        defer { AppliedNotices.shared.clear(notice) }
        let other = AppNavigation()
        let second = Self.window(
            RootView(model: model, navigation: other), size: size, scheme: scheme)
        try await Self.settle(second, milliseconds: 600)
        try Self.picture(second, name: "applied-over-page", scheme: scheme)
        second.contentView = nil
    }

    /// F7 to F10, each state, wide and in a narrow place.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func everyNotice(scheme: ColorScheme) throws {
        let applied = AppliedNotice(runId: "r1", project: "notes-api", count: 2, applyId: "ap1")
        let otherCopy =
            "Another copy of Aviary runs the background service "
            + "(/Users/preview-fixture/Applications/Aviary.app/Contents/MacOS/aviaryd). "
            + "Quit that copy first, then choose Try again."
        let away = "Could not reach the background service. Aviary stopped after 5 tries."
        let view = VStack(spacing: Tokens.Spacing.m) {
            ServiceNoticeCard(notice: .starting(recovering: false), retrying: false) {}
            ServiceNoticeCard(notice: .starting(recovering: true), retrying: false) {}
            ServiceNoticeCard(notice: .away(reason: away), retrying: false) {}
            ServiceNoticeCard(notice: .away(reason: away), retrying: true) {}
            ServiceNoticeCard(notice: .away(reason: otherCopy), retrying: false) {}
            ServiceNoticeCard(
                notice: .away(reason: InstallLocation.dragSentence), retrying: false
            ) {}
            AppliedNoticeCard(notice: applied, onUndo: {}, onOpenReview: {})
            AppliedNoticeCard(notice: applied, undoing: true, onUndo: {}, onOpenReview: {})
            AppliedNoticeCard(
                notice: applied, failure: AppliedUndo.failedSentence, onUndo: {}, onOpenReview: {})
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.vertical, Tokens.Spacing.l)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "frame-notices", scheme: scheme, width: 852, height: 1000)
        try ShellRenderTests.render(
            view, name: "frame-notices-narrow", scheme: scheme, width: 420, height: 1400)
    }

    // MARK: What the frame decides

    @Test func theWidthNeverChangesTheChoice() {
        let navigation = AppNavigation()
        #expect(
            navigation.columns(windowWidth: 1280)
                == ShellColumns(sidebar: .full, runList: true, rightPanel: .column))
        #expect(
            navigation.columns(windowWidth: 1179)
                == ShellColumns(sidebar: .full, runList: true, rightPanel: .closed))
        #expect(
            navigation.columns(windowWidth: 999)
                == ShellColumns(sidebar: .rail, runList: true, rightPanel: .closed))
        // Open over the page, then closed there: the choice for a wide window stays.
        navigation.showRightPanel(true, windowWidth: 999)
        #expect(navigation.columns(windowWidth: 999).rightPanel == .over)
        #expect(navigation.columns(windowWidth: 999).runList)
        navigation.showRightPanel(false, windowWidth: 999)
        #expect(navigation.columns(windowWidth: 999).rightPanel == .closed)
        #expect(navigation.rightPanelShown && navigation.sidebarOpen && navigation.runListShown)
        #expect(navigation.columns(windowWidth: 1280).rightPanel == .column)
    }

    /// From 1180 pt a window with the open sidebar may still be too narrow for list, run and
    /// panel: the side opened last stays, and the other choice comes back with the room.
    @Test func theSideOpenedLastStays() {
        let navigation = AppNavigation()
        #expect(navigation.columns(windowWidth: 1180).rightPanel == .column)
        #expect(!navigation.columns(windowWidth: 1180).runList)
        navigation.showRunList(true)
        #expect(navigation.columns(windowWidth: 1180).runList)
        #expect(navigation.columns(windowWidth: 1180).rightPanel == .closed)
        #expect(navigation.columns(windowWidth: 1280).rightPanel == .column)
        #expect(navigation.columns(windowWidth: 1280).runList)
    }

    /// The first toggle starts right of the window's buttons with the sidebar as the rail and
    /// hidden; beside the open sidebar nothing lies over the row. In full screen there are no
    /// buttons.
    @Test func theTitleRowStaysClearOfTheWindowButtons() throws {
        let window = Self.window(Color.clear, size: Self.sizes[0], scheme: .light)
        let buttons = WindowButtons.read(window)
        let zoom = try #require(window.standardWindowButton(.zoomButton))
        let end = zoom.convert(zoom.bounds, to: nil).maxX
        #expect(buttons.trailing == end)
        for mode in [SidebarMode.full, .rail, .hidden] {
            let start =
                mode.width + buttons.lead(sidebarWidth: mode.width)
                + ShellPanelMetrics.toggleInset
            #expect(start >= end, "\(mode)")
        }
        // Beside the open sidebar the first icon stands on the column of the page.
        #expect(buttons.lead(sidebarWidth: SidebarMode.full.width) == 0)
        #expect(
            ShellPanelMetrics.toggleInset + (Tokens.Control.height - Tokens.SymbolSize.place) / 2
                == Tokens.Spacing.contentPadding)
        #expect(
            buttons.toggleMiddle == window.frame.height - zoom.convert(zoom.bounds, to: nil).midY)
        let bottom = zoom.convert(zoom.bounds, to: nil).minY
        #expect(window.frame.height - bottom <= buttons.sidebarStrip)
        print("FRAME buttons end \(end), lower edge \(window.frame.height - bottom)")
        let full = WindowButtons(trailing: end, fullScreen: true)
        #expect(full.lead(sidebarWidth: 0) == 0)
        #expect(full.sidebarStrip == 0)
    }

    @Test func theSidebarKeysGoOverTheGroups() {
        #expect(SidebarKeys.places.first == .dashboard && SidebarKeys.places.last == .settings)
        #expect(SidebarKeys.page(after: .downArrow, from: .runs) == .review)
        #expect(SidebarKeys.page(after: .upArrow, from: .images) == .memory)
        #expect(SidebarKeys.page(after: .downArrow, from: .images) == .settings)
        #expect(SidebarKeys.page(after: .downArrow, from: .settings) == nil)
        #expect(SidebarKeys.page(after: .upArrow, from: .dashboard) == nil)
        #expect(SidebarKeys.page(after: .home, from: .memory) == .dashboard)
        #expect(SidebarKeys.page(after: .end, from: .memory) == .settings)
    }

    @Test func theSidebarCountsOnlyWhatTheAppKnows() {
        let counts = SidebarCounts(activeRuns: 2, runsToReview: 1)
        #expect(counts.count(.runs) == 2 && counts.count(.review) == 1)
        #expect(counts.count(.memory) == 0 && counts.count(.network) == 0)
        #expect(counts.word(.runs) == "active" && counts.word(.review) == "run to review")
        #expect(SidebarCounts(runsToReview: 3).word(.review) == "runs to review")
    }

    @Test func theNoticeSaysWhatIsKeptAndWhatToDo() {
        let down = ServiceNoticeText.away(reason: "No answer.")
        #expect(down.kind == .down && down.offersRetry)
        #expect(down.message == "No answer. " + ServiceNoticeText.kept)
        let copy = ServiceNoticeText.away(
            reason: ServiceNoticeText.otherCopyStart + " the background service (x). Quit it.")
        #expect(copy.kind == .otherCopy && copy.offersRetry)
        // Nothing runs from a disk image, so there is nothing to try again.
        let move = ServiceNoticeText.away(reason: InstallLocation.dragSentence)
        #expect(move.kind == .moveFirst && !move.offersRetry)
        #expect(AppModel.otherCopyText("x").hasPrefix(ServiceNoticeText.otherCopyStart))
    }

    /// Down goes to the next place in a real window, once the keyboard is in the sidebar.
    @Test func theArrowKeysMoveInAWindow() async throws {
        let navigation = AppNavigation(page: .dashboard)
        let window = Self.window(
            SidebarHost(navigation: navigation), size: CGSize(width: 220, height: 600),
            scheme: .light)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Self.settle(window)
        window.selectNextKeyView(nil)
        try await Self.settle(window)
        for code in [UInt16(125), 125, 126] {
            let text = code == 125 ? "\u{F701}" : "\u{F700}"
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                    keyCode: code))
            window.sendEvent(event)
            try await Self.settle(window, milliseconds: 80)
        }
        #expect(navigation.page == .runs)
        try await Self.settle(window)
        try Self.picture(window, name: "sidebar-keyboard", scheme: .light)
    }

    /// Cmd-N with the window closed: the Runs page comes up with the request already set, and
    /// the sheet opens.
    @Test func newRunOpensWithAWindowThatWasClosed() async throws {
        let model = try await PageFixture.fullModel()
        model.newRunShown = true
        let window = Self.window(
            RootView(model: model, navigation: AppNavigation()), size: Self.sizes[2],
            scheme: .light)
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        try await Self.settle(window, milliseconds: 1000)
        #expect(window.attachedSheet != nil)
        model.newRunShown = false
        try await Self.settle(window, milliseconds: 600)
    }

    // MARK: The menu bar

    /// The picture with the point is another one, a template too, and keeps the raven.
    @Test func menuBarIconHasAPictureForARequest() throws {
        var root = ShellRenderTests.renderDirectory
        for _ in 0..<2 { root.deleteLastPathComponent() }
        let raven = try #require(
            NSImage(
                contentsOf: root.appendingPathComponent(
                    "apps/Aviary/Resources/Assets.xcassets/MenuBarIcon.imageset/"
                        + "raven-template-36.png")))
        let rest = MenuBarIcon.image(raven: raven, requestOpen: false)
        let open = MenuBarIcon.image(raven: raven, requestOpen: true)
        #expect(rest.isTemplate && open.isTemplate)
        #expect(rest.size == open.size)
        #expect(rest.accessibilityDescription == "Aviary")
        #expect(open.accessibilityDescription == "Aviary: an agent asks for access")
        #expect(rest.tiffRepresentation != open.tiffRepresentation)
        let view = HStack(spacing: Tokens.Spacing.l) {
            ForEach([rest, open], id: \.self) { image in
                Image(nsImage: image).renderingMode(.template)
                Image(nsImage: image).renderingMode(.template).resizable()
                    .frame(width: 90, height: 90)
            }
        }
        .foregroundStyle(Color.av.textPrimary)
        .padding(Tokens.Spacing.l)
        .background(Color.av.bgWindow)
        for scheme in [ColorScheme.dark, .light] {
            try ShellRenderTests.render(
                view, name: "frame-menu-bar-icon", scheme: scheme, width: 320, height: 122)
        }
    }
}

private struct SidebarHost: View {
    @Bindable var navigation: AppNavigation
    var body: some View { SidebarView(selection: $navigation.page) }
}
