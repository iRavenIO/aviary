import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The pictures of `docs/images`: the views of the main window in a real window with its buttons,
/// with a made-up project. They go to `.build/render/docs-*`; a person looks at them and copies
/// them (`docs/images/README.md`).
@MainActor @Suite(.serialized) struct DocumentationPicturesTests {
    nonisolated private static let schemes = [ColorScheme.dark, ColorScheme.light]
    /// The version that the pictures are of.
    private static let version = "0.14.3"
    /// The made-up project. Its branch is read from the disk.
    private static let folder = URL(fileURLWithPath: "/tmp/pet-shop", isDirectory: true)
    private static let size = CGSize(width: 1280, height: 800)
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static let terminal = """
        \u{276F} The total is one cent off. Find out why.

        \u{25CF} Read src/pay.py
          14 lines

        \u{25CF} Each line is rounded, and then the sum.
          So every line can be half a cent off.

        \u{25CF} Edit src/pay.py
          -     return sum(round(i.price, 2) for i in items)
          +     exact = sum(i.price for i in items)
          +     return round(exact, 2)

        \u{25CF} Bash pytest tests/test_pay.py
          14 passed in 0.62s

        \u{25CF} The total is now rounded once, at the end.
          I added a test with three prices that failed.

        \u{276F}
        """

    /// One changed file and one new test.
    private struct Files: ChangesClient {
        private static let fixture = ReviewFixtureClient(rows: [
            ReviewFixtureClient.row("src/pay.py"),
            ReviewFixtureClient.row("tests/test_pay.py", .added),
        ])
        private static let test = [
            "import pay\n", "\n", "\n", "def test_three_halves():\n",
            "    items = [pay.Item(0.335)] * 3\n", "    assert pay.total(items) == 1.0\n",
        ]

        func changeSets(runId: String) async throws -> [ChangeSetSummary] {
            [try await changeSet(ChangeSetRequest(runId: runId, changeSetId: "cs1")).summary]
        }
        func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
            let page = try await Self.fixture.changeSet(request)
            var summary = page.summary
            summary.changeSet.stats = ChangeSetStats(addedLines: 8, removedLines: 1)
            return ChangeSetPage(summary: summary, rows: page.rows, nextAfter: nil)
        }
        func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
            guard request.path.hasPrefix("tests/") else {
                return try await Self.fixture.fileDiff(request)
            }
            let lines = Self.test.map { DiffLine(op: .added, text: $0) }
            return FileDiffReply(
                path: request.path,
                hunks: [
                    DiffHunk(
                        baseStart: 0, baseLines: 0, headStart: 1, headLines: lines.count,
                        lines: lines)
                ])
        }
        func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
            throw CancellationError()
        }
        func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary {
            throw CancellationError()
        }
        func undo(_ request: ApplyRef) async throws -> ApplyResult { throw CancellationError() }
        func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
            throw CancellationError()
        }
    }

    private struct Events: EventsClient {
        let list: [Event]

        func events(_ request: EventsRequest) async throws -> EventsPage {
            EventsPage(events: list, lastId: list.last?.id ?? 0, hasMore: false, state: .running)
        }

        func networkCoverage(runId: String) async throws -> NetworkCoverage {
            NetworkCoverage(
                connections: 8, inspected: 6, metadataOnly: 0, blocked: 2, droppedIPv6Packets: 0)
        }
    }

    private struct Policy: RunPolicyClient {
        func runPolicy(runId: String) async throws -> RunPolicyReply {
            RunPolicyReply(
                live: true, profile: "standard", networkMode: .allowlist,
                rules: [
                    RunPolicyRule(
                        id: "anthropic", host: "api.anthropic.com", methods: ["POST"],
                        paths: ["/v1/messages"], hasCredential: true),
                    RunPolicyRule(id: "pypi", host: "pypi.org", methods: ["GET", "HEAD"]),
                    RunPolicyRule(
                        id: "files", host: "files.pythonhosted.org", methods: ["GET", "HEAD"]),
                    RunPolicyRule(
                        id: "allow-docs", host: "docs.example.com", addedDuringRun: true,
                        removable: true),
                ],
                credentialSlots: ["anthropic"], filesystemMode: .isolated,
                changeApplyMode: .manual, agentPermissionMode: .ask,
                agentPermissionsFixedByOpenMode: false, networkModeChangeable: true)
        }
        func addHost(runId: String, ruleId: String, host: String) async throws -> AllowRuleReply {
            throw CancellationError()
        }
        func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply {
            throw CancellationError()
        }
        func setNetworkMode(runId: String, mode: NetworkMode) async throws -> SetNetworkModeReply {
            throw CancellationError()
        }
        func setAgentPermissions(runId: String, mode: AgentPermissionMode) async throws
            -> SetAgentPermissionsReply
        {
            throw CancellationError()
        }
    }

    private static var events: [Event] {
        var list: [Event] = []
        func add(
            _ kind: EventKind, _ summary: String, ago: Double, trust: Trust = .host,
            status: EventStatus = .ok, _ attrs: [String: RecordJSON]
        ) {
            var all = attrs
            all["turn"] = .int(1)
            list.append(
                Event(
                    runId: runId, id: list.count + 1, ts: ModelFixture.ago(ago), kind: kind,
                    source: .hostGateway, trust: trust, summary: summary, status: status,
                    attrs: .object(all)))
        }
        func net(_ method: String, _ host: String, _ path: String, _ bytes: Int64, ago: Double) {
            add(
                .net, "\(method) \(host)\(path)", ago: ago,
                [
                    "protocol": .string("https"), "visibility": .string("inspected"),
                    "method": .string(method), "host": .string(host), "path": .string(path),
                    "status": .int(200), "bytesUp": .int(900), "bytesDown": .int(bytes),
                    "durationMs": .int(240),
                ])
        }
        func blocked(_ host: String, ago: Double) {
            add(
                .blocked, "CONNECT \(host):443 blocked", ago: ago, status: .blocked,
                [
                    "host": .string(host), "protocol": .string("https"),
                    "reason": .string("not on the allowlist"),
                ])
        }
        func context(_ tokens: Int64, ago: Double) {
            add(
                .context, "", ago: ago, trust: .agent,
                [
                    "thread": .string("a1b2c3d4"), "model": .string("claude-sonnet"),
                    "contextWindow": .int(200_000), "contextTokens": .int(tokens),
                    "inputTokens": .int(tokens - 300), "outputTokens": .int(300),
                    "cacheReadTokens": .int(tokens / 2),
                ])
        }
        func tool(_ name: String, _ what: String, ago: Double) {
            add(.tool, "\(name): \(what)", ago: ago, trust: .agent, ["tool": .string(name)])
        }
        add(.lifecycle, "Run started", ago: 750, [:])
        add(.user, "The total is one cent off. Find out why.", ago: 710, trust: .agent, [:])
        net("POST", "api.anthropic.com", "/v1/messages", 18_400, ago: 700)
        context(14_200, ago: 690)
        tool("Read", "src/pay.py", ago: 680)
        net("GET", "pypi.org", "/simple/pytest/", 61_000, ago: 610)
        net("GET", "files.pythonhosted.org", "/packages/pytest-8.4.whl", 364_000, ago: 606)
        blocked("telemetry.example.net", ago: 540)
        net("POST", "api.anthropic.com", "/v1/messages", 22_100, ago: 480)
        context(21_900, ago: 470)
        tool("Edit", "src/pay.py", ago: 460)
        tool("Bash", "pytest tests/test_pay.py", ago: 400)
        net("GET", "docs.example.com", "/rounding", 48_000, ago: 330)
        blocked("paste.example.org", ago: 250)
        net("POST", "api.anthropic.com", "/v1/messages", 9_700, ago: 120)
        context(28_600, ago: 110)
        return list
    }

    private static var runs: [RunSummary] {
        var runs = Array(ModelFixture.sampleRuns.prefix(2)) + [ModelFixture.sampleRuns[1]]
        for (place, (title, project)) in [
            ("Fix the checkout total", "pet-shop"), ("Write the release notes", "pet-shop"),
            ("Add a search to the notes", "notes-api"),
        ].enumerated() {
            runs[place].title = title
            runs[place].projectId = project
            runs[place].cwd = project == "pet-shop" ? folder.path : "/tmp/\(project)"
            runs[place].outputFolder = nil
        }
        runs[2].id = "r-2b8d5e61"
        runs[2].startedAt = ModelFixture.ago(90_000)
        runs[2].endedAt = ModelFixture.ago(87_000)
        return runs
    }

    /// The window as `RootView` puts it together, on the given tab of the newest run.
    private static func draw(_ name: String, _ tab: TraceTab, _ scheme: ColorScheme) async throws {
        let git = folder.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("ref: refs/heads/main\n".utf8).write(to: git.appendingPathComponent("HEAD"))
        let model = try await ModelFixture.model(runs: runs)
        let run = try #require(model.runs.first { $0.id == runs[0].id })
        model.selectedRunID = run.id
        let client = Events(list: events)
        let feed = EventFeed(
            client: client, runId: run.id,
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
        let timeline = RunTimelineModel(sharing: feed, runActive: true)
        let network = RunNetworkModel(
            client: client, sharing: feed, runActive: true, geo: nil)
        await feed.fetch()
        await network.refresh()
        let settings = SessionSettingsModel(client: Policy(), runId: run.id)
        await settings.load()
        let changes = RunChangesTabModel(runId: run.id, client: Files())
        await changes.show()
        for row in changes.review?.rows ?? [] {
            await changes.review?.loadDiff(row.change.path)
        }

        let buttons = WindowButtons()
        let view = HStack(spacing: 0) {
            SidebarView(
                selection: .constant(.runs), counts: SidebarCounts(activeRuns: 1, runsToReview: 1),
                version: version, lock: model.actionLock
            )
            .padding(.top, buttons.sidebarStrip)
            .frame(width: SidebarLayout.fullWidth)
            VStack(spacing: 0) {
                ShellPanelBar(
                    sidebarShown: .constant(true), runListShown: .constant(true),
                    rightPanelShown: .constant(true),
                    lead: buttons.lead(sidebarWidth: SidebarLayout.fullWidth),
                    middle: buttons.toggleMiddle)
                RunsPage(
                    model: model, now: { ModelFixture.now }, startsInTab: tab,
                    traceBuilder: { run in
                        RunTracePage(
                            run: run, now: ModelFixture.now, showsPanel: false, timeline: timeline,
                            network: network, feed: feed, settings: settings, tab: .constant(tab),
                            changesToReview: 2, changesTab: changes, terminalPreview: terminal,
                            openGroups: tab == .network ? [SessionSettingsView.networkGroup] : [])
                    })
            }
        }
        .background(Color.av.bgWindow)
        .ignoresSafeArea(.container, edges: .top)
        let window = DesignFrameRenderTests.window(view, size: size, scheme: scheme)
        for _ in 0..<3 {
            try await DesignFrameRenderTests.settle(window, milliseconds: 500)
            window.displayIfNeeded()
        }
        if tab == .network {
            // The allow list of the run stands at the end of the panel.
            let panel = try #require(
                scrollViews(window.contentView).max { left, right in
                    left.convert(left.bounds, to: nil).minX
                        < right.convert(right.bounds, to: nil).minX
                })
            let end = (panel.documentView?.bounds.height ?? 0) - panel.contentView.bounds.height
            panel.contentView.scroll(to: CGPoint(x: 0, y: max(0, end)))
            panel.reflectScrolledClipView(panel.contentView)
            try await DesignFrameRenderTests.settle(window, milliseconds: 300)
        }
        let frame = try #require(window.contentView?.superview)
        // Two pixels for each point, also on a screen that has one.
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(frame.bounds.width) * 2,
                pixelsHigh: Int(frame.bounds.height) * 2, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0))
        rep.size = frame.bounds.size
        frame.cacheDisplay(in: frame.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        let folder = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(
            to: folder.appendingPathComponent(
                "docs-\(name)-\(scheme == .dark ? "dark" : "light").png"))
        window.contentView = nil
    }

    private static func scrollViews(_ view: NSView?) -> [NSScrollView] {
        guard let view else { return [] }
        return (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    @Test(arguments: schemes) func run(scheme: ColorScheme) async throws {
        try await Self.draw("run", .terminal, scheme)
    }

    @Test(arguments: schemes) func review(scheme: ColorScheme) async throws {
        try await Self.draw("review", .changes, scheme)
    }

    @Test(arguments: schemes) func network(scheme: ColorScheme) async throws {
        try await Self.draw("network", .network, scheme)
    }
}
