import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

// Stage 2 of the context plan in the app: the MCP allowlist (amendment C46), the values of
// `run.context.atAct` and the daemon's act at the mark (amendment C47).

private let runId = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"

/// A row of `run.agent.mcp.allow` as the daemon sends it: a list key that is not set has no
/// value and an empty `values`; a set empty list has the value "".
private func mcpRow(run: [String]?, project: [String]? = nil) -> RunSettingRow {
    RunSettingRow(
        key: "run.agent.mcp.allow", value: run?.joined(separator: ", "), values: run ?? [],
        level: run == nil ? .default : .project, savable: true, projectValues: project)
}

private func atActRow(_ value: String = "notify") -> RunSettingRow {
    RunSettingRow(
        key: "run.context.atAct", value: value, level: .default, savable: true,
        limits: RunSettingLimits(choices: ["notify", "compact", "pause"]))
}

/// A daemon that answers `typeContextCommand` with a fixed reply or error.
private final class FakeCommandClient: ContextCommandClient, @unchecked Sendable {
    private let lock = NSLock()
    private let reply: TypeContextCommandReply
    private let error: Error?
    private var _requests: [TypeContextCommandRequest] = []

    init(reply: TypeContextCommandReply = TypeContextCommandReply(typed: true), error: Error? = nil)
    {
        self.reply = reply
        self.error = error
    }

    var requests: [TypeContextCommandRequest] { lock.withLock { _requests } }

    func typeContextCommand(_ request: TypeContextCommandRequest) async throws
        -> TypeContextCommandReply
    {
        try lock.withLock {
            _requests.append(request)
            if let error { throw error }
            return reply
        }
    }
}

private func advisorEvent(_ id: SuggestionID, _ result: AdviceResult) -> Event {
    var event = AdvisorStep(domain: .context, suggestionId: id, result: result)
        .event(runId: RunID(rawValue: runId)!, at: 1_000)!
    event.id = 7
    return event
}

@MainActor
@Suite struct ContextStage2Tests {
    private func model(_ rows: [RunSettingRow]) -> (RunSettingsModel, FakeRunSettingsClient) {
        let client = FakeRunSettingsClient(rows: rows)
        let model = RunSettingsModel(
            runId: runId, projectPath: "/Users/me/project", client: client, cpuRange: 1...10,
            memoryRange: 1...64)
        return (model, client)
    }

    // MARK: 1. The MCP allowlist

    @Test func theThreeStatesStayDistinct() {
        #expect(McpAllowState(nil) == .notSet)
        #expect(McpAllowState([]) == .noServer)
        #expect(McpAllowState(["github"]) == .servers(["github"]))
        #expect(McpAllowState(run: mcpRow(run: nil)) == .notSet)
        #expect(McpAllowState(run: mcpRow(run: [])) == .noServer)
        #expect(McpAllowState(run: mcpRow(run: ["a", "b"])) == .servers(["a", "b"]))
        #expect(McpAllowState.notSet.text == "All servers of the project")
        #expect(McpAllowState.noServer.text == "No MCP server")
        #expect(McpAllowState.servers(["a", "b"]).text == "a, b")
    }

    @Test func theRowIsAListInTheAgentGroup() async {
        let (model, _) = model([mcpRow(run: nil)])
        await model.load()
        let item = model.sections(choices: RunSettingChoices()).first?.items.first
        #expect(RunSettingGroup.of(.agentMcpAllow) == .agent)
        #expect(item?.title == "MCP servers")
        #expect(item?.value == "All servers of the project")
        #expect(item?.control == .list(.mcpServers))
        #expect(model.mcpAllowState == .notSet)
    }

    @Test func theRowShowsWhatTheNextStartGets() async {
        let (model, _) = model([mcpRow(run: ["github"], project: [])])
        await model.load()
        let item = model.sections(choices: RunSettingChoices()).first?.items.first
        #expect(item?.value == "github")
        #expect(item?.savedNext == "Saved for the next start: No MCP server")
        #expect(model.mcpAllowState == .noServer)
    }

    @Test func addingANameSavesTheList() async {
        let (model, client) = model([mcpRow(run: nil)])
        await model.load()
        await model.addEntry(.agentMcpAllow, " github ")
        #expect(client.saves.last?.key == "run.agent.mcp.allow")
        #expect(client.saves.last?.values == ["github"])
        #expect(model.mcpAllowState == .servers(["github"]))
        #expect(model.rowErrors[.agentMcpAllow] == nil)
    }

    @Test func aWrongNameIsRefusedBeforeTheCall() async {
        let (model, client) = model([mcpRow(run: nil)])
        await model.load()
        for bad in ["git hub", "a.b", String(repeating: "x", count: 65), "caf\u{E9}"] {
            await model.addEntry(.agentMcpAllow, bad)
            #expect(model.rowErrors[.agentMcpAllow]?.hasPrefix("This is not an MCP server") == true)
        }
        #expect(client.saves.isEmpty)
        await model.addEntry(.agentMcpAllow, String(repeating: "x", count: 64))
        #expect(client.saves.count == 1)
    }

    @Test func aListPastTheLimitIsRefused() async {
        let full = (1...ProjectSettingLimits.maxMcpServers).map { "s\($0)" }
        let (model, client) = model([mcpRow(run: nil, project: full)])
        await model.load()
        await model.addEntry(.agentMcpAllow, "one-more")
        #expect(model.rowErrors[.agentMcpAllow] == RunSettingsText.tooManyMcp)
        #expect(client.saves.isEmpty)
        #expect(RunSettingsModel.limit(of: .agentMcpAllow) == 32)
    }

    @Test func removingTheLastNameMeansNoServer() async {
        let (model, client) = model([mcpRow(run: ["github"], project: ["github"])])
        await model.load()
        await model.removeEntry(.agentMcpAllow, "github")
        #expect(client.saves.last?.values == [])
        #expect(model.mcpAllowState == .noServer)
    }

    @Test func allServersRemovesTheKeyAndNoServerSavesAnEmptyList() async {
        let (model, client) = model([mcpRow(run: nil, project: ["github"])])
        await model.load()
        await model.allowNoMcpServer()
        #expect(client.saves.last?.values == [])
        #expect(model.mcpAllowState == .noServer)
        await model.allowNoMcpServer()
        #expect(client.saves.count == 1)
        await model.allowAllMcpServers()
        #expect(client.saves.count == 2)
        #expect(client.saves.last?.values == nil)
        #expect(client.saves.last?.value == nil)
        #expect(model.mcpAllowState == .notSet)
        await model.allowAllMcpServers()
        #expect(client.saves.count == 2)
    }

    // MARK: 2. run.context.atAct

    @Test func atActOffersThreeValuesInWordsWithHelp() async {
        let (model, client) = model([atActRow("compact")])
        await model.load()
        let item = model.sections(choices: RunSettingChoices()).first?.items.first
        #expect(item?.value == "Compact")
        guard case .picker(let options, let selection)? = item?.control else {
            Issue.record("no picker")
            return
        }
        #expect(options.map(\.id) == ["notify", "compact", "pause"])
        #expect(options.map(\.title) == ["Notify", "Compact", "Pause"])
        #expect(selection == "compact")
        #expect(item?.help.count == 3)
        #expect(
            item?.help[1]
                == "Compact: Aviary types the agent's compact command when a turn ends past the "
                + "act mark, unless somebody typed.")
        #expect(
            item?.help[2]
                == "Pause: Aviary puts the run in standby at the mark; the first key wakes it.")
        await model.save(.contextAtAct, value: "pause")
        #expect(client.saves.last?.value == "pause")
    }

    // MARK: 3. The Context tab's settings part and its commands

    @Test func theContextPartShowsAtActInWordsAndTheAllowlist() async {
        let (model, _) = model([atActRow("pause"), mcpRow(run: [], project: ["github"])])
        await model.load()
        let items = model.contextItems()
        #expect(items.map(\.key) == [.contextAtAct, .agentMcpAllow])
        #expect(items[0].value == "Pause")
        #expect(items[0].help == AtActText.help)
        guard case .choice(let options, _) = items[0].control else {
            Issue.record("no choice")
            return
        }
        #expect(options.map(\.title) == ["Notify", "Compact", "Pause"])
        #expect(items[1].value == "No MCP server")
        #expect(items[1].control == .readOnly)
        #expect(items[1].savedNext == "Saved for the next start: github")
        #expect(items[1].note == ContextTabText.mcpEditNote)
    }

    @Test func theContextPartShowsNotSetAsAllServers() async {
        let (model, _) = model([mcpRow(run: nil)])
        await model.load()
        #expect(model.contextItems().first?.value == "All servers of the project")
        #expect(model.contextItems().first?.savedNext == nil)
    }

    @Test func aCommandGoesThroughTheDaemon() async {
        let client = FakeCommandClient()
        let sender = ContextCommandSender(runId: runId, client: client)
        let typed = await sender.send(.compact, shown: "/compact")
        #expect(typed)
        #expect(client.requests == [TypeContextCommandRequest(runId: runId, command: .compact)])
        #expect(sender.lastTyped == "/compact typed into the agent's terminal.")
        #expect(!sender.sending)
    }

    @Test func theDaemonsReasonShowsWhenNothingWasTyped() async {
        let client = FakeCommandClient(
            reply: TypeContextCommandReply(
                typed: false, reason: "Somebody typed since the turn ended."))
        let sender = ContextCommandSender(runId: runId, client: client)
        let typed = await sender.send(.clear, shown: "/clear")
        #expect(!typed)
        #expect(sender.lastTyped == "Nothing was typed: Somebody typed since the turn ended.")
        #expect(
            ContextCommandSender.line(TypeContextCommandReply(typed: false), shown: "/clear")
                == ContextCommandText.notTyped)
    }

    @Test func aRefusalOrNoDaemonShowsInWords() async {
        let refused = ContextCommandSender(
            runId: runId,
            client: FakeCommandClient(
                error: AviaryError(.configInvalid, message: "The run is not running.")))
        #expect(!(await refused.send(.compact, shown: "/compact")))
        #expect(refused.lastTyped == "The run is not running.")
        let gone = ContextCommandSender(
            runId: runId, client: FakeCommandClient(error: CocoaError(.fileNoSuchFile)))
        #expect(!(await gone.send(.compact, shown: "/compact")))
        #expect(gone.lastTyped == ContextCommandText.sendFailed)
    }

    // MARK: 4. The record's row of the daemon's act

    @Test func theActMarkRowFollowsTheResult() {
        let s = ContextSuggestion(id: .passedActMark, signals: [AdviceSignal(.actAt, 90)])
        #expect(
            ContextSuggestionText.measured(s, result: .applied)
                == "Aviary acted at the act mark (90%).")
        #expect(
            ContextSuggestionText.measured(s, result: .fellBack)
                == "Aviary did not act at the act mark (90%): somebody typed, or the turn was open."
        )
        #expect(
            ContextSuggestionText.row(s, result: .fellBack).measured
                == ContextSuggestionText.measured(s, result: .fellBack))
    }

    // MARK: 5. The trace

    @Test func theAdvisorRowOfAnActHasItsOwnText() {
        let applied = EventRows.timelineRow(advisorEvent(.passedActMark, .applied))
        #expect(applied.summary == "Aviary acted at the act mark.")
        let held = EventRows.timelineRow(advisorEvent(.passedActMark, .fellBack))
        #expect(
            held.summary
                == "Aviary did not act at the act mark: somebody typed, or the turn was open.")
        let other = advisorEvent(.passedWarnMark, .shown)
        #expect(EventRows.timelineRow(other).summary == other.summary)
        #expect(AdvisorLane.rowText(other) == nil)
    }
}
