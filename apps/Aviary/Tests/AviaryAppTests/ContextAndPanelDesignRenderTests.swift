import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

private final class PanelEventsClient: EventsClient, @unchecked Sendable {
    let list: [Event]
    init(_ list: [Event]) { self.list = list }

    func events(_ request: EventsRequest) async throws -> EventsPage {
        let pool = list.filter { e in request.kinds.map { $0.contains(e.kind) } ?? true }
        return EventsPage(events: pool, lastId: pool.last?.id ?? 0, hasMore: false, state: .running)
    }

    func networkCoverage(runId: String) async throws -> NetworkCoverage {
        NetworkCoverage(
            connections: 0, inspected: 0, metadataOnly: 0, blocked: 0, droppedIPv6Packets: 0)
    }
}

/// The Context tab and the panel at the right of a run in the iRaven design, light and dark, at
/// the widths they get in a window of 900, 1024, 1280 and 1600 points. Words one and a half times
/// as long are the same as two thirds of the width, so each is drawn at that too. The tests check
/// that nothing is wider than its place; looks are judged by a person in `.build/render/`.
@MainActor @Suite struct ContextAndPanelDesignRenderTests {
    /// The place of a run's tab at each width of the window: without the sidebar or its rail, the
    /// list of runs, the panel from 1180 points on, the separators and the margins.
    static let tabWidths: [(window: Int, width: CGFloat)] = [
        (900, 558), (1024, 510), (1280, 505), (1600, 825),
    ]
    static let longWords = 1.5

    private static var directory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private static func size(_ view: some View, width: CGFloat) -> CGSize {
        let host = NSHostingController(
            rootView: AnyView(view.environment(\.avStaticLayout, true)))
        return host.sizeThatFits(in: CGSize(width: width, height: 100_000))
    }

    /// Draws a view on the window's ground at its own height, or at `height`.
    private static func draw(
        _ view: some View, name: String, scheme: ColorScheme, width: CGFloat,
        height: CGFloat? = nil, padding: CGFloat = Tokens.Spacing.l
    ) throws {
        let natural = size(
            view.frame(width: width).fixedSize(horizontal: false, vertical: true), width: width)
        let framed =
            view
            .frame(
                width: width, height: height ?? min(natural.height, 6_000), alignment: .topLeading
            )
            .padding(padding)
            .background(Color.av.bgWindow)
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
            .environment(\.avLoadingDelay, 0)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 1.5
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(
            to: directory.appendingPathComponent(
                "t8-\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    // MARK: The Context tab

    private static func tools(active: Bool = true) -> RunToolsModel {
        RunToolsModel(
            runId: "run_01ARZ3NDEKTSV4RRFFQ69G5FAV", runActive: active,
            servers: [
                McpServerRow(name: "github", source: .project, transport: .stdio, way: nil),
                McpServerRow(name: "linear", source: .project, transport: .http, way: nil),
                McpServerRow(name: "idle", source: .claudeUser, transport: .stdio, way: .off),
            ], disabled: ["linear"], pendingRestart: true)
    }

    private static func tab(selected: Int? = nil) -> some View {
        let events = ContextToolsRenderTests.events
        let calls = SubagentLinks.calls(events: events)
        return RunContextTab(
            events: events, loaded: true, selectedRequest: selected, tools: tools(),
            openSubagents: Set(calls.prefix(1).map(\.id)))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func contextTabAtEveryWidth(scheme: ColorScheme) throws {
        for place in Self.tabWidths {
            let view = Self.tab(selected: 10)
            #expect(Self.size(view, width: place.width).width <= place.width)
            try Self.draw(
                view, name: "context-\(place.window)", scheme: scheme, width: place.width)
        }
        let narrow = (505 / Self.longWords).rounded()
        #expect(Self.size(Self.tab(selected: 10), width: narrow).width <= narrow)
        try Self.draw(
            Self.tab(selected: 10), name: "context-long-words", scheme: scheme, width: narrow)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func contextTabStates(scheme: ColorScheme) throws {
        try Self.draw(
            VStack(spacing: Tokens.Spacing.xl) {
                RunContextTab(events: [], loaded: false).frame(height: 200)
                RunContextTab(events: [], loaded: true).frame(height: 280)
                RunContextTab(events: [], loaded: true, neverStarted: true).frame(height: 280)
            }, name: "context-states", scheme: scheme, width: 505, height: 820)
        try Self.draw(
            ContextToolsView(model: Self.tools(active: false), events: []),
            name: "context-tools-ended", scheme: scheme, width: 505)
    }

    @Test func aRequestIsPickedWithTheKeys() {
        let selection = ContextSelection(ordinal: nil)
        selection.move(by: -1, count: 0)
        #expect(selection.ordinal == nil)
        selection.move(by: -1, count: 20)
        #expect(selection.ordinal == 19)
        selection.move(by: 1, count: 20)
        #expect(selection.ordinal == 19)
        selection.move(by: -1, count: 20)
        #expect(selection.ordinal == 18)
        selection.move(to: 0, count: 20)
        selection.move(by: -1, count: 20)
        #expect(selection.ordinal == 0)
    }

    // MARK: The panel

    private static func panel(
        _ events: [Event], open: Set<String> = []
    ) async -> some View {
        var run = ModelFixture.sampleRuns[0]
        run.cwd = "/Users/someone/Sites/Gitlab/someone/a-long-project-name"
        let feed = EventFeed(
            client: PanelEventsClient(events), runId: run.id,
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) })
        await feed.fetch()
        return RunSessionPanel(
            run: run, now: ModelFixture.now, feed: feed, settings: nil, openGroups: open,
            machineName: "Office MacBook Pro", seedHead: .branch("main"))
    }

    /// Context, tokens with a price, subagents and background tasks: every part at once.
    private static var panelEvents: [Event] {
        let last = (ContextToolsRenderTests.events.map(\.id).max() ?? 0) + 1
        return ContextToolsRenderTests.events
            + BackgroundTasksRenderTests.events.map {
                var event = $0
                event.id += last
                return event
            }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func panel(scheme: ColorScheme) async throws {
        let width = Tokens.Panel.width
        let full = await Self.panel(
            Self.panelEvents, open: [BackgroundTasksSection.groupTitle])
        #expect(Self.size(full, width: width).width <= width)
        try Self.draw(full, name: "panel-full", scheme: scheme, width: width)
        let bare = await Self.panel([])
        #expect(Self.size(bare, width: width).width <= width)
        try Self.draw(bare, name: "panel-bare", scheme: scheme, width: width)
        let narrow = (width / Self.longWords).rounded()
        try Self.draw(full, name: "panel-long-words", scheme: scheme, width: narrow)
    }

    /// The panel over the page, in the least window.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func panelOverThePage(scheme: ColorScheme) async throws {
        let slot = RightPanelSlot()
        slot.show(AnyView(await Self.panel(Self.panelEvents)), owner: UUID())
        let page = Self.tab()
            .padding(Tokens.Spacing.l)
            .frame(width: 558, height: 600, alignment: .topLeading).clipped()
            .overlay(alignment: .trailing) { ShellRightPanelOver(slot: slot) {} }
        try Self.draw(
            page, name: "panel-over-900", scheme: scheme, width: 558, height: 600, padding: 0)
    }

    /// The parts of the token use: one turn and many, with and without a price.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func tokenUse(scheme: ColorScheme) throws {
        let turns = (1...15).map { turn in
            var tokens = TurnTokens(
                turn: turn,
                split: TokenSplit(
                    input: Int64(turn) * 1_200, cacheRead: Int64(turn) * 9_000,
                    cacheWrite: 800, output: 640))
            if turn != 13 { tokens.cost = 0.004 * Double(turn * turn) }
            return tokens
        }
        let sum = TokenSplit(
            input: 144_000, cacheRead: 1_080_000, cacheWrite: 12_000, output: 9_600)
        let view = TokenUseBar(session: sum, turns: turns, cost: 4.96, costMissing: true)
        #expect(Self.size(view, width: 248).width <= 248)
        try Self.draw(view, name: "tokens", scheme: scheme, width: 248)
        #expect(TokenUseBar.costValue(0.004) == "under $0.01")
        #expect(TokenUseBar.costValue(4.96) == "about $4.96")
        #expect(TokenUseBar.costText(nil, missing: false) == nil)
    }
}
