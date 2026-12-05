import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A daemon that records the advice steps it is sent, and can fail them.
private actor FakeAdvice: AdviceClient {
    private(set) var steps: [ReportAdviceStepRequest] = []
    private var failing = false
    private var records = ""

    func fail(_ on: Bool) { failing = on }
    func setRecords(_ text: String) { records = text }

    func reportAdviceStep(_ request: ReportAdviceStepRequest) async throws
        -> ReportAdviceStepReply
    {
        if failing { throw AviaryError(.internal, message: "the store is full") }
        steps.append(request)
        return ReportAdviceStepReply(recorded: true)
    }

    func adviceRecords(_ request: AdviceRecordsRequest) async throws -> AdviceRecordsReply {
        if failing { throw AviaryError(.internal, message: "no") }
        return AdviceRecordsReply(jsonLines: records)
    }
}

@MainActor
@Suite struct ContextAdviceModelTests {
    private static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!

    private static func context(
        _ id: Int, tokens: Int64, window: Int64 = 200_000, turn: Int? = nil,
        stop: String? = nil, side: Bool = false, cls: String? = nil
    ) -> Event {
        var attrs: [String: RecordJSON] = [
            TraceKeys.contextTokens: .int(tokens), TraceKeys.contextWindow: .int(window),
        ]
        if let turn { attrs[TraceKeys.turn] = .int(Int64(turn)) }
        if let stop { attrs[TraceKeys.stopReason] = .string(stop) }
        if side { attrs[TraceKeys.side] = .int(1) }
        if let cls { attrs[TraceKeys.requestClass] = .string(cls) }
        return Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: .context,
            source: .hostGateway, trust: .host, summary: "s", status: .ok, attrs: .object(attrs))
    }

    private static func prompt(_ id: Int) -> Event {
        Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: .user,
            source: .hostGateway, trust: .host, summary: "p", status: .ok, attrs: .object([:]))
    }

    private static func lifecycle(_ id: Int, compactAt: Int64? = nil) -> Event {
        var attrs: [String: RecordJSON] = ["state": .string("running")]
        if let compactAt { attrs["compactAt"] = .int(compactAt) }
        return Event(
            runId: runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000), kind: .lifecycle,
            source: .hostVM, trust: .host, summary: "Run resumed", status: .ok,
            attrs: .object(attrs))
    }

    private static func rows(level: String) -> [RunSettingRow] {
        [
            RunSettingRow(key: RunSettingKey.autoContext.rawValue, value: level, savable: true),
            RunSettingRow(key: RunSettingKey.contextWarnAt.rawValue, value: "70", savable: true),
        ]
    }

    /// One main request at 75% of the window: past the warn mark of 70%.
    private static let pastWarn = [context(1, tokens: 150_000)]

    private static func suggestions(level: String, events: [Event] = pastWarn)
        -> [ContextSuggestion]
    {
        let rows = rows(level: level)
        return ContextAdvice.suggestions(
            events: events,
            settings: ContextAdviceInputs.settings(rows: rows, compactAt: nil, runState: .running))
    }

    // MARK: Levels

    @Test func suggestionsShowOnlyAtSuggest() {
        #expect(ContextAdviceInputs.showsSuggestions(.suggest))
        #expect(!ContextAdviceInputs.showsSuggestions(.off))
        #expect(!ContextAdviceInputs.showsSuggestions(.apply))
        #expect(ContextAdviceInputs.level(rows: Self.rows(level: "suggest")) == .suggest)
        #expect(ContextAdviceInputs.level(rows: Self.rows(level: "off")) == .off)
        #expect(ContextAdviceInputs.level(rows: Self.rows(level: "nonsense")) == .off)
        #expect(ContextAdviceInputs.level(rows: []) == .off)
        #expect(Self.suggestions(level: "off").isEmpty)
        let found = Self.suggestions(level: "suggest")
        #expect(found.map(\.id).contains(.passedWarnMark))
    }

    @Test func aRowSaysWhatWasMeasuredAndWhatItProposes() throws {
        let warn = try #require(
            Self.suggestions(level: "suggest").first { $0.id == .passedWarnMark })
        let row = ContextSuggestionText.row(warn)
        #expect(!row.measured.isEmpty)
        #expect(!row.proposal.isEmpty)
        #expect(row.applyTitle == ContextCommandText.compact)
        #expect(ContextSuggestionText.applyTitle(.setContextSize(400_000)) != nil)
        #expect(ContextSuggestionText.applyTitle(nil) == nil)
    }

    @Test func autoKeysAreInTheAdviceGroupWithUnavailableValuesOff() {
        for key in [RunSettingKey.autoContext, .autoMemory, .autoModel, .autoProvider] {
            #expect(RunSettingGroup.of(key) == .advice)
        }
        let item = ContextSettingRows.item(
            key: .autoContext,
            row: RunSettingRow(
                key: "auto.context", value: "suggest", savable: true,
                limits: RunSettingLimits(
                    choices: ["off", "suggest", "apply"], unavailable: ["apply"])),
            error: nil)
        guard case .choice(let options, let selection) = item.control else {
            Issue.record("not a choice")
            return
        }
        #expect(selection == "suggest")
        #expect(options.map(\.available) == [true, true, false])
    }

    // MARK: Reports

    @Test func showIsReportedOnceThenTheChoice() async throws {
        let fake = FakeAdvice()
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: fake)
        let found = Self.suggestions(level: "suggest")
        let warn = try #require(found.first { $0.id == .passedWarnMark })
        await model.show(found)
        await model.show(found)
        var done: [ContextAdviceAction] = []
        await model.apply(warn) {
            done.append($0)
            return true
        }
        await model.apply(warn) {
            done.append($0)
            return true
        }
        let steps = await fake.steps.filter { $0.suggestionId == .passedWarnMark }
        #expect(steps.map(\.result) == [.shown, .accepted])
        #expect(model.choiceSent.contains(.passedWarnMark))
        #expect(steps.allSatisfy { $0.domain == .context && $0.runId == Self.runId.rawValue })
        #expect(done == [.compactNow])
        #expect(model.rows(found).first { $0.id == .passedWarnMark }?.applied == true)
    }

    @Test func dismissHidesTheRowAndReportsShownFirst() async throws {
        let fake = FakeAdvice()
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: fake)
        let found = Self.suggestions(level: "suggest")
        let warn = try #require(found.first { $0.id == .passedWarnMark })
        await model.dismiss(warn)
        #expect(await fake.steps.map(\.result) == [.shown, .dismissed])
        #expect(!model.rows(found).contains { $0.id == .passedWarnMark })
        var done = false
        await model.apply(warn) { _ in
            done = true
            return true
        }
        #expect(!done)
    }

    @Test func aFailedReportNeverBlocksTheAction() async throws {
        let fake = FakeAdvice()
        await fake.fail(true)
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: fake)
        let found = Self.suggestions(level: "suggest")
        let warn = try #require(found.first { $0.id == .passedWarnMark })
        await model.show(found)
        #expect(model.reportNote?.contains("the store is full") == true)
        var done = false
        await model.apply(warn) { _ in
            done = true
            return true
        }
        #expect(done)
        // A shown that failed is asked again before the choice, once the daemon answers.
        await fake.fail(false)
        let other = ContextSuggestionsModel(runId: Self.runId.rawValue, client: fake)
        await fake.fail(true)
        await other.show(found)
        await fake.fail(false)
        await other.dismiss(warn)
        #expect(await fake.steps.map(\.result) == [.shown, .dismissed])
    }

    @Test func noDaemonStillActs() async throws {
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: nil)
        let warn = try #require(Self.suggestions(level: "suggest").first)
        #expect(!model.hasDaemon)
        await model.show([warn])
        #expect(model.reportNote == nil)
        if warn.action != nil {
            var done = false
            await model.apply(warn) { _ in
                done = true
                return true
            }
            #expect(done)
        }
    }

    // MARK: Buttons

    @Test func buttonStatesFollowTheRunAndTheTurn() {
        func state(
            _ command: String? = "/compact", run: RunState = .running, ended: Bool = true,
            request: Bool = true, type: Bool = true
        ) -> ContextCommandButton {
            ContextCommandButton.state(
                command: command, runState: run, turnEnded: ended, hasRequest: request,
                canType: type)
        }
        #expect(state() == .enabled)
        #expect(state(nil) == .hidden)
        #expect(state(nil, run: .completed) == .hidden)
        #expect(state(type: false) == .disabled(ContextCommandText.noDaemon))
        #expect(state(run: .paused) == .disabled(ContextCommandText.standby))
        for run in [RunState.queued, .starting, .completed, .failed, .interrupted] {
            #expect(state(run: run) == .disabled(ContextCommandText.notRunning))
        }
        #expect(state(request: false) == .disabled(ContextCommandText.noRequest))
        #expect(state(ended: false) == .disabled(ContextCommandText.working))
    }

    @Test func theTurnEndsOnEndTurnAndAPromptStartsANewOne() {
        #expect(!ContextTurn.ended(events: []))
        #expect(ContextTurn.ended(events: [Self.context(1, tokens: 10, stop: "end_turn")]))
        #expect(!ContextTurn.ended(events: [Self.context(1, tokens: 10, stop: "tool_use")]))
        #expect(
            !ContextTurn.ended(events: [
                Self.context(1, tokens: 10, stop: "end_turn"), Self.prompt(2),
            ]))
        // Review M2: it fails closed. A later side-labelled or subagent request, even one
        // that says `end_turn`, keeps the turn open: the label is the agent's own word.
        let end = Self.context(1, tokens: 10, stop: "end_turn")
        #expect(
            !ContextTurn.ended(events: [
                end, Self.context(2, tokens: 10, stop: "end_turn", side: true),
            ]))
        #expect(
            !ContextTurn.ended(events: [
                end, Self.context(2, tokens: 10, stop: "tool_use", side: true),
            ]))
        #expect(
            !ContextTurn.ended(events: [
                end, Self.context(2, tokens: 10, stop: "end_turn", cls: "subagent"),
            ]))
        #expect(
            !ContextTurn.ended(events: [Self.context(1, tokens: 10, stop: "end_turn", side: true)]))
        // A pause or a resume after the end: not ended until the next main request ends.
        #expect(!ContextTurn.ended(events: [end, Self.lifecycle(2)]))
        #expect(
            ContextTurn.ended(events: [
                end, Self.lifecycle(2), Self.context(3, tokens: 10, stop: "end_turn"),
            ]))
        // The order of the list does not matter, only the ids.
        #expect(!ContextTurn.ended(events: [Self.prompt(2), end]))
    }

    @Test func agentCommandsComeFromTheDefinitionOnly() throws {
        let json = Data(
            #"{"id":"claude-code","context":{"compactCommand":"/compact","clearCommand":"/clear"}}"#
                .utf8)
        #expect(
            ContextAgentCommands.read(definition: json, agentId: "claude-code")
                == ContextAgentCommands(compact: "/compact", clear: "/clear"))
        #expect(ContextAgentCommands.read(definition: json, agentId: "other") == nil)
        let bad = Data(
            #"{"id":"a","context":{"compactCommand":"/compact; rm","clearCommand":"clear"}}"#.utf8)
        #expect(
            ContextAgentCommands.read(definition: bad, agentId: "a") == ContextAgentCommands.none)
        #expect(ContextAgentCommands.read(definition: Data("[]".utf8), agentId: "a") == nil)

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-ctx-cmds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try json.write(to: folder.appendingPathComponent("claude-code.json"))
        #expect(ContextAgentCommands.read(agentId: "claude-code", in: folder).compact == "/compact")
        #expect(ContextAgentCommands.read(agentId: "nobody", in: folder) == .none)
    }

    @Test func theBundledClaudeCodeDefinitionNamesBothCommands() throws {
        // The definition the app bundles, read from the source tree.
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/agents")
        let commands = ContextAgentCommands.read(agentId: "claude-code", in: folder)
        #expect(commands == ContextAgentCommands(compact: "/compact", clear: "/clear"))
    }

    @Test func typingWaitsForTheTerminalOfItsRun() {
        var clock = Date(timeIntervalSince1970: 1_000)
        var open = true
        let typing = RunAgentTyping(runId: "run_a", canType: { open }, now: { clock })
        var sent: [String] = []
        #expect(typing.request("/compact"))
        #expect(typing.pendingCommand == "/compact")
        #expect(typing.connect(runId: "run_b") { sent.append($0) } == nil)
        #expect(sent.isEmpty)
        let token = typing.connect(runId: "run_a") { sent.append($0) }
        #expect(sent == ["/compact"])
        #expect(typing.pendingCommand == nil)
        #expect(typing.lastTyped == ContextCommandText.typed("/compact"))
        #expect(!typing.request("not a command"))
        #expect(sent == ["/compact"])
        #expect(typing.request("/clear"))
        #expect(sent == ["/compact", "/clear"])
        if let token { typing.disconnect(token) }
        typing.request("/compact")
        clock += RunAgentTyping.pendingLifetime + 1
        #expect(typing.pendingCommand == nil)
        typing.request("/compact")
        typing.dropPending()
        #expect(typing.pendingCommand == nil)
        #expect(RunAgentTyping.pendingLifetime == 5)
    }

    @Test func typingWithNoGateTypesNothing() {
        let typing = RunAgentTyping(runId: "run_a", now: { Date(timeIntervalSince1970: 0) })
        var sent: [String] = []
        _ = typing.connect(runId: "run_a") { sent.append($0) }
        #expect(!typing.request("/compact"))
        #expect(sent.isEmpty)
        #expect(typing.lastTyped == ContextCommandText.notTyped)
    }

    @Test func aPendingCommandIsDroppedWhenTheGateClosesBeforeConnect() {
        let clock = Date(timeIntervalSince1970: 1_000)
        var open = true
        let typing = RunAgentTyping(runId: "run_a", canType: { open }, now: { clock })
        var sent: [String] = []
        // The turn reopens (a prompt typed elsewhere) while the command waits.
        typing.request("/compact")
        open = false
        #expect(typing.connect(runId: "run_a") { sent.append($0) } != nil)
        #expect(sent.isEmpty)
        #expect(typing.pendingCommand == nil)
        #expect(typing.lastTyped == ContextCommandText.notTyped)
        // The run pauses: the sender is connected, the gate is asked again before the text.
        open = true
        #expect(typing.request("/clear"))
        #expect(sent == ["/clear"])
        open = false
        #expect(!typing.request("/clear"))
        #expect(sent == ["/clear"])
        // A closed gate at the request drops a command that was waiting.
        let other = RunAgentTyping(runId: "run_b", canType: { open }, now: { clock })
        open = true
        other.request("/compact")
        open = false
        #expect(!other.request("/clear"))
        #expect(other.pendingCommand == nil)
    }

    @Test func applyOnACompactRowDuringATurnTypesNothing() async throws {
        // The Apply of a `compactNow` row has the state of "Compact now".
        let working = ContextCommandButton.state(
            command: "/compact", runState: .running, turnEnded: false, hasRequest: true,
            canType: true)
        #expect(ContextCommandButton.apply(.compactNow, compact: working) == working)
        #expect(ContextCommandButton.apply(.compactNow, compact: .hidden) == .hidden)
        #expect(ContextCommandButton.apply(.compactNow, compact: .enabled) == .enabled)
        #expect(ContextCommandButton.apply(.setContextSize(400_000), compact: working) == .enabled)
        #expect(ContextCommandButton.apply(nil, compact: .enabled) == .hidden)

        // The view's action, as `RunContextTab.perform` runs it, while the turn runs.
        let events = [Self.context(1, tokens: 150_000, stop: "tool_use")]
        var running: AviaryKit.RunState = .running
        let typing = RunAgentTyping(
            runId: "run_a", canType: { running == .running && ContextTurn.ended(events: events) },
            now: { Date(timeIntervalSince1970: 0) })
        var sent: [String] = []
        _ = typing.connect(runId: "run_a") { sent.append($0) }
        let fake = FakeAdvice()
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: fake)
        let found = Self.suggestions(level: "suggest", events: events)
        let warn = try #require(found.first { $0.id == .passedWarnMark })
        #expect(warn.action == .compactNow)
        await model.apply(warn) { _ in typing.request("/compact") }
        #expect(sent.isEmpty)
        // Review L1: the row keeps Apply, the choice is recorded once.
        #expect(model.rows(found).first { $0.id == .passedWarnMark }?.applied == false)
        #expect(model.choiceSent.contains(.passedWarnMark))
        running = .paused
        await model.apply(warn) { _ in typing.request("/compact") }
        #expect(sent.isEmpty)
        let steps = await fake.steps.filter { $0.suggestionId == .passedWarnMark }
        #expect(steps.map(\.result) == [.shown, .accepted])
    }

    @Test func aFailedActionKeepsApplyAndCanBeTriedAgain() async throws {
        let fake = FakeAdvice()
        let model = ContextSuggestionsModel(runId: Self.runId.rawValue, client: fake)
        let found = Self.suggestions(level: "suggest")
        let warn = try #require(found.first { $0.id == .passedWarnMark })
        var tries = 0
        await model.apply(warn) { _ in
            tries += 1
            return false
        }
        #expect(model.rows(found).first { $0.id == .passedWarnMark }?.applied == false)
        await model.dismiss(warn)
        #expect(model.rows(found).contains { $0.id == .passedWarnMark })
        await model.apply(warn) { _ in
            tries += 1
            return true
        }
        #expect(tries == 2)
        #expect(model.rows(found).first { $0.id == .passedWarnMark }?.applied == true)
        let steps = await fake.steps.filter { $0.suggestionId == .passedWarnMark }
        #expect(steps.map(\.result) == [.shown, .accepted])
    }

    // MARK: The whole run for the rules (review M3)

    @Test func aLongRunGivesTheSameSuggestionsAsTheFullEventList() async {
        let client = FakeEventsClient()
        var all: [Event] = [Self.lifecycle(1, compactAt: 160_000)]
        var id = 1
        // 3,000 requests, longer than the feed's first window of 2,000 events, with a tool
        // event between each (a kind the rules do not read) and a compaction every 300.
        for n in 0..<3_000 {
            id += 1
            let tokens = Int64(40_000 + (n % 300) * 400)
            all.append(Self.context(id, tokens: tokens, stop: n % 7 == 0 ? "end_turn" : "tool_use"))
            if n % 50 == 0 {
                id += 1
                all.append(Self.prompt(id))
            }
            id += 1
            all.append(
                Event(
                    runId: Self.runId, id: id, ts: EpochMicroseconds(Double(id) * 1_000_000),
                    kind: .tool, source: .hostGateway, trust: .host, summary: "t", status: .ok,
                    attrs: .object([:])))
        }
        client.add(all)
        let rules = ContextRuleEvents(runId: Self.runId.rawValue, client: client)
        await rules.load()
        #expect(rules.hasLoaded && !rules.loadFailed)
        let read = all.filter { [.context, .user, .lifecycle].contains($0.kind) }
        #expect(rules.events.map(\.id) == read.map(\.id))
        #expect(rules.compactAt == 160_000)
        #expect(client.requests.allSatisfy { $0.afterId >= 0 && $0.tail == nil })
        #expect(client.requests.first?.afterId == 0)
        for state in [AviaryKit.RunState.running, .completed] {
            let settings = ContextAdviceInputs.settings(
                rows: Self.rows(level: "suggest"), compactAt: rules.compactAt, runState: state)
            let full = ContextAdvice.suggestions(events: all, settings: settings)
            #expect(rules.suggestions(settings: settings) == full)
            #expect(!full.isEmpty)
        }
        // The feed's window of the newest 2,000 events has lost the start and its compactAt.
        #expect(ContextRuleEvents.compactAt(in: Array(all.suffix(2_000))) == nil)
        // New events are read after the last one, not from 0 again.
        let before = client.requestCount
        client.add([Self.context(id + 1, tokens: 10, stop: "end_turn")])
        await rules.load()
        #expect(rules.events.last?.id == id + 1)
        #expect(client.requests[before].afterId == read.last?.id)
    }

    @Test func aFailedReadSaysSoAndKeepsNoRules() async {
        let client = FakeEventsClient()
        client.fail(true)
        let rules = ContextRuleEvents(runId: Self.runId.rawValue, client: client)
        await rules.load()
        #expect(rules.hasLoaded && rules.loadFailed && rules.events.isEmpty)
    }

    // MARK: Notices

    @Test func aNoticeComesOncePerMarkPerRun() {
        let notices = ContextMarkNotices()
        notices.update(runId: "r", passedWarn: false, passedAct: false, active: true)
        #expect(notices.notice(runId: "r") == nil)
        notices.update(runId: "r", passedWarn: true, passedAct: false, active: true)
        #expect(notices.notice(runId: "r") == .warn)
        notices.dismiss(runId: "r")
        notices.update(runId: "r", passedWarn: true, passedAct: false, active: true)
        #expect(notices.notice(runId: "r") == nil)
        notices.update(runId: "r", passedWarn: true, passedAct: true, active: true)
        #expect(notices.notice(runId: "r") == .act)
        notices.dismiss(runId: "r")
        notices.update(runId: "r", passedWarn: true, passedAct: true, active: true)
        #expect(notices.notice(runId: "r") == nil)
        // Another run has its own; an ended run raises none.
        notices.update(runId: "s", passedWarn: true, passedAct: true, active: false)
        #expect(notices.notice(runId: "s") == nil)
        notices.update(runId: "t", passedWarn: true, passedAct: true, active: true)
        #expect(notices.notice(runId: "t") == .act)
        notices.dismiss(runId: "t")
        notices.update(runId: "t", passedWarn: true, passedAct: false, active: true)
        #expect(notices.notice(runId: "t") == nil)
        let marks = ContextMarks(warnAt: 70, actAt: 85)
        #expect(ContextMarkNotices.text(.warn, marks: marks).contains("70%"))
        #expect(ContextMarkNotices.text(.act, marks: marks).contains("85%"))
    }

    // MARK: Trend (ruling X4)

    @Test func trendWordsForZeroOneAndManyPoints() {
        func trend(_ events: [Event]) -> String {
            ContextTabText.trend(ContextSeries(events: events))
        }
        #expect(ContextTrend.of(ContextSeries(events: [])) == .none)
        #expect(trend([]) == "No main requests yet.")
        #expect(
            ContextTrend.of(ContextSeries(events: [Self.context(1, tokens: 10_000)])) == .single)
        #expect(trend([Self.context(1, tokens: 10_000)]) == "One main request so far.")
        let growing = [20_000, 40_000, 60_000].enumerated().map {
            Self.context($0.offset + 1, tokens: Int64($0.element))
        }
        #expect(
            ContextTrend.of(ContextSeries(events: growing))
                == .changes(tokens: 20_000, perTurn: false))
        #expect(trend(growing).hasPrefix("Grows about"))
        #expect(trend(growing).hasSuffix("a request."))
        let byTurn = [
            Self.context(1, tokens: 10_000, turn: 1), Self.context(2, tokens: 20_000, turn: 1),
            Self.context(3, tokens: 30_000, turn: 2), Self.context(4, tokens: 40_000, turn: 2),
        ]
        #expect(
            ContextTrend.of(ContextSeries(events: byTurn))
                == .changes(tokens: 20_000, perTurn: true))
        let flat = [Self.context(1, tokens: 50_000), Self.context(2, tokens: 50_500)]
        #expect(trend(flat) == "Holds steady.")
    }

    @Test func overheadChartWordsWithNoPoints() {
        let series = ContextSeries(events: [Self.context(1, tokens: 10_000)])
        #expect(series.overheadPoints.isEmpty)
        #expect(ContextTabText.overheadChartLabel(series) == ContextTabText.overheadChartEmpty)
    }

    // MARK: Export and the Advisor lane

    @Test func exportGivesTheDaemonsTextAndWritesOnlyThere() async throws {
        let fake = FakeAdvice()
        #expect(await ContextAdviceExport.records(runId: "r", client: fake) == .empty)
        await fake.setRecords("{\"a\":1}\n")
        let model = ContextSuggestionsModel(runId: "r", client: fake)
        #expect(await model.exportRecords() == .text("{\"a\":1}\n"))
        await fake.fail(true)
        #expect(await model.exportRecords() == .failed(ContextSuggestionText.exportFailed))
        #expect(
            await ContextAdviceExport.records(runId: "r", client: nil)
                == .failed(ContextSuggestionText.exportFailed))
        #expect(
            ContextAdviceExport.fileName(runId: "run_01H/../x")
                == "aviary-suggestions-run_01Hx.jsonl")
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-export-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try ContextAdviceExport.write("line\n", to: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == "line\n")
        // Review L2: mode 0600, as the CLI's export.
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o600)
    }

    @Test func advisorLaneWordsAndSymbols() {
        for result in AdviceResult.allCases {
            #expect(!AdvisorLane.word(result).isEmpty)
            #expect(!AdvisorLane.symbol(result).isEmpty)
        }
        #expect(
            Set(AdviceResult.allCases.map(AdvisorLane.symbol)).count == AdviceResult.allCases.count)
        #expect(AdvisorLane.label([.dismissed, .shown]) == "Advisor: Shown, Dismissed.")
        #expect(AdvisorLane.results(events: [Self.context(1, tokens: 1)]).isEmpty)
        let step = AdvisorStep(domain: .context, suggestionId: .passedWarnMark, result: .dismissed)
        var event = step.event(runId: Self.runId, at: EpochMicroseconds(1_000_000))
        event?.id = 7
        #expect(AdvisorLane.results(events: event.map { [$0] } ?? []) == [7: .dismissed])
    }
}
