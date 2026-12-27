import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// The Context tab in its states, in both colour schemes, to `.build/render/`: a
/// run with requests, subagents, a compaction and MCP servers; an older run without sizes or a
/// compaction size; a run with no context events; and the first read. It checks only that each
/// image is a non-empty PNG; looks are judged by a person.
private struct FixedSiftClient: ContextSiftClient {
    let sift: RunSiftSummary?
    let row: RunSettingRow?

    func getRun(runId: String) async throws -> RunSummary {
        var run = RunSummary(
            id: runId, projectId: "p", agentId: "claude-code", state: .completed, cwd: "/x",
            profile: "default")
        run.sift = sift
        return run
    }

    func runSettings(runId: String) async throws -> RunSettingsReply {
        RunSettingsReply(runId: runId, rows: row.map { [$0] } ?? [])
    }

    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    {
        SetProjectSettingReply(runId: runId, key: key, value: value)
    }
}

@MainActor @Suite struct RunContextTabRenderTests {
    private static let rawRunId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    private static func context(
        _ id: Int, tokens: Int64, cls: String? = nil, sizes: Bool = false
    ) -> Event {
        var attrs: [String: RecordJSON] = [
            "model": .string("claude-sonnet"), TraceKeys.contextWindow: .int(1_000_000),
            TraceKeys.contextTokens: .int(tokens), TraceKeys.outputTokens: .int(1_200),
        ]
        if let cls { attrs[TraceKeys.requestClass] = .string(cls) }
        if sizes {
            attrs[TraceKeys.systemPromptBytes] = .int(42_000)
            attrs[TraceKeys.toolDefsBytes] = .int(38_000)
            attrs[TraceKeys.mcpToolDefsBytes] = .int(12_000)
            attrs[TraceKeys.userTextBytes] = .int(4_500)
            attrs[TraceKeys.agentTextBytes] = .int(16_000)
            attrs[TraceKeys.toolCallsBytes] = .int(9_000)
            attrs[TraceKeys.toolResultsBytes] = .int(210_000)
            attrs[TraceKeys.remindersBytes] = .int(3_000)
            attrs[TraceKeys.otherBytes] = .int(0)
            attrs[TraceKeys.mcpServers] = .array([
                .object(["server": .string("github"), "tools": .int(26), "bytes": .int(9_000)]),
                .object(["server": .string("notion"), "tools": .int(5), "bytes": .int(3_000)]),
            ])
        }
        return Event(
            runId: rawRunId, id: id, ts: ModelFixture.ago(Double(4_000 - id * 10)),
            kind: .context, source: .hostGateway, trust: .host, summary: "Context", status: .ok,
            attrs: .object(attrs))
    }

    private static let started = Event(
        runId: rawRunId, id: 1, ts: ModelFixture.ago(4_100), kind: .lifecycle, source: .hostVM,
        trust: .host, summary: "Run started", status: .ok,
        attrs: .object([
            "state": .string("running"),
            "compactAt": .int(400_000),
        ]))

    /// Grows to past the warn mark, compacts, grows again; subagents on the side.
    private static var fullEvents: [Event] {
        var events = [started]
        var id = 2
        for step in 0..<40 {
            events.append(context(id, tokens: Int64(30_000 + step * 7_500)))
            id += 1
            if step % 6 == 3 {
                events.append(context(id, tokens: 60_000 + Int64(step) * 1_000, cls: "subagent"))
                id += 1
            }
        }
        events.append(context(id, tokens: 40_000, cls: "compaction"))
        id += 1
        for step in 0..<25 {
            events.append(
                context(id, tokens: Int64(45_000 + step * 9_000), sizes: step == 24))
            id += 1
        }
        return events
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func siftSmartWithSums(scheme: ColorScheme) async throws {
        let model = await Self.sift(Self.summary(), row: Self.row(value: "smart"))
        #expect(model.offer == .none)
        try writeSift(model, name: "runs-context-sift-smart", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func siftOff(scheme: ColorScheme) async throws {
        let model = await Self.sift(RunSiftSummary(level: "off"), row: Self.row(value: "off"))
        #expect(model.offer == .apply)
        #expect(model.sift?.text == nil)
        try writeSift(model, name: "runs-context-sift-off", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func siftLocked(scheme: ColorScheme) async throws {
        var row = Self.row(value: "off")
        row.locked = true
        row.savable = false
        row.policyId = "acme-workstations"
        row.policyVersion = 3
        let model = await Self.sift(RunSiftSummary(level: "off"), row: row)
        guard case .locked(let words) = model.offer else {
            Issue.record("not locked: \(model.offer)")
            return
        }
        #expect(words.contains("acme-workstations"))
        try writeSift(model, name: "runs-context-sift-locked", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func siftAfterApply(scheme: ColorScheme) async throws {
        let model = await Self.sift(RunSiftSummary(level: "off"), row: Self.row(value: "off"))
        await model.apply()
        #expect(model.offer == .applied)
        try writeSift(model, name: "runs-context-sift-applied", scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func siftLongNamesNarrow(scheme: ColorScheme) async throws {
        let model = await Self.sift(
            Self.summary(rules: ["pnpm-install", "cargo-build", "pip-install"]),
            row: Self.row(value: "cap"))
        try writeSift(
            model, name: "runs-context-sift-narrow", scheme: scheme, width: 420, height: 1_850)
    }

    @Test func anAgentWithoutSiftGetsNoButton() async {
        var row = Self.row(value: "off")
        row.limits = nil
        row.savable = false
        #expect(await Self.sift(nil, row: row).offer == .none)
        #expect(await Self.sift(nil, row: nil).offer == .none)
    }

    private static func summary(
        rules: [String] = ["pytest", "pip-install", "git-commit"]
    ) -> RunSiftSummary {
        RunSiftSummary(
            level: "smart", calls: 12, bytesIn: 900_000, bytesOut: 88_000, linesLeftOut: 1_160,
            topRules: zip(rules, [500_000, 200_000, 112_000]).map {
                RunSiftSummary.Rule(rule: $0.0, bytesSaved: $0.1)
            })
    }

    private static func row(value: String) -> RunSettingRow {
        RunSettingRow(
            key: "run.context.sift", value: value, savable: true,
            limits: RunSettingLimits(choices: ["off", "cap", "smart"]))
    }

    private static func sift(_ summary: RunSiftSummary?, row: RunSettingRow?) async
        -> ContextSiftModel
    {
        let model = ContextSiftModel(
            runId: "r1", client: FixedSiftClient(sift: summary, row: row))
        await model.refresh()
        return model
    }

    private func writeSift(
        _ model: ContextSiftModel, name: String, scheme: ColorScheme, width: CGFloat = 900,
        height: CGFloat = 1_500
    ) throws {
        let view = RunContextTab(events: Self.fullEvents, loaded: true, sift: model).padding(16)
        try write(view, name: name, scheme: scheme, height: height, width: width)
    }

    private func write(
        _ view: some View, name: String, scheme: ColorScheme, height: CGFloat,
        width: CGFloat = 900
    )
        throws
    {
        let framed =
            view
            .frame(width: width, height: height)
            .background(Color.av.bgWindow)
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

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) throws {
        let series = ContextSeries(events: Self.fullEvents)
        #expect(series.compactAt == 400_000)
        #expect(series.compactions.count == 1)
        #expect(series.parts?.rows.first { $0.kind == .mcpTools }?.servers.count == 2)
        let view = RunContextTab(events: Self.fullEvents, loaded: true).padding(16)
        try write(view, name: "runs-context-tab", scheme: scheme, height: 1_300)
    }

    /// An older run: no sizes, no compaction size, no class; the window is the full mark.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func olderRun(scheme: ColorScheme) throws {
        let events = (2..<12).map { Self.context($0, tokens: Int64($0) * 20_000) }
        let series = ContextSeries(events: events)
        #expect(series.parts == nil)
        #expect(series.fullMark == 1_000_000)
        let view = RunContextTab(events: events, loaded: true).padding(16)
        try write(view, name: "runs-context-old", scheme: scheme, height: 900)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) throws {
        let view = RunContextTab(events: [Self.started], loaded: true).padding(16)
        try write(view, name: "runs-context-empty", scheme: scheme, height: 400)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func loading(scheme: ColorScheme) throws {
        let view = RunContextTab(events: [], loaded: false).padding(16)
        try write(view, name: "runs-context-loading", scheme: scheme, height: 400)
    }
}

/// The files group: a daemon that lists three entries and reads a file with
/// Markdown and a link in it.
final class FilesDaemon: ContextFilesClient, @unchecked Sendable {
    func contextFiles(_ request: ContextFilesRequest) async throws -> ContextFilesReply {
        ContextFilesReply(entries: [
            ContextEntryListing(
                id: "memory", title: "Memory", base: .home, folder: true, status: .ok,
                files: [
                    ContextFileItem(name: "CLAUDE.md", size: 1_200),
                    ContextFileItem(name: "notes/a.md", size: 48_000),
                ]),
            ContextEntryListing(
                id: "rules", title: "Rules", base: .workspace, folder: false,
                status: .notFound, files: []),
            ContextEntryListing(
                id: "link", title: "Linked", base: .home, folder: false, status: .refused,
                files: []),
        ])
    }

    func readContextFile(_ request: ContextFileRequest) async throws -> ContextFileReply {
        ContextFileReply(
            text: "# Title\n**bold** and [a](http://x)\n", size: 900_000, truncated: true)
    }
}

extension RunContextTabRenderTests {
    private static let filesRun = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"

    private func writeFiles(_ view: some View, name: String, scheme: ColorScheme, height: CGFloat)
        throws
    {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        url.appendPathComponent(".build/render", isDirectory: true)
        let framed =
            view
            .frame(width: 900, height: height)
            .background(Color.av.bgWindow)
            .environment(\.colorScheme, scheme)
            .environment(\.avStaticLayout, true)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try png.write(
            to: url.appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }

    /// The group after "Load", and the sheet of an opened file whose text is shown literally.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func filesGroupAndSheet(scheme: ColorScheme) async throws {
        let model = ContextFilesModel(runId: Self.filesRun, client: FilesDaemon())
        await model.load()
        guard case .loaded(let entries) = model.state else {
            Issue.record("not loaded")
            return
        }
        #expect(entries.count == 3)
        try writeFiles(
            RunContextFiles(model: model).padding(16), name: "runs-context-files",
            scheme: scheme, height: 300)
        await model.open(entry: entries[0], index: 0)
        let file = try #require(model.opened)
        #expect(file.text.contains("**bold**"))
        #expect(file.text.contains("[a](http://x)"))
        #expect(file.truncated)
        try writeFiles(
            ContextFileSheet(model: model), name: "runs-context-file-sheet", scheme: scheme,
            height: 400)
    }
}
