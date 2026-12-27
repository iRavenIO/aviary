import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// Reads views the way VoiceOver does, inside the test process and in a window that is never shown.
/// A label that reaches a selectable text with no accessibility element between them makes SwiftUI
/// ask itself for the label without end, and the process ends. It happens to a view that appears
/// while a reader is there, so the walk starts on an empty window.
@MainActor final class AccessibilityWalk {
    @MainActor @Observable final class Stage { var view: AnyView? }

    private struct Host: View {
        let stage: Stage
        var body: some View {
            VStack(spacing: 0) {
                Text("Start").frame(height: 20)
                if let view = stage.view { view } else { Color.clear }
            }
        }
    }

    struct Element: Equatable {
        var role: String
        var label: String
        var value: String
    }

    /// What a reader asks for, by the old names that a past crash went through.
    private static let attributes = [
        "AXRole", "AXSubrole", "AXRoleDescription", "AXTitle", "AXDescription", "AXLabel",
        "AXValue", "AXHelp", "AXIdentifier", "AXTitleUIElement", "AXEnabled",
    ]

    private let stage = Stage()
    private let window: NSWindow
    private let host: NSHostingView<AnyView>

    init(size: CGSize) {
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(
            rootView: AnyView(
                Host(stage: stage).frame(width: size.width, height: size.height)
                    .environment(\.avLoadingDelay, 0)))
        host.sizingOptions = []
        window.contentView = host
        // SwiftUI builds its accessibility tree only once a reader has said that it is there.
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(true),
            with: "AXEnhancedUserInterface")
        settle()
        _ = read()
    }

    /// Shows the view and gives every element a reader finds in it.
    func elements(of view: some View) -> [Element] {
        stage.view = AnyView(view)
        settle()
        _ = read()
        settle()
        return read()
    }

    func close() {
        stage.view = nil
        settle()
        window.contentView = nil
    }

    private func settle() {
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private func read() -> [Element] {
        var found: [Element] = []
        visit(host, depth: 0, into: &found)
        return found
    }

    private func visit(_ element: NSObject, depth: Int, into found: inout [Element]) {
        guard depth < 80 else { return }
        for name in Self.attributes { _ = Self.value(element, name) }
        if let modern = element as? any NSAccessibilityProtocol {
            _ = modern.accessibilityRole()
            _ = modern.accessibilityTitle()
            _ = modern.accessibilityLabel()
            _ = modern.accessibilityValue()
            _ = modern.accessibilityTitleUIElement()
        }
        found.append(
            Element(
                role: Self.value(element, "AXRole") as? String ?? "",
                label: Self.value(element, "AXDescription") as? String ?? "",
                value: Self.value(element, "AXValue") as? String ?? ""))
        for child in Self.value(element, "AXChildren") as? [NSObject] ?? [] {
            visit(child, depth: depth + 1, into: &found)
        }
    }

    /// The call AppKit makes for a reader in another process.
    private static func value(_ element: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString("_accessibilityValueForAttribute:clientError:")
        guard element.responds(to: selector) else { return nil }
        typealias Call =
            @convention(c) (NSObject, Selector, NSString, UnsafeMutablePointer<Int>) ->
            Unmanaged<AnyObject>?
        var error = 0
        return unsafeBitCast(element.method(for: selector), to: Call.self)(
            element, selector, name as NSString, &error)?.takeUnretainedValue()
    }
}

/// Every main page and the tabs of a run can be read to the end.
@MainActor @Suite(.serialized) struct AccessibilityWalkTests {
    static let size = CGSize(width: 1040, height: 900)

    private func walk(_ view: some View, _ name: String) {
        let walk = AccessibilityWalk(size: Self.size)
        defer { walk.close() }
        let elements = walk.elements(of: view)
        #expect(elements.count > 5, "\(name): the reader found \(elements.count) elements")
    }

    /// Few lines show the log as it is, many put it in a scroll view.
    @Test(arguments: [3, 300])
    func imagesWhileABuildGoesOn(lines: Int) async throws {
        let model = try await ModelFixture.model(
            service: .building((1...lines).map { "Line \($0)" }), runs: ModelFixture.sampleRuns,
            images: [ModelFixture.readyBase])
        #expect(model.isBuilding && model.baseImage != nil)
        let walk = AccessibilityWalk(size: CGSize(width: 1040, height: 1600))
        defer { walk.close() }
        let elements = walk.elements(of: ImagesPage(model: model))
        let logs = elements.filter { $0.label == "Build log" }.map(\.role)
        #expect(logs.count { ["AXGroup", "AXScrollArea"].contains($0) } == 1, "\(logs)")
        #expect(elements.contains { $0.value == "Line \(lines)" })
        await model.shutdown()
    }

    @Test func mainPages() async throws {
        let model = try await PageFixture.fullModel()
        walk(DashboardPage(model: model, now: { ModelFixture.now }), "dashboard")
        walk(
            RunsPage(model: model, now: { ModelFixture.now }, runListShown: .constant(true)),
            "runs")
        walk(
            ReviewPage(
                model: model, list: ReviewListModel(client: nil, loaded: true),
                now: { ModelFixture.now }), "review")
        let activity = ActivityModel(
            client: FixedAllEventsClient(page: ActivityRenderTests.page),
            now: { ActivityRenderTests.now }, timeZone: ActivityRenderTests.utc)
        await activity.refresh()
        walk(ActivityPage(model: activity), "activity")
        let network = AllNetworkModel(
            client: FixedNetworkClient(
                hosts: AllNetworkRenderTests.hosts, page: AllNetworkRenderTests.requests),
            geo: GeoDataLoader.shared, now: { AllNetworkRenderTests.now },
            timeZone: AllNetworkRenderTests.utc)
        await network.refresh()
        walk(AllNetworkPage(model: network), "network")
        let context = ContextPageModel(client: FixedMcpClient(reply: ContextRenderTests.reply))
        await context.refresh()
        walk(ContextPage(model: context, projects: ["/Users/x/web"]), "context")
        walk(ImagesPage(model: model), "images")
        walk(ImagesPage(model: model, tab: .container), "container images")
        let memory = MemoryPageModel(client: MemoryRenderTests.client())
        await memory.refresh()
        walk(MemoryPage(model: memory), "memory")
        await model.shutdown()
    }

    @Test(arguments: SettingsTab.allCases)
    func settings(tab: SettingsTab) async throws {
        let home = NSTemporaryDirectory() + "av-walk-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let model = try await PageFixture.fullModel()
        walk(
            SettingsPage(
                model: model, loginItem: FakeLoginItem(), defaults: MemoryDefaults(), tab: tab,
                desktop: ClaudeDesktopModel(
                    setup: DesktopSSHSetup(home: home),
                    client: ClaudeDesktopRenderTests.FakeDesktop(), executable: "/bin/sh"),
                home: URL(fileURLWithPath: home, isDirectory: true)), "settings \(tab.rawValue)")
        await model.shutdown()
    }

    @Test func tabsOfARun() async throws {
        let models = await RunTabsWidthRenderTests.fullModels()
        for tab in RunTabsWidthRenderTests.Tab.allCases {
            walk(RunTabsWidthRenderTests.tab(tab, models), tab.rawValue)
        }
        walk(
            RunTerminalTab(
                run: ModelFixture.sampleRuns[1], client: nil, preview: "$", onResume: {},
                onDelete: {}), "terminal")
        walk(
            RunContextTab(
                events: ContextTimelineRenderTests.events, loaded: true, selectedRequest: 10),
            "context")
        walk(
            NewRunSheet(
                agents: [NewRunAgent(id: "codex", title: "Codex", effortLevels: ["low", "high"])],
                errorText: "The run was not started.", onStart: { _ in }, onCancel: {}),
            "new run")
    }
}
