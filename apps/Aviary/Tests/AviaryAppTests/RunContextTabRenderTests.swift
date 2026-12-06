import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI
import Testing

/// A daemon for the Context tab's pictures: the four context rows, and a refusal on save.
private final class ContextSettingsClient: RunSettingsClient, @unchecked Sendable {
    /// The value of `auto.context`; nil leaves the row out.
    let level: String?

    init(level: String? = nil) { self.level = level }

    func runSettings(runId: String) async throws -> RunSettingsReply {
        var rows = baseRows
        if let level {
            rows.append(
                RunSettingRow(
                    key: "auto.context", value: level, level: .project, savable: true,
                    limits: RunSettingLimits(
                        choices: ["off", "suggest", "apply"])))
        }
        return RunSettingsReply(runId: runId, rows: rows)
    }

    private var baseRows: [RunSettingRow] {
        [
            RunSettingRow(
                key: "run.context.size", value: "auto", level: .default, savable: true,
                projectValue: "400000",
                limits: RunSettingLimits(
                    minimum: 100_000, maximum: 1_000_000, choices: ["auto"])),
            RunSettingRow(
                key: "run.context.warnAt", value: "70", level: .global, savable: true,
                limits: RunSettingLimits(minimum: 50, maximum: 95)),
            RunSettingRow(
                key: "run.context.actAt", value: "90", level: .default, savable: true,
                limits: RunSettingLimits(minimum: 60, maximum: 99)),
            RunSettingRow(
                key: "run.agent.mcp.allow", values: ["github"], level: .project, savable: true,
                projectValues: []),
            RunSettingRow(
                key: "run.context.atAct", value: "notify", level: .default, savable: true,
                limits: RunSettingLimits(
                    choices: ["notify", "compact", "pause"],
                    unavailable: ["compact", "pause"])),
        ]
    }

    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    {
        throw AviaryError(
            .configInvalid, message: "run.context.actAt must be above run.context.warnAt.")
    }
}

/// A daemon that types every context command.
private final class TypingDaemon: ContextCommandClient, @unchecked Sendable {
    func typeContextCommand(_ request: TypeContextCommandRequest) async throws
        -> TypeContextCommandReply
    { TypeContextCommandReply(typed: true) }
}

/// A daemon that takes every advice step.
private final class AcceptingAdvice: AdviceClient, @unchecked Sendable {
    let reply: RankAdviceReply

    init(reply: RankAdviceReply = RankAdviceReply(order: [], provider: .rules, fellBack: false)) {
        self.reply = reply
    }

    func reportAdviceStep(_ request: ReportAdviceStepRequest) async throws
        -> ReportAdviceStepReply
    { ReportAdviceStepReply(recorded: true) }

    func adviceRecords(_ request: AdviceRecordsRequest) async throws -> AdviceRecordsReply {
        AdviceRecordsReply(jsonLines: "")
    }

    func rankAdvice(_ request: RankAdviceRequest) async throws -> RankAdviceReply {
        reply
    }

    func undoAdvice(_ request: UndoAdviceRequest) async throws -> UndoAdviceReply {
        UndoAdviceReply(undone: false)
    }
}

/// The Context tab (CTX-APP-1) in its states, in both colour schemes, to `.build/render/`: a
/// run with requests, subagents, a compaction and MCP servers; an older run without sizes or a
/// compaction size; a run with no context events; and the first read. It checks only that each
/// image is a non-empty PNG; looks are judged by a person.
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
            "state": .string("running"), "contextSize": .string("auto"),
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

    private func write(_ view: some View, name: String, scheme: ColorScheme, height: CGFloat)
        throws
    {
        let framed =
            view
            .frame(width: 900, height: height)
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

    private func settings(refused: Bool, level: String? = nil) async -> RunSettingsModel {
        let model = RunSettingsModel(
            runId: Self.rawRunId.rawValue, projectPath: "/Users/someone/Projects/app",
            client: ContextSettingsClient(level: level))
        await model.load()
        if refused { await model.save(.contextActAt, value: "60") }
        return model
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) async throws {
        let model = await settings(refused: true)
        #expect(
            model.rowErrors[.contextActAt] == "run.context.actAt must be above run.context.warnAt.")
        let series = ContextSeries(events: Self.fullEvents, marks: model.contextMarks)
        #expect(series.compactAt == 400_000)
        #expect(series.compactions.count == 1)
        #expect(series.passedWarn)
        #expect(series.parts?.rows.first { $0.kind == .mcpTools }?.servers.count == 2)
        let view = RunContextTab(events: Self.fullEvents, loaded: true, settings: model)
            .padding(16)
        try write(view, name: "runs-context-tab", scheme: scheme, height: 1_500)
    }

    /// The size control (amendment C70): a saved number shows the menu on "A number of tokens"
    /// with the field, and the help line.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sizeChoice(scheme: ColorScheme) async throws {
        let model = await settings(refused: false, level: "apply")
        #expect(model.contextSizeChoice == .tokens(400_000))
        #expect(model.canLetAviaryDecideContextSize)
        let view = RunContextTab(events: [Self.started], loaded: true, settings: model)
            .padding(16)
        try write(view, name: "runs-context-size-choice", scheme: scheme, height: 1_100)
    }

    /// An older run: no sizes, no compaction size, no class; the window is the full mark.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func olderRun(scheme: ColorScheme) async throws {
        let events = (2..<12).map { Self.context($0, tokens: Int64($0) * 20_000) }
        let series = ContextSeries(events: events)
        #expect(series.parts == nil)
        #expect(series.fullMark == 1_000_000)
        let view = RunContextTab(events: events, loaded: true, settings: nil).padding(16)
        try write(view, name: "runs-context-old", scheme: scheme, height: 900)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = await settings(refused: false)
        let view = RunContextTab(events: [Self.started], loaded: true, settings: model)
            .padding(16)
        try write(view, name: "runs-context-empty", scheme: scheme, height: 700)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func loading(scheme: ColorScheme) async throws {
        let view = RunContextTab(events: [], loaded: false, settings: nil).padding(16)
        try write(view, name: "runs-context-loading", scheme: scheme, height: 500)
    }

    /// CTX-APP-2: suggestions on, a live run whose turn ended, the agent's commands on.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func suggestions(scheme: ColorScheme) async throws {
        let model = await settings(refused: false, level: "suggest")
        var events = Self.fullEvents
        var last = events.removeLast()
        if case .object(var attrs)? = last.attrs {
            attrs[TraceKeys.stopReason] = .string("end_turn")
            last.attrs = .object(attrs)
        }
        events.append(last)
        let found = ContextAdvice.suggestions(
            events: events,
            settings: ContextAdviceInputs.settings(
                rows: model.rows, compactAt: 400_000, runState: .running))
        #expect(!found.isEmpty)
        #expect(ContextTurn.ended(events: events))
        let advice = ContextSuggestionsModel(
            runId: Self.rawRunId.rawValue, client: AcceptingAdvice())
        let view = RunContextTab(
            events: events, loaded: true, settings: model, runState: .running,
            commands: ContextAgentCommands(compact: "/compact", clear: "/clear"), advice: advice,
            sender: ContextCommandSender(runId: Self.rawRunId.rawValue, client: TypingDaemon())
        )
        .padding(16)
        try write(view, name: "runs-context-suggestions", scheme: scheme, height: 1_900)
    }

    /// ADV-APP: the order caption of the local model and the applied size with Undo.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func appliedAndOrdered(scheme: ColorScheme) async throws {
        let model = await settings(refused: false, level: "suggest")
        var events = Self.fullEvents
        var last = events.removeLast()
        if case .object(var attrs)? = last.attrs {
            attrs[TraceKeys.stopReason] = .string("end_turn")
            last.attrs = .object(attrs)
        }
        events.append(last)
        events[0] = Event(
            runId: Self.rawRunId, id: 1, ts: ModelFixture.ago(4_100), kind: .lifecycle,
            source: .hostVM, trust: .host, summary: "Run started", status: .ok,
            attrs: .object([
                "state": .string("running"), "contextSize": .string("600000"),
                "compactAt": .int(400_000),
            ]))
        var step = try #require(
            AdvisorStep(domain: .context, suggestionId: .compactsOften, result: .applied)
                .event(runId: Self.rawRunId, at: ModelFixture.ago(4_090)))
        step.id = 900
        events.append(step)
        let found = ContextAdvice.suggestions(
            events: events,
            settings: ContextAdviceInputs.settings(
                rows: model.rows, compactAt: 400_000, runState: .running))
        #expect(!found.isEmpty)
        let advice = ContextSuggestionsModel(
            runId: Self.rawRunId.rawValue,
            client: AcceptingAdvice(
                reply: RankAdviceReply(
                    order: found.map(\.id).reversed(), provider: .localModel, fellBack: false)))
        await advice.rank(found)
        #expect(advice.orderCaption == ContextSuggestionText.modelOrdered)
        let applied = try #require(
            ContextAppliedSize.read(events: events, startSize: "600000"))
        #expect(!applied.undone)
        let view = RunContextTab(
            events: events, loaded: true, settings: model, runState: .running, advice: advice
        )
        .padding(16)
        try write(view, name: "runs-context-applied-ordered", scheme: scheme, height: 1_900)
    }

    /// CTX-APP-2: suggestions off, an ended run: the buttons are off with the reason.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func suggestionsOff(scheme: ColorScheme) async throws {
        let model = await settings(refused: false, level: "off")
        let view = RunContextTab(
            events: Self.fullEvents, loaded: true, settings: model, runState: .completed,
            commands: ContextAgentCommands(compact: "/compact", clear: "/clear"),
            advice: ContextSuggestionsModel(runId: Self.rawRunId.rawValue, client: nil),
            sender: ContextCommandSender(runId: Self.rawRunId.rawValue, client: TypingDaemon())
        )
        .padding(16)
        try write(view, name: "runs-context-suggestions-off", scheme: scheme, height: 1_700)
    }

    /// CTX-APP-2: the notices of the warn and act marks.
    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func markNotices(scheme: ColorScheme) throws {
        let marks = ContextMarks(warnAt: 70, actAt: 90)
        let view = VStack(alignment: .leading, spacing: 12) {
            ContextMarkNoticeLine(
                text: ContextMarkNotices.text(.warn, marks: marks), act: false, onOpen: {},
                onClose: {})
            ContextMarkNoticeLine(
                text: ContextMarkNotices.text(.act, marks: marks), act: true, onOpen: {},
                onClose: {})
        }
        .padding(16)
        try write(view, name: "runs-context-notices", scheme: scheme, height: 120)
    }
}

/// The files group (ruling S9): a daemon that lists three entries and reads a file with
/// Markdown and a link in it.
private final class FilesDaemon: ContextFilesClient, @unchecked Sendable {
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
