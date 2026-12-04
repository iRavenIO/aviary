import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon that answers `events` with one fixed list.
private final class FixedEventsClient: EventsClient, @unchecked Sendable {
    let list: [Event]
    init(_ list: [Event]) { self.list = list }

    func events(_ request: EventsRequest) async throws -> EventsPage {
        let pool = list.filter { e in request.kinds.map { $0.contains(e.kind) } ?? true }
        return EventsPage(events: pool, lastId: pool.last?.id ?? 0, hasMore: false, state: .running)
    }

    func networkCoverage(runId: String) async throws -> NetworkCoverage {
        NetworkCoverage(
            connections: 12, inspected: 10, metadataOnly: 2, blocked: 1, droppedIPv6Packets: 0)
    }
}

/// A daemon that holds one change set of three files.
private struct StaticChangesClient: ChangesClient {
    let runId: RunID
    /// The live change set of a running run (checkpoint 0), its files with the turn they came in.
    var live = false

    private var rows: [ChangeRow] {
        [
            ("src/Parser.swift", ChangeKind.modified), ("src/Lexer.swift", .modified),
            ("Tests/ParserTests.swift", .added),
        ].map {
            ChangeRow(
                change: Change(
                    changesetId: "cs1", path: $0.0, kind: $0.1, flags: [], reason: nil,
                    baseHash: "sha256:aaaaaaaaaaaaaaaa", agentHash: "sha256:bbbbbbbbbbbbbbbb",
                    decision: .pending),
                firstSeen: live
                    ? ChangeFirstSeen(
                        ts: ModelFixture.ago($0.0.hasPrefix("Tests") ? 100 : 250),
                        turn: $0.0.hasPrefix("Tests") ? 2 : 1)
                    : nil)
        }
    }

    private var summary: ChangeSetSummary {
        ChangeSetSummary(
            changeSet: ChangeSet(
                id: "cs1", runId: runId, checkpointN: live ? ChangeSet.liveCheckpointN : 1,
                state: .pending,
                stats: ChangeSetStats(addedLines: 42, removedLines: 7),
                createdAt: 1_796_205_600_000_000),
            total: 3, warning: nil, interrupted: [], undoableApplyId: nil)
    }

    func changeSets(runId: String) async throws -> [ChangeSetSummary] { [summary] }
    func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
        ChangeSetPage(summary: summary, rows: rows, nextAfter: nil)
    }
    func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
    func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary { summary }
    func undo(_ request: ApplyRef) async throws -> ApplyResult { throw CancellationError() }
    func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
        FileDiffReply(path: request.path, hunks: sampleHunks)
    }
    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
        throw CancellationError()
    }
}

/// Two hunks with context, removed and added lines, for the numbered diff renders.
/// A daemon that holds three versions of one file.
private struct StaticHistoryClient: FileHistoryClient {
    let base: EpochMicroseconds
    func fileHistory(_ request: FileHistoryRequest) async throws -> FileHistoryReply {
        FileHistoryReply(
            versions: [
                FileVersion(
                    path: "src/Parser.swift", seq: 1, ts: base, op: "create", size: 900,
                    stored: true),
                FileVersion(
                    path: "src/Parser.swift", seq: 2, ts: base + 60_000_000, op: "change",
                    size: 1_100, stored: true),
                FileVersion(
                    path: "src/Parser.swift", seq: 3, ts: base + 120_000_000, op: "change",
                    size: 5_000_000, stored: false),
            ])
    }
    func fileVersionDiff(_ request: FileVersionDiffRequest) async throws -> FileDiffReply {
        FileDiffReply(path: request.path, hunks: sampleHunks)
    }
}

private let sampleHunks: [DiffHunk] = [
    DiffHunk(
        baseStart: 8, baseLines: 4, headStart: 8, headLines: 5,
        lines: [
            DiffLine(op: .context, text: "func parse(_ input: String) throws -> Node {"),
            DiffLine(op: .removed, text: "    let tokens = lex(input)"),
            DiffLine(op: .added, text: "    let tokens = try lex(input)"),
            DiffLine(op: .added, text: "    guard !tokens.isEmpty else { throw ParseError.empty }"),
            DiffLine(op: .context, text: "    return try build(tokens)"),
        ]),
    DiffHunk(
        baseStart: 120, baseLines: 3, headStart: 121, headLines: 3,
        lines: [
            DiffLine(op: .context, text: "    // end of file"),
            DiffLine(op: .removed, text: "    return nil"),
            DiffLine(op: .added, text: "    return .empty"),
            DiffLine(op: .context, text: "}"),
        ]),
]

/// A daemon that gives one fixed policy.
private struct StaticPolicyClient: RunPolicyClient {
    let policy: RunPolicyReply
    init(_ policy: RunPolicyReply) { self.policy = policy }
    func runPolicy(runId: String) async throws -> RunPolicyReply { policy }
    func addHost(runId: String, ruleId: String, host: String) async throws -> AllowRuleReply {
        AllowRuleReply(runId: runId, ruleId: ruleId, file: "f")
    }
    func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply {
        RemoveRuleReply(runId: runId, ruleId: ruleId)
    }
    func setNetworkMode(runId: String, mode: NetworkMode) async throws -> SetNetworkModeReply {
        SetNetworkModeReply(runId: runId, mode: mode)
    }
    func setAgentPermissions(runId: String, mode: AgentPermissionMode) async throws
        -> SetAgentPermissionsReply
    { SetAgentPermissionsReply(runId: runId, mode: mode) }
    func setAgentModel(runId: String, model: String?, effort: String?) async throws
        -> SetAgentModelReply
    { SetAgentModelReply(runId: runId, model: model, effort: effort) }
}

/// A loader that answers from a table.
private struct FakeBlobLoader: EventBlobLoading {
    let table: [String: (Data, Bool)]
    init(_ table: [String: (Data, Bool)]) { self.table = table }

    func blob(runId: String, eventId: Int, name: String) async throws -> (data: Data, cut: Bool) {
        guard let hit = table[name] else { throw AviaryError(.internal, message: "No such blob.") }
        return (hit.0, hit.1)
    }
}

/// Renders the Runs page in list mode and in trace mode (host-only data, and a reported
/// context), in both colour schemes, to `.build/render/`. It checks only that each image is a
/// non-empty PNG; looks are judged by a person.
@MainActor @Suite struct RunsTraceRenderTests {
    private static let runId = ModelFixture.sampleRuns[0].id
    private static let rawRunId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private func render<V: View>(
        _ view: V, name: String, scheme: ColorScheme, height: CGFloat = 680
    ) throws {
        let framed =
            view
            .frame(width: 1100, height: height)
            .background(Color(nsColor: scheme == .dark ? .black : .white))
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        try png.write(
            to: Self.renderDirectory.appendingPathComponent(
                "\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    private static func event(
        _ id: Int, _ kind: EventKind, _ summary: String, status: EventStatus = .ok,
        attrs: [String: RecordJSON] = [:]
    ) -> Event {
        Event(
            runId: rawRunId, id: id, ts: ModelFixture.ago(Double(700 - id * 40)), kind: kind,
            source: .hostGateway, trust: .host, summary: summary, status: status,
            attrs: .object(attrs))
    }

    private static func net(_ id: Int, _ host: String, _ path: String) -> Event {
        event(
            id, .net, "GET \(host)\(path) · 200 · 1.2 MB",
            attrs: [
                "protocol": .string("https"), "visibility": .string("inspected"),
                "method": .string("GET"), "host": .string(host), "path": .string(path),
                "status": .int(200), "bytesUp": .int(512), "bytesDown": .int(1_258_291),
                "durationMs": .int(250),
            ])
    }

    private static let hostOnly: [Event] = [
        event(1, .lifecycle, "Run started"),
        net(2, "registry.npmjs.org", "/express"),
        net(3, "api.anthropic.com", "/v1/messages"),
        event(
            4, .blocked, "CONNECT evil.test:443 blocked", status: .blocked,
            attrs: ["host": .string("evil.test"), "reason": .string("not on the allowlist")]),
    ]

    private static let withContext: [Event] =
        hostOnly + [
            event(5, .user, "Fix the failing test in the parser", attrs: ["turn": .int(1)]),
            event(
                6, .tool, "Bash: swift test",
                attrs: ["turn": .int(1), "tool": .string("Bash"), "durationMs": .int(4200)]),
            event(
                7, .context, "Context 12.4K of 200K",
                attrs: [
                    "model": .string("claude-sonnet"), "contextWindow": .int(200_000),
                    "contextTokens": .int(12_400), "inputTokens": .int(11_800),
                    "outputTokens": .int(640), "cacheReadTokens": .int(8_000),
                    "costUsd": .string("0.0421"),
                ]),
        ]

    private func page(
        events: [Event], trace: Bool, scheme: ColorScheme, name: String,
        policy: RunPolicyReply? = nil, height: CGFloat = 680, tab: TraceTab = .timeline,
        changes: (any ChangesClient)? = nil, changesToReview: Int = 0,
        turnSelected: Int? = nil, geo: GeoData? = nil, country: String? = nil,
        memory: Bool = false, terminalPreview: String? = nil,
        runId: String = RunsTraceRenderTests.runId,
        runs: [RunSummary] = ModelFixture.sampleRuns,
        onResume: (() -> Void)? = nil
    ) async throws {
        let model = try await ModelFixture.model(runs: runs)
        model.selectedRunID = runId
        let client = FixedEventsClient(events)
        let sleep: @Sendable (TimeInterval) async -> Void = { _ in
            try? await Task.sleep(nanoseconds: 3_600_000_000_000)
        }
        let run = try #require(model.selectedRun)
        let feed = EventFeed(client: client, runId: run.id, sleep: sleep)
        let timeline = RunTimelineModel(sharing: feed, runActive: true)
        let network = RunNetworkModel(
            client: client, sharing: feed, runActive: true, geo: geo)
        await feed.fetch()
        network.placeFilter = country
        let traceModel = RunTraceModel()
        let memoryTab = memory ? MemoryTabModel(runId: run.id, loader: nil) : nil
        traceModel.observeRange { range in
            timeline.timeRange = range
            network.timeRange = range
        }
        if let turnSelected {
            traceModel.select(TraceLanes.turnRange(events: events, turn: turnSelected))
        }
        var settings: SessionSettingsModel?
        if let policy {
            settings = SessionSettingsModel(client: StaticPolicyClient(policy), runId: run.id)
            await settings?.load()
        }
        var changesTab: RunChangesTabModel?
        if let changes {
            changesTab = RunChangesTabModel(runId: run.id, client: changes)
            await changesTab?.show(endedTurns: LiveChanges.endedTurns(events: events))
        }
        let view = RunsPage(
            model: model, now: { ModelFixture.now },
            // The trace draws the session panel itself, at the same width, so the page's own
            // right panel column stays closed.
            rightPanelShown: .constant(false),
            traceBuilder: { run in
                RunTracePage(
                    run: run, now: ModelFixture.now, showsPanel: true, timeline: timeline,
                    network: network, feed: feed, settings: settings,
                    tab: .constant(tab), changesToReview: changesToReview, changesTab: changesTab,
                    memoryTab: memoryTab, trace: traceModel, terminalPreview: terminalPreview,
                    onResume: onResume)
            })
        try render(view, name: name, scheme: scheme, height: height)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func terminalTab(scheme: ColorScheme) async throws {
        try await page(
            events: Self.hostOnly, trace: true, scheme: scheme, name: "runs-terminal-tab",
            tab: .terminal,
            terminalPreview:
                "$ claude\n\nWhat should we work on?\n\n> Fix the failing test in the parser\n")
    }

    /// A run on standby (ruling E82): the toolbar says "Standby" and how to wake it.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func terminalTabPaused(scheme: ColorScheme) async throws {
        var runs = ModelFixture.sampleRuns
        runs[0].state = .paused
        try await page(
            events: Self.hostOnly, trace: true, scheme: scheme, name: "runs-terminal-tab-paused",
            tab: .terminal,
            terminalPreview:
                "$ claude\n\nWhat should we work on?\n\n> Fix the failing test in the parser\n",
            runs: runs)
    }

    /// An ended run: Play resumes it (ruling E81), Stop is off.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func terminalTabEnded(scheme: ColorScheme) async throws {
        try await page(
            events: Self.hostOnly, trace: true, scheme: scheme, name: "runs-terminal-tab-ended",
            tab: .terminal, terminalPreview: "$ claude\n\nGoodbye.\n",
            runId: ModelFixture.sampleRuns[1].id, onResume: {})
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func changesLive(scheme: ColorScheme) async throws {
        try await page(
            events: Self.agentRun, trace: true, scheme: scheme, name: "runs-changes-live",
            height: 900, tab: .changes,
            changes: StaticChangesClient(runId: Self.rawRunId, live: true))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func diffNumbers(scheme: ColorScheme) throws {
        let view = DiffFileView(
            header: DiffFileHeader(path: "src/Parser.swift", badge: .changed, oldPath: nil),
            diff: FileDiffReply(path: "src/Parser.swift", hunks: sampleHunks)
        )
        .padding(16)
        try render(view, name: "runs-diff-numbers", scheme: scheme, height: 360)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func fileHistory(scheme: ColorScheme) async throws {
        let model = FileHistoryModel(
            runId: Self.rawRunId.rawValue, path: "src/Parser.swift",
            client: StaticHistoryClient(base: ModelFixture.ago(300)))
        await model.load(events: [])
        for row in model.rows.prefix(2) { await model.toggle(row) }
        await model.toggle(model.rows[2])
        let view = FileHistoryView(model: model, events: [], onClose: {})
            .padding(16)
        try render(view, name: "runs-file-history", scheme: scheme, height: 640)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func changesTab(scheme: ColorScheme) async throws {
        try await page(
            events: Self.hostOnly, trace: true, scheme: scheme, name: "runs-changes-tab",
            height: 900, tab: .changes, changes: StaticChangesClient(runId: Self.rawRunId),
            changesToReview: 3)
    }

    private static func policy(
        mode: NetworkMode, duplicate: Bool = true
    ) -> RunPolicyReply {
        var rules = [
            RunPolicyRule(id: "npm", host: "registry.npmjs.org", port: 443),
            RunPolicyRule(
                id: "anthropic", host: "api.anthropic.com", methods: ["POST"],
                paths: ["/v1/messages"], hasCredential: true),
            RunPolicyRule(id: "github", host: "*.github.com", methods: ["GET", "HEAD"]),
            RunPolicyRule(
                id: "allow-docs", host: "docs.example.com", addedDuringRun: true, removable: true),
        ]
        if duplicate {
            // The same host added twice is one row.
            rules.append(
                RunPolicyRule(
                    id: "allow-docs-2", host: "docs.example.com", addedDuringRun: true,
                    removable: true))
        }
        return RunPolicyReply(
            live: true, profile: "standard", networkMode: mode, rules: rules,
            credentialSlots: ["anthropic"], filesystemMode: .isolated, changeApplyMode: .manual,
            agentPermissionMode: .ask, agentPermissionsFixedByOpenMode: false,
            networkModeChangeable: true)
    }

    /// Connections with addresses: some in a few countries, one blocked, two with no country.
    private static var mapEvents: [Event] {
        func connection(
            _ id: Int, _ host: String, _ address: String?, up: Int64, down: Int64,
            blocked: Bool = false
        ) -> Event {
            var attrs: [String: RecordJSON] = [
                "protocol": .string("https"), "visibility": .string("metadata-only"),
                "host": .string(host), "bytesUp": .int(up), "bytesDown": .int(down),
                "durationMs": .int(120),
            ]
            if let address { attrs["address"] = .string(address) }
            return Event(
                runId: rawRunId, id: id, ts: ModelFixture.ago(Double(500 - id * 20)),
                kind: blocked ? .blocked : .net, source: .hostGateway, trust: .host,
                summary: "CONNECT \(host):443", status: blocked ? .blocked : .ok,
                attrs: .object(attrs))
        }
        return [
            connection(1, "api.anthropic.com", "160.79.104.10", up: 40_000, down: 900_000),
            connection(2, "registry.npmjs.org", "104.16.1.34", up: 2_000, down: 4_800_000),
            connection(3, "github.com", "140.82.112.3", up: 9_000, down: 600_000),
            connection(4, "api.github.com", "140.82.112.5", up: 1_000, down: 20_000),
            connection(5, "pypi.org", "151.101.0.223", up: 1_000, down: 300_000),
            connection(6, "example.de", "2a00:1450:4001::200e", up: 500, down: 12_000),
            connection(7, "cdn.example.jp", "202.32.15.70", up: 500, down: 80_000),
            connection(8, "evil.test", "5.45.205.244", up: 0, down: 0, blocked: true),
            connection(9, "registry.local", "10.0.0.5", up: 100, down: 100),
            connection(10, "localhost", "127.0.0.1", up: 100, down: 100),
        ]
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func networkMap(scheme: ColorScheme) async throws {
        let shared = try #require(GeoDataLoader.shared)
        // With the city file (`make geo-data`) the dots are cities; without it, countries.
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        url.appendPathComponent("Resources/geocity.bin")
        let cities = (try? Data(contentsOf: url, options: .alwaysMapped)).flatMap {
            CityTable(data: $0)
        }
        let geo = GeoData(table: shared.table, map: shared.map, cities: cities)
        try await page(
            events: Self.mapEvents, trace: true, scheme: scheme, name: "runs-network-map",
            height: 900, tab: .network, geo: geo)
    }

    @Test func theMapDataIsInTheBundle() throws {
        let geo = try #require(GeoDataLoader.shared)
        #expect(geo.table.country(forAddress: "8.8.8.8") == "US")
        #expect(!GeoDataLoader.land.isEmpty)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sessionSettings(scheme: ColorScheme) async throws {
        try await page(
            events: Self.withContext, trace: true, scheme: scheme, name: "runs-session-settings",
            policy: Self.policy(mode: .allowlist), height: 1100)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sessionSettingsOpen(scheme: ColorScheme) async throws {
        try await page(
            events: Self.withContext, trace: true, scheme: scheme,
            name: "runs-session-settings-open", policy: Self.policy(mode: .open), height: 1100)
    }

    /// Two turns an hour and a half apart; file writes, two of them to the agent's memory.
    static var gapRun: [Event] {
        func step(
            _ id: Int, _ kind: EventKind, _ summary: String, ago: Double, turn: Int,
            toolUseId: String? = nil, status: EventStatus = .ok, extra: [String: RecordJSON] = [:]
        ) -> Event {
            var attrs: [String: RecordJSON] = ["turn": .int(Int64(turn))]
            for (key, value) in extra { attrs[key] = value }
            return Event(
                runId: rawRunId, id: id, ts: ModelFixture.ago(ago), kind: kind,
                source: .hostGateway, trust: .agent, toolUseId: toolUseId, summary: summary,
                status: status, attrs: .object(attrs))
        }
        func write(_ id: Int, _ tool: String, _ input: String, ago: Double, turn: Int) -> [Event] {
            [
                step(
                    id, .tool, "\(tool) \(input.prefix(30))", ago: ago, turn: turn,
                    toolUseId: "w\(id)", status: .running,
                    extra: [
                        "phase": .string("call"), "tool": .string(tool), "input": .string(input),
                    ]),
                step(
                    id + 1, .tool, "ok", ago: ago - 4, turn: turn, toolUseId: "w\(id)",
                    extra: ["phase": .string("result")]),
            ]
        }
        return [
            step(1, .lifecycle, "Run started", ago: 6_100, turn: 1),
            step(2, .user, "Set up the project notes", ago: 6_000, turn: 1),
            step(
                3, .context, "", ago: 5_980, turn: 1,
                extra: [
                    "contextTokens": .int(9_000), "contextWindow": .int(200_000),
                    "durationMs": .int(8_000), "model": .string("claude-sonnet"),
                ]),
        ]
            + write(
                4, "Write",
                ##"{"file_path":"/work/proj/CLAUDE.md","content":"# Notes\nUse swift test.\nNever edit generated files."}"##,
                ago: 5_970, turn: 1)
            + write(
                6, "Edit",
                #"{"file_path":"/work/proj/src/Parser.swift","old_string":"let x = 1","new_string":"let x = 2"}"#,
                ago: 5_900, turn: 1)
            + [
                step(8, .user, "Now fix the parser", ago: 300, turn: 2),
                step(
                    9, .context, "", ago: 280, turn: 2,
                    extra: [
                        "contextTokens": .int(15_000), "contextWindow": .int(200_000),
                        "durationMs": .int(9_000),
                    ]),
            ]
            + write(
                10, "Edit",
                #"{"file_path":"/home/u/.claude/projects/p/memory/parser.md","old_string":"TODO","new_string":"Parser fixed"}"#,
                ago: 270, turn: 2)
            + write(
                12, "Edit",
                #"{"file_path":"/work/proj/src/Lexer.swift","old_string":"a","new_string":"b"}"#,
                ago: 200, turn: 2)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func traceGaps(scheme: ColorScheme) async throws {
        try await page(
            events: Self.gapRun, trace: true, scheme: scheme, name: "runs-trace-gaps",
            height: 900)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func memoryTab(scheme: ColorScheme) async throws {
        try await page(
            events: Self.gapRun, trace: true, scheme: scheme, name: "runs-memory-tab",
            height: 900, tab: .memory, memory: true)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func traceSelection(scheme: ColorScheme) async throws {
        try await page(
            events: Self.agentRun, trace: true, scheme: scheme, name: "runs-trace-selection",
            height: 900, turnSelected: 2)
    }

    /// Two turns of an agent: prompts, answers, tool calls (one fine, one error, one running),
    /// a side call and the model calls the lanes are drawn from. Times are seconds before now.
    static var agentRun: [Event] {
        func step(
            _ id: Int, _ kind: EventKind, _ summary: String, ago: Double, turn: Int,
            status: EventStatus = .ok, toolUseId: String? = nil, extra: [String: RecordJSON] = [:]
        ) -> Event {
            var attrs: [String: RecordJSON] = [
                "turn": .int(Int64(turn)), "thread": .string("a1b2c3d4"),
            ]
            for (key, value) in extra { attrs[key] = value }
            var e = Event(
                runId: rawRunId, id: id, ts: ModelFixture.ago(ago), kind: kind,
                source: .hostGateway, trust: .agent, toolUseId: toolUseId, summary: summary,
                status: status, attrs: .object(attrs))
            e.blobs = nil
            return e
        }
        func context(_ id: Int, ago: Double, turn: Int, ms: Int64, tokens: Int64) -> Event {
            step(
                id, .context, "", ago: ago, turn: turn,
                extra: [
                    "model": .string("claude-sonnet"), "contextWindow": .int(200_000),
                    "contextTokens": .int(tokens), "inputTokens": .int(tokens - 300),
                    "outputTokens": .int(300), "cacheReadTokens": .int(4000),
                    "durationMs": .int(ms),
                ])
        }
        func call(_ id: Int, _ name: String, _ input: String, ago: Double, turn: Int, key: String)
            -> Event
        {
            step(
                id, .tool, "\(name) \(input)", ago: ago, turn: turn, status: .running,
                toolUseId: key, extra: ["phase": .string("call"), "tool": .string(name)])
        }
        func result(_ id: Int, _ text: String, ago: Double, turn: Int, key: String, ok: Bool = true)
            -> Event
        {
            step(
                id, .tool, text, ago: ago, turn: turn, status: ok ? .ok : .error, toolUseId: key,
                extra: ["phase": .string("result")])
        }
        return [
            event(1, .lifecycle, "Run started"),
            step(2, .user, "Fix the failing test in the parser", ago: 300, turn: 1),
            step(
                3, .assistant, "I will run the tests first.", ago: 290, turn: 1,
                extra: ["part": .string("text")]),
            call(4, "Bash", "{\"command\":\"swift test\"}", ago: 289, turn: 1, key: "t1"),
            context(5, ago: 288, turn: 1, ms: 8000, tokens: 12_400),
            net(6, "api.anthropic.com", "/v1/messages"),
            result(7, "Test Suite failed: 1 failure in ParserTests", ago: 270, turn: 1, key: "t1"),
            step(
                8, .assistant, "title", ago: 268, turn: 1,
                extra: ["side": .int(1), "part": .string("text")]),
            step(
                9, .assistant, "The parser drops the last token. I will read it.", ago: 250,
                turn: 1, extra: ["part": .string("text")]),
            call(10, "Read", "{\"file_path\":\"Parser.swift\"}", ago: 249, turn: 1, key: "t2"),
            context(11, ago: 248, turn: 1, ms: 9000, tokens: 14_900),
            result(12, "No such file: Parser.swift", ago: 240, turn: 1, key: "t2", ok: false),
            step(13, .user, "Try Sources/Parser.swift", ago: 120, turn: 2),
            call(
                14, "Edit", "{\"file_path\":\"Sources/Parser.swift\"}", ago: 100, turn: 2,
                key: "t3"),
            context(15, ago: 99, turn: 2, ms: 6000, tokens: 16_200),
            result(16, "Edited Sources/Parser.swift", ago: 90, turn: 2, key: "t3"),
            call(17, "Bash", "{\"command\":\"swift test\"}", ago: 30, turn: 2, key: "t4"),
            step(
                18, .system, "The context was compacted", ago: 20, turn: 2,
                extra: ["note": .string("reminder")]),
        ]
    }

    private static let requestBlobs: [String: RecordJSON] = [
        "requestHeaders": .string("h1"), "requestBody": .string("b1"),
        "responseHeaders": .string("h2"),
    ]

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func traceAgent(scheme: ColorScheme) async throws {
        try await page(events: Self.agentRun, trace: true, scheme: scheme, name: "runs-trace-agent")
    }

    /// Loads the tab through a fake loader, as the window does when the tab is shown, then
    /// draws the window with what came back.
    private func detail(
        _ events: [Event], id: Int, tab: String, blobs: [String: (Data, Bool)],
        scheme: ColorScheme, name: String
    ) async throws {
        let client = FixedEventsClient(events)
        let feed = EventFeed(
            client: client, runId: Self.runId,
            sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) })
        await feed.fetch()
        let event = try #require(feed.event(id: id))
        let shown = try #require(
            EventDetail.tabs(for: event, partner: EventDetail.partner(of: event, in: feed.events))
                .first { $0.id == tab })
        let store = EventBlobStore(runId: Self.runId, loader: FakeBlobLoader(blobs))
        await store.load(shown)
        #expect(!shown.slots.isEmpty)
        #expect(store.states.count == shown.slots.count)
        let view = RunEventDetail(
            feed: feed, eventId: id, ids: events.map(\.id), loader: FakeBlobLoader(blobs),
            timeZone: TimeZone(identifier: "UTC")!, initialTab: tab, initialStates: store.states,
            onSelect: { _ in }, onClose: {})
        try render(view, name: name, scheme: scheme)
    }

    private static func message(blobs: [String: RecordJSON]) -> Event {
        var request = net(2, "api.anthropic.com", "/v1/messages")
        request.blobs = .object(blobs)
        return request
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func detailRequest(scheme: ColorScheme) async throws {
        let request = Self.message(blobs: Self.requestBlobs)
        let headers = Data(
            #"[["content-type","application/json"],["x-api-key","[redacted]"],["anthropic-version","2023-06-01"]]"#
                .utf8)
        let body = Data(
            #"{"model":"claude-sonnet","max_tokens":1024,"messages":[{"role":"user","content":"Fix the failing test"}],"stream":true}"#
                .utf8)
        try await detail(
            [Self.event(1, .lifecycle, "Run started"), request], id: 2, tab: "Request",
            blobs: ["requestHeaders": (headers, false), "requestBody": (body, false)],
            scheme: scheme, name: "runs-detail-request")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func detailResponseStream(scheme: ColorScheme) async throws {
        let request = Self.message(
            blobs: Self.requestBlobs.merging(
                ["responseBody": .string("b2")], uniquingKeysWith: { $1 }))
        let headers = Data(
            #"[["content-type","text/event-stream"],["set-cookie","[redacted]"]]"#.utf8)
        let stream = """
            event: message_start
            data: {"type":"message_start","message":{"id":"msg_1","model":"claude-sonnet"}}

            event: content_block_delta
            data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello"}}

            event: ping
            data: not json

            """
        try await detail(
            [Self.event(1, .lifecycle, "Run started"), request], id: 2, tab: "Response",
            blobs: [
                "responseHeaders": (headers, false), "responseBody": (Data(stream.utf8), true),
            ], scheme: scheme, name: "runs-detail-response-stream")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func detailTool(scheme: ColorScheme) async throws {
        var events = Self.agentRun
        if let at = events.firstIndex(where: { $0.id == 4 }) {
            events[at].attrs = .object([
                "turn": .int(1), "phase": .string("call"), "tool": .string("Bash"),
            ])
            events[at].blobs = .object(["text": .string("t1")])
        }
        let input = Data(
            #"{"command":"swift test","timeout":120000,"description":"Run the tests"}"#.utf8)
        try await detail(
            events, id: 4, tab: "Input", blobs: ["text": (input, false)], scheme: scheme,
            name: "runs-detail-tool")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func traceHostOnly(scheme: ColorScheme) async throws {
        try await page(events: Self.hostOnly, trace: true, scheme: scheme, name: "runs-trace-host")
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func traceWithContext(scheme: ColorScheme) async throws {
        try await page(
            events: Self.withContext, trace: true, scheme: scheme, name: "runs-trace-context")
    }

    /// Finding F3: the terminal has no background of its own, and its text and caret take the
    /// design system's colours for each appearance.
    @Test func terminalColoursFollowTheAppearance() {
        func hex(_ color: NSColor) -> String {
            let c = color.usingColorSpace(.sRGB) ?? color
            return String(
                format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()),
                Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
        }
        let dark = TerminalLook.colors(for: .dark)
        let light = TerminalLook.colors(for: .light)
        #expect(hex(dark.foreground) == "#F0F2F3")
        #expect(hex(light.foreground) == "#1B1C24")
        #expect(hex(dark.caret) == "#8E5BEB")
        #expect(hex(light.caret) == "#6B3FD4")
        #expect(hex(dark.caretText) == "#14151F")
        #expect(hex(light.caretText) == "#FFFFFF")
    }
}
