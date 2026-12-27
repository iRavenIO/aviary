import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The tabs Timeline, Network, Containers and Memory in a window of every size of the iRaven
/// design, with short and long lists and with longer words. The pictures go to
/// `.build/render`, named `t7-`; a person judges the looks. The tests check that nothing scrolls
/// sideways and that a long list is made lazily.
@MainActor @Suite(.serialized) struct RunTabsWidthRenderTests {
    enum Tab: String, CaseIterable, Sendable { case timeline, network, containers, memory }

    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    /// The room between letters that makes a word of 13 pt one and a half times as wide, as another
    /// language would.
    static let longerWords = 3.4

    /// Answers with fixed events, with nothing for ever, or with an error.
    private struct Client: EventsClient {
        enum Answer: Sendable {
            case events([Event])
            case wait
            case fail
        }
        let answer: Answer

        func events(_ request: EventsRequest) async throws -> EventsPage {
            switch answer {
            case .events(let list):
                return EventsPage(
                    events: list, lastId: list.last?.id ?? 0, hasMore: false, state: .running)
            case .wait:
                try await Task.sleep(for: .seconds(3600))
                throw CancellationError()
            case .fail: throw URLError(.cannotConnectToHost)
            }
        }

        func networkCoverage(runId: String) async throws -> NetworkCoverage {
            NetworkCoverage(
                connections: 214, inspected: 198, metadataOnly: 14, blocked: 2,
                droppedIPv6Packets: 3)
        }
    }

    // MARK: Made-up data

    private static func event(
        _ id: Int, _ kind: EventKind, _ summary: String, turn: Int, trust: Trust = .host,
        status: EventStatus = .ok, attrs: [String: RecordJSON] = [:], of count: Int
    ) -> Event {
        var all = attrs
        all["turn"] = .int(Int64(turn))
        return Event(
            runId: runId, id: id, ts: ModelFixture.ago(Double(count - id) * 3 + 5), kind: kind,
            source: .hostGateway, trust: trust, summary: summary, status: status,
            attrs: .object(all))
    }

    /// Steps of the agent and what the Mac and the VM saw of them, over `turns` turns.
    private static func events(_ count: Int, turns: Int) -> [Event] {
        (1...count).map { id in
            let turn = 1 + (id - 1) * turns / count
            @MainActor func make(
                _ kind: EventKind, _ summary: String, trust: Trust = .host,
                status: EventStatus = .ok, attrs: [String: RecordJSON] = [:]
            ) -> Event {
                event(
                    id, kind, summary, turn: turn, trust: trust, status: status, attrs: attrs,
                    of: count)
            }
            @MainActor func net(_ host: String, _ path: String, _ address: String) -> Event {
                make(
                    .net, "GET \(host)\(path) · 200 · 1.2 MB",
                    attrs: [
                        "protocol": .string("https"), "visibility": .string("inspected"),
                        "method": .string("GET"), "host": .string(host), "path": .string(path),
                        "status": .int(200), "bytesUp": .int(512), "bytesDown": .int(1_258_291),
                        "durationMs": .int(1250), "ruleId": .string("allow-packages"),
                        "address": .string(address),
                    ])
            }
            switch id % 8 {
            case 1: return make(.user, "Fix the checkout total and run the tests", trust: .agent)
            case 2:
                return make(
                    .tool, "Bash: pytest tests/test_pay.py", trust: .agent,
                    attrs: ["tool": .string("Bash"), "durationMs": .int(4200)])
            case 3: return net("registry.npmjs.org", "/receipt-printer/-/v2.tgz", "104.16.1.34")
            case 4: return make(.process, "pytest tests/test_pay.py", trust: .guest)
            case 5: return net("api.anthropic.com", "/v1/messages", "160.79.104.10")
            case 6:
                return make(
                    .blocked, "CONNECT collect.example.net:443 blocked", status: .blocked,
                    attrs: [
                        "host": .string("collect.example.net"), "protocol": .string("https"),
                        "reason": .string("not on the allowlist"),
                        "address": .string("5.45.205.244"),
                    ])
            case 7:
                return make(
                    .net, "CONNECT github.com:443",
                    attrs: [
                        "host": .string("github.com"), "protocol": .string("https"),
                        "visibility": .string("metadata-only"), "bytesDown": .int(9_000),
                        "status": .string("completed"),
                        "address": .string("140.82.112.3"),
                    ])
            default:
                return make(
                    .assistant, "The total is rounded per line, so I round it once at the end.",
                    trust: .agent)
            }
        }
    }

    struct Models {
        let feed: EventFeed
        let timeline: RunTimelineModel
        let network: RunNetworkModel
        let trace: RunTraceModel
        let containers: RunContainersModel
        let memory: MemoryTabModel
    }

    private static func models(
        _ answer: Client.Answer, containers: [ContainerRow] = RunContainersRenderTests.rows,
        memory: RunMemoryReply? = nil
    ) async -> Models {
        let client = Client(answer: answer)
        let still: @Sendable (TimeInterval) async -> Void = { _ in
            try? await Task.sleep(for: .seconds(3600))
        }
        let id = Self.runId.rawValue
        let feed = EventFeed(client: client, runId: id, sleep: still)
        let network = RunNetworkModel(
            client: client, sharing: feed, runActive: true, geo: GeoDataLoader.shared)
        let timeline = RunTimelineModel(sharing: feed, runActive: true)
        if case .wait = answer {
        } else {
            await feed.fetch()
            await network.refresh()
        }
        let boxes = RunContainersModel(
            client: RunContainersRenderTests.FixedContainers(
                rows: containers, log: RunContainersRenderTests.log),
            runId: id, runActive: true)
        await boxes.refresh()
        await boxes.select("a1")
        let trace = RunTraceModel()
        trace.observeRange { range in
            timeline.timeRange = range
            network.timeRange = range
        }
        let files =
            memory
            ?? RunMemoryReply(
                files: [
                    RunMemoryFile(
                        path: ".claude/projects/-Users-me-Sites-checkout/memory/how-we-round.md",
                        text: "# Money\n\n- Round once, at the end.\n- Tests live in `tests/`.\n",
                        sizeBytes: 60, truncated: true)
                ], source: RunMemorySource(kind: .earlierRun, runNumber: 4, runCount: 5))
        return Models(
            feed: feed, timeline: timeline, network: network, trace: trace, containers: boxes,
            memory: MemoryTabModel(
                runId: id, loader: nil, files: RunMemoryModel(runId: id, reply: files)))
    }

    static func fullModels() async -> Models { await models(.events(events(40, turns: 2))) }

    // MARK: Drawing

    /// The tab at the width and height the window leaves it: beside the sidebar, the list of
    /// runs and the panel, under the title and the tab bar.
    static func place(_ window: CGSize) -> CGSize {
        let sidebar = SidebarLayout.mode(chosenOpen: true, windowWidth: window.width).width
        let row = window.width - sidebar - 2 * Tokens.Spacing.contentPadding
        let panel = window.width >= SidebarLayout.rightPanelColumnFrom
        let sides =
            RunsLayout.listWidth(row: row, panel: panel) + 1
            + (panel ? Tokens.Panel.width + 1 : 0)
        // 140 for the title and the tab bar.
        return CGSize(
            width: row - sides - 2 * Tokens.Spacing.l,
            height: window.height - 140)
    }

    @ViewBuilder static func tab(_ tab: Tab, _ m: Models) -> some View {
        switch tab {
        case .timeline:
            RunTimelineTab(
                model: m.timeline, runActive: true, events: m.feed.events, trace: m.trace)
        case .network: RunNetworkTab(model: m.network, runActive: true, trace: m.trace)
        case .containers:
            RunContainersTab(model: m.containers, runActive: true, now: ModelFixture.now)
        case .memory:
            MemoryTabView(
                model: m.memory, events: m.feed.events, range: m.trace.timeRange, runActive: true,
                onShowAll: {})
        }
    }

    /// Draws a view in a window and waits in one go, so no other test runs in between.
    private static func draw<V: View>(
        _ view: V, size: CGSize, name: String, scheme: ColorScheme,
        tracking: Double = 0
    ) throws {
        let pad = Tokens.Spacing.l
        let whole = CGSize(width: size.width + 2 * pad, height: size.height + 2 * pad)
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: whole), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let host = NSHostingView(
            rootView: view.frame(width: size.width, height: size.height).clipped().padding(pad)
                .tracking(tracking)
                .background(Color.av.bgWindow)
                .environment(\.avLoadingDelay, 0).environment(\.colorScheme, scheme))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(whole)
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        for scroll in scrollViews(host) {
            let content = scroll.documentView?.frame.width ?? 0
            #expect(
                content <= scroll.contentView.bounds.width + 1,
                "\(name) scrolls sideways: \(content) in \(scroll.contentView.bounds.width)")
        }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        let folder = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(
            to: folder.appendingPathComponent(
                "t7-\(name)-\(scheme == .dark ? "dark" : "light").png"))
        window.contentView = nil
    }

    private static func scrollViews(_ view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    // MARK: Tests

    @Test(arguments: Tab.allCases, [ColorScheme.dark, ColorScheme.light])
    func everyWidth(tab: Tab, scheme: ColorScheme) async throws {
        let models = await Self.models(.events(Self.events(40, turns: 2)))
        for window in DesignFrameRenderTests.sizes {
            try Self.draw(
                Self.tab(tab, models), size: Self.place(window),
                name: "\(tab.rawValue)-\(Int(window.width))", scheme: scheme)
        }
    }

    @Test(arguments: Tab.allCases, [ColorScheme.dark, ColorScheme.light])
    func longerWords(tab: Tab, scheme: ColorScheme) async throws {
        let models = await Self.models(.events(Self.events(40, turns: 2)))
        func width(_ tracking: Double) -> Double {
            NSHostingView(rootView: Text("Search events").avStyle("body").tracking(tracking))
                .fittingSize.width
        }
        #expect(width(Self.longerWords) >= width(0) * 1.45)
        for window in DesignFrameRenderTests.sizes.prefix(3) {
            try Self.draw(
                Self.tab(tab, models), size: Self.place(window),
                name: "\(tab.rawValue)-long-\(Int(window.width))", scheme: scheme,
                tracking: Self.longerWords)
        }
    }

    /// Waiting, failed, nothing found, nothing yet.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func states(scheme: ColorScheme) async throws {
        let size = Self.place(CGSize(width: 1280, height: 800))
        let waiting = await Self.models(.wait)
        let failed = await Self.models(.fail)
        #expect(failed.timeline.errorText != nil)
        let empty = await Self.models(.events([]), containers: [], memory: .empty)
        let some = await Self.models(.events(Self.events(40, turns: 2)))
        some.timeline.searchText = "no such words"
        some.network.searchText = "no such words"
        some.containers.searchText = "no such words"
        for tab in [Tab.timeline, .network] {
            try Self.draw(
                Self.tab(tab, waiting), size: size, name: "\(tab.rawValue)-loading",
                scheme: scheme)
            try Self.draw(
                Self.tab(tab, failed), size: size, name: "\(tab.rawValue)-failed", scheme: scheme)
        }
        for tab in Tab.allCases {
            try Self.draw(
                Self.tab(tab, empty), size: size, name: "\(tab.rawValue)-empty", scheme: scheme)
        }
        for tab in [Tab.timeline, .network, .containers] {
            try Self.draw(
                Self.tab(tab, some), size: size, name: "\(tab.rawValue)-nothing-found",
                scheme: scheme)
        }
    }

    /// Five thousand rows. The end of the list asks for the turn before as soon as it is made, so
    /// a list that made all its rows would show more turns than at the start.
    @Test(arguments: [Tab.timeline, .network])
    func fiveThousandRows(tab: Tab) async throws {
        let models = await Self.models(.events(Self.events(5_000, turns: 100)))
        #expect(models.timeline.rows.count == 5_000)
        let size = Self.place(CGSize(width: 1280, height: 800))
        // A chosen time that holds the whole run hands every row to the list at once.
        let all = try #require(
            TraceLanes.layout(events: models.feed.events, mode: .duration)
                .timeRange(from: 0, to: .greatestFiniteMagnitude))
        let turns = models.timeline.shownTurns
        try Self.draw(
            Self.tab(tab, models), size: size, name: "\(tab.rawValue)-5000", scheme: .light)
        #expect(models.timeline.hasMoreTurns && models.network.hasMoreTurns)
        #expect(models.timeline.shownTurns <= turns + 2 && models.network.shownTurns <= turns + 2)
        models.trace.select(all)
        #expect(models.timeline.shownItems.count >= 5_000)
        try Self.draw(
            Self.tab(tab, models), size: size, name: "\(tab.rawValue)-5000-range", scheme: .dark)
    }

    /// The table of the requests fits every width from the least of a tab, and always shows what
    /// a request is about.
    @Test func theRequestTableAlwaysFits() {
        for width in stride(from: Tokens.Panel.leastTabWidth, through: 1_600, by: 7) {
            let columns = RequestColumns.fitting(width)
            #expect(RequestColumns.least(columns) <= width)
            #expect(columns.filter(RequestColumns.always.contains).count == 4)
            let used =
                RequestColumns.widths(columns, in: width).reduce(0, +)
                + Double(columns.count + 1) * Tokens.Spacing.s
            #expect(abs(used - width) < 0.01)
        }
        #expect(RequestColumns.fitting(1_600) == RequestColumn.allCases)
    }

    /// A long path takes the room before a further column does.
    @Test func thePathTakesTheFreeWidthBeforeMoreColumns() throws {
        let need = RequestColumns.pathWidth(["/chrome-devtools-mcp/latest"])
        #expect(need > RequestColumn.path.width)
        let columns = RequestColumns.fitting(1_100, path: need)
        #expect(columns.count < RequestColumns.fitting(1_100).count)
        let widths = RequestColumns.widths(columns, in: 1_100)
        #expect(widths[try #require(columns.firstIndex(of: .path))] >= need)
    }

    /// Where there is room the host stands whole and the path is cut first.
    @Test(arguments: [1_280.0, 1_400], ["packages.example.org", "objects.githubusercontent.com"])
    func theHostStandsWholeBeforeThePath(window: Double, host: String) throws {
        let width = Self.place(CGSize(width: window, height: 800)).width
        let need = RequestColumns.hostWidth([host, "github.com"])
        #expect(need > RequestColumn.host.width)
        let columns = RequestColumns.fitting(width, host: need)
        let widths = RequestColumns.widths(columns, in: width, host: need)
        let first = try #require(columns.firstIndex(of: .host))
        let path = try #require(columns.firstIndex(of: .path))
        #expect(widths[first] >= need || widths[path] == RequestColumns.leastPath)
        #expect(widths[first] >= need || host.count > 24)
        #expect(widths[path] >= RequestColumns.leastPath)
        #expect(columns.contains(.status))
    }

    /// The one menu of the filter row says what it lets through.
    @Test func theTypesMenuSaysWhatItLetsThrough() {
        let model = RunTimelineModel(
            client: Client(answer: .events([])), runId: "run_1", runActive: false)
        #expect(TimelineFilters.title(model) == "All types")
        model.showSideCalls = true
        #expect(TimelineFilters.title(model) == "All, side calls")
        model.scope = .network
        #expect(TimelineFilters.title(model) == "Network, side calls")
        model.showSideCalls = false
        model.selectedKinds = [.dns, .blocked]
        #expect(TimelineFilters.title(model) == "Network, 2 types")
        model.scope = .all
        model.selectedKinds = [.dns]
        #expect(TimelineFilters.title(model) == "1 type")
    }

    /// Every filter of the requests has its number on the strip, which is their one place.
    @Test func everyFilterStandsOnTheStrip() {
        for filter in NetworkFilter.allCases {
            let shown = RunNetworkTab.stripSelection(filter)
            #expect(RunNetworkTab.filter(for: shown, current: .blocked) == filter)
        }
    }
}
