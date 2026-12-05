import ArgumentParser
import AviaryKit
import Foundation
import Testing

@testable import aviary

/// The run every test event belongs to; the fake daemon files events by the asked id.
private let testRun = RunID(generator: ULIDGenerator())

/// A `context` event as the gateway records it.
private func request(
    _ id: Int, tokens: Int64?, window: Int64? = 200_000, kind: String? = nil,
    extra: [String: RecordJSON] = [:]
) -> Event {
    var attrs = extra
    if let tokens { attrs[TraceKeys.contextTokens] = .int(tokens) }
    if let window { attrs[TraceKeys.contextWindow] = .int(window) }
    if let kind { attrs[TraceKeys.requestClass] = .string(kind) }
    return Event(
        runId: testRun, id: id, ts: Int64(id), kind: .context, source: .hostGateway, trust: .host,
        summary: "call", status: .ok, attrs: .object(attrs))
}

/// The first "Run started" event of a run with a context size (amendment C45).
private func started(_ id: Int, size: String, compactAt: Int64?, trust: Trust = .host) -> Event {
    var attrs: [String: RecordJSON] = ["state": .string("running"), "contextSize": .string(size)]
    if let compactAt { attrs["compactAt"] = .int(compactAt) }
    return Event(
        runId: testRun, id: id, ts: Int64(id), kind: .lifecycle, source: .hostVM, trust: trust,
        summary: "Run started", status: .ok, attrs: .object(attrs))
}

/// The nine sizes of a request, with the input tokens.
private func sized(
    system: Int64, tools: Int64, mcp: Int64, user: Int64, other: Int64? = 0,
    input: Int64 = 1000
) -> [String: RecordJSON] {
    var attrs: [String: RecordJSON] = [
        TraceKeys.systemPromptBytes: .int(system), TraceKeys.toolDefsBytes: .int(tools),
        TraceKeys.mcpToolDefsBytes: .int(mcp), TraceKeys.userTextBytes: .int(user),
        TraceKeys.agentTextBytes: .int(0), TraceKeys.toolCallsBytes: .int(0),
        TraceKeys.toolResultsBytes: .int(0), TraceKeys.remindersBytes: .int(0),
        TraceKeys.inputTokens: .int(input - 100), TraceKeys.cacheReadTokens: .int(60),
        TraceKeys.cacheWriteTokens: .int(40),
    ]
    if let other { attrs[TraceKeys.otherBytes] = .int(other) }
    return attrs
}

@Suite struct ContextReadingTests {
    @Test func theNewestMainRequestIsShownAndOtherClassesAreNot() {
        let reading = ContextReading(events: [
            request(1, tokens: 40_000), request(2, tokens: 50_000, kind: "main"),
            request(3, tokens: 150_000, kind: "subagent"), request(4, tokens: 1, kind: "auxiliary"),
            request(5, tokens: 9, kind: "workflow"),
        ])
        #expect(reading.tokens == 50_000)
        #expect(reading.window == 200_000)
        #expect(reading.fullMark == 200_000)
        #expect(reading.percent == 25)
        #expect(reading.requests == 5)
        #expect(reading.mainRequests == 2)
    }

    @Test func aClassThatIsNotKnownCountsAsMain() {
        let reading = ContextReading(events: [
            request(1, tokens: 10_000), request(2, tokens: 20_000, kind: "Main "),
        ])
        #expect(reading.tokens == 20_000)
        #expect(reading.mainRequests == 2)
    }

    @Test func theEventOrderIsByIdNotByPosition() {
        let reading = ContextReading(events: [request(2, tokens: 7), request(1, tokens: 9)])
        #expect(reading.tokens == 7)
    }

    @Test func theMarksLookAtEveryClass() {
        let warn = ContextReading(events: [
            request(1, tokens: 20_000), request(2, tokens: 150_000, kind: "subagent"),
        ])
        #expect(warn.passedWarn && !warn.passedAct)
        let act = ContextReading(events: [
            request(1, tokens: 20_000), request(2, tokens: 190_000, kind: "auxiliary"),
        ])
        #expect(act.passedWarn && act.passedAct)
        let compaction = ContextReading(events: [
            request(1, tokens: 20_000), request(2, tokens: 180_000, kind: "compaction"),
        ])
        #expect(compaction.passedAct)
        let none = ContextReading(events: [request(1, tokens: 139_999)])
        #expect(!none.passedWarn && !none.passedAct)
        let exact = ContextReading(events: [request(1, tokens: 140_000)])
        #expect(exact.passedWarn)
    }

    @Test func theRunsMarksAreUsed() {
        let reading = ContextReading(
            events: [request(1, tokens: 120_000)], warnAt: 50, actAt: 60)
        #expect(reading.passedWarn && reading.passedAct)
        #expect(reading.warnAt == 50 && reading.actAt == 60)
    }

    @Test func theCompactionSizeIsTheFullMark() {
        let reading = ContextReading(events: [
            started(1, size: "100000", compactAt: 100_000), request(2, tokens: 80_000),
        ])
        #expect(reading.compactAt == 100_000)
        #expect(reading.contextSize == "100000")
        #expect(reading.fullMark == 100_000)
        #expect(reading.percent == 80)
        #expect(reading.passedWarn && !reading.passedAct)
    }

    @Test func aLifecycleEventNotFromTheHostIsIgnored() {
        let reading = ContextReading(events: [
            started(1, size: "100000", compactAt: 100_000, trust: .agent),
            request(2, tokens: 80_000),
        ])
        #expect(reading.compactAt == nil && reading.contextSize == nil)
        #expect(reading.fullMark == 200_000)
    }

    @Test func autoWithoutACompactionSizeUsesTheWindow() {
        let reading = ContextReading(events: [
            started(1, size: "auto", compactAt: nil), request(2, tokens: 50_000),
        ])
        #expect(reading.contextSize == "auto")
        #expect(reading.fullMark == 200_000)
    }

    @Test func compactionsAreCountedOnce() {
        let drop = ContextReading(events: [request(1, tokens: 100_000), request(2, tokens: 40_000)])
        #expect(drop.compactions == 1)
        let half = ContextReading(events: [request(1, tokens: 100_000), request(2, tokens: 50_000)])
        #expect(half.compactions == 0)
        let both = ContextReading(events: [
            request(1, tokens: 100_000), request(2, tokens: 90_000, kind: "compaction"),
            request(3, tokens: 30_000),
        ])
        #expect(both.compactions == 1)
        let two = ContextReading(events: [
            request(1, tokens: 10, kind: "compaction"), request(2, tokens: 10, kind: "compaction"),
        ])
        #expect(two.compactions == 2)
        let subagentBetween = ContextReading(events: [
            request(1, tokens: 100_000), request(2, tokens: 1_000, kind: "subagent"),
            request(3, tokens: 90_000),
        ])
        #expect(subagentBetween.compactions == 0)
        let twice = ContextReading(events: [
            request(1, tokens: 100_000), request(2, tokens: 10_000), request(3, tokens: 120_000),
            request(4, tokens: 5_000),
        ])
        #expect(twice.compactions == 2)
    }

    @Test func oldEventsWithoutSizesHaveNoParts() {
        let reading = ContextReading(events: [request(1, tokens: 1_000)])
        #expect(reading.parts.isEmpty)
        #expect(reading.fixedOverhead == nil)
        #expect(reading.mcpServers.isEmpty)
        #expect(reading.tokens == 1_000)
        let noKeys = ContextReading(events: [request(1, tokens: nil, window: nil)])
        #expect(noKeys.requests == 1)
        #expect(noKeys.tokens == nil && noKeys.fullMark == nil && noKeys.percent == nil)
        #expect(!noKeys.passedWarn)
    }

    @Test func eightSizesWithoutOtherStillSplit() {
        let reading = ContextReading(events: [
            request(
                1, tokens: 1_000, extra: sized(system: 1, tools: 1, mcp: 0, user: 2, other: nil))
        ])
        #expect(reading.parts.count == 8)
        #expect(!reading.parts.contains { $0.name == "other" })
    }

    @Test func aMissingOrNegativeSizeGivesNoParts() {
        var broken = sized(system: 1, tools: 1, mcp: 0, user: 2)
        broken[TraceKeys.userTextBytes] = nil
        #expect(ContextReading(events: [request(1, tokens: 5, extra: broken)]).parts.isEmpty)
        let negative = sized(system: -1, tools: 1, mcp: 0, user: 2)
        #expect(ContextReading(events: [request(1, tokens: 5, extra: negative)]).parts.isEmpty)
    }

    @Test func thePartsAreSharesOfTheInputTokens() throws {
        let reading = ContextReading(events: [
            request(1, tokens: 1_200, extra: sized(system: 200, tools: 100, mcp: 100, user: 600))
        ])
        #expect(reading.parts.count == 9)
        let system = try #require(reading.parts.first { $0.name == "systemPrompt" })
        #expect(system.bytes == 200 && system.percent == 20 && system.tokens == 200)
        let user = try #require(reading.parts.first { $0.name == "userText" })
        #expect(user.percent == 60 && user.tokens == 600)
        let fixed = try #require(reading.fixedOverhead)
        #expect(fixed.bytes == 400 && fixed.percent == 40 && fixed.tokens == 400)
    }

    @Test func zeroValuesGiveNoShareAndNoMark() {
        let empty = ContextReading(events: [request(1, tokens: 0, window: 0)])
        #expect(empty.tokens == 0 && empty.fullMark == nil && empty.percent == nil)
        #expect(!empty.passedWarn && !empty.passedAct)
        let zero = ContextReading(events: [request(1, tokens: 0, window: 100)])
        #expect(zero.percent == 0)
        let noBytes = ContextReading(events: [
            request(1, tokens: 10, extra: sized(system: 0, tools: 0, mcp: 0, user: 0))
        ])
        #expect(noBytes.parts.isEmpty)
        let noCompact = ContextReading(events: [
            started(1, size: "auto", compactAt: 0), request(2, tokens: 50, window: 100),
        ])
        #expect(noCompact.fullMark == 100 && noCompact.percent == 50)
        #expect(ContextReading(events: []).requests == 0)
        #expect(ContextReading.percent(Int64.max, of: 1) == Int.max)
    }

    @Test func theMCPServersOfTheNewestMainRequestAreShown() {
        var attrs = sized(system: 1, tools: 1, mcp: 300, user: 1)
        attrs[TraceKeys.mcpServers] = .array([
            .object(["server": .string("github"), "tools": .int(2), "bytes": .int(200)]),
            .object(["server": .string("other"), "tools": .int(1), "bytes": .int(100)]),
        ])
        let reading = ContextReading(events: [
            request(1, tokens: 10, extra: attrs), request(2, tokens: 5, kind: "subagent"),
        ])
        #expect(
            reading.mcpServers == [
                MCPServerUse(server: "github", tools: 2, bytes: 200),
                MCPServerUse(server: "other", tools: 1, bytes: 100),
            ])
    }
}

@Suite(.serialized) struct ContextCommandTests {
    private func perform(_ words: [String], world: RunWorld) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["context"] + words) as? ContextUseCommand)
        return await command.perform(in: world.context, services: world.services())
    }

    private func events() -> [Event] {
        var attrs = sized(system: 200, tools: 100, mcp: 100, user: 600)
        attrs[TraceKeys.mcpServers] = .array([
            .object(["server": .string("github"), "tools": .int(3), "bytes": .int(100)])
        ])
        attrs[TraceKeys.model] = .string("model-x\u{1B}[2J")
        return [
            started(1, size: "250000", compactAt: 250_000),
            request(2, tokens: 200_000, window: 1_000_000, kind: "subagent"),
            request(3, tokens: 100_000, window: 1_000_000, extra: attrs),
        ]
    }

    @Test func plainTextShowsTheNowPart() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock { $0.events["r1"] = events() }
        #expect(try await perform(["r1"], world: world) == 0)
        let out = world.stdout
        #expect(out.contains("Tokens: 100,000 of 250,000 (40%, the compaction size)"))
        // The subagent's 200,000 of 250,000 (80%) passes the warn mark, not the act mark.
        #expect(out.contains("warn at 70% (passed), act at 90% (not passed)"))
        #expect(out.contains("Compactions seen: 0"))
        #expect(out.contains("Fixed overhead: about 400 tokens (40%)"))
        #expect(out.contains("Parts (estimated from bytes):"))
        #expect(out.contains("github"))
        #expect(!out.contains("\u{1B}"))
        let asked = world.daemon.eventsFake.withLock { $0.asked }
        #expect(asked.first?.kinds == [.context, .lifecycle, .user, .advisor])
    }

    @Test func theRunsMarksComeFromItsSettings() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock { $0.events["r1"] = events() }
        world.daemon.settings.withLock {
            $0.rows["r1"] = [
                RunSettingRow(key: "run.context.warnAt", value: "85", level: .project),
                RunSettingRow(key: "run.context.actAt", value: "95", level: .project),
            ]
        }
        #expect(try await perform(["r1"], world: world) == 0)
        #expect(world.stdout.contains("warn at 85% (not passed), act at 95% (not passed)"))
    }

    @Test func manyPagesAreRead() async throws {
        let world = try RunWorld()
        let many = (1...1_200).map { request($0, tokens: Int64($0)) }
        world.daemon.eventsFake.withLock { $0.events["r1"] = many }
        #expect(try await perform(["r1", "--json"], world: world) == 0)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(world.stdout.utf8)) as? [String: Any])
        #expect(object["requests"] as? Int == 1_200)
        #expect(object["tokens"] as? Int == 1_200)
    }

    @Test func theJSONHasStableKeys() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock { $0.events["r1"] = events() }
        #expect(try await perform(["r1", "--json"], world: world) == 0)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(world.stdout.utf8)) as? [String: Any])
        let keys: Set<String> = [
            "runId", "hasContext", "requests", "mainRequests", "model", "tokens", "window",
            "compactAt", "contextSize", "fullMark", "percent", "warnAt", "actAt", "passedWarn",
            "passedAct", "compactions", "partsEstimated", "parts", "fixedOverhead", "mcpServers",
            "adviceLevel", "suggestions", "orderedBy", "orderFellBack", "applied", "undone",
        ]
        #expect(Set(object.keys) == keys)
        #expect(object["tokens"] as? Int == 100_000)
        #expect(object["fullMark"] as? Int == 250_000)
        #expect(object["percent"] as? Int == 40)
        #expect(object["partsEstimated"] as? Bool == true)
        let parts = try #require(object["parts"] as? [[String: Any]])
        #expect(Set(parts.first?.keys ?? [:].keys) == ["name", "bytes", "percent", "tokens"])
        let servers = try #require(object["mcpServers"] as? [[String: Any]])
        #expect(Set(servers.first?.keys ?? [:].keys) == ["server", "tools", "bytes"])
        #expect(!world.stdout.contains("\u{1B}"))

        // A run without context events has the same keys, with null where nothing is known.
        let empty = try RunWorld()
        empty.daemon.eventsFake.withLock { $0.events["r2"] = [] }
        #expect(try await perform(["r2", "--json"], world: empty) == 0)
        let none = try #require(
            try JSONSerialization.jsonObject(with: Data(empty.stdout.utf8)) as? [String: Any])
        #expect(Set(none.keys) == keys)
        #expect(none["hasContext"] as? Bool == false)
        #expect(none["tokens"] is NSNull)
    }

    @Test func aRunWithoutContextEventsSaysSo() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock {
            $0.events["r1"] = [started(1, size: "auto", compactAt: nil)]
        }
        #expect(try await perform(["r1"], world: world) == 0)
        #expect(world.stdout.contains("Run r1 has no context events"))
    }

    @Test func anUnknownRunShowsTheDaemonsAnswer() async throws {
        let world = try RunWorld()
        #expect(try await perform(["nope"], world: world) == ExitStatus.usage)
        #expect(world.stderr.contains("No such run."))
        #expect(world.stdout.isEmpty)
    }

    @Test func aDaemonThatIsNotThereExits75() async throws {
        let world = try RunWorld()
        let command = try #require(
            try AviaryCommand.parseAsRoot(["context", "r1"]) as? ContextUseCommand)
        let status = await command.perform(
            in: world.context, services: world.services(world.launcher(reachable: false)))
        #expect(status == RunExit.unavailable)
    }
}

@Suite(.serialized) struct ContextSizeFlagTests {
    private func parsed(_ words: [String]) throws -> RunCommand {
        try #require(try AviaryCommand.parseAsRoot(["run"] + words) as? RunCommand)
    }

    @Test func goodValuesPassAndReachTheRequest() throws {
        let world = try RunWorld()
        for value in ["auto", "100000", "250000", "1000000"] {
            let run = try parsed(["--context-size", value])
            #expect(run.refusal() == nil, "\(value)")
            #expect(
                run.makeRequest(context: world.context, services: world.services()).contextSize
                    == value)
        }
        let plain = try parsed([])
        #expect(
            plain.makeRequest(context: world.context, services: world.services()).contextSize == nil
        )
    }

    @Test func badValuesAreRefusedBeforeTheDaemon() throws {
        let bad = [
            "99999", "1000001", "1e6", "-5", "", " 200000", "200000 ", "200 000", "Auto",
            "0200000", "２００００0", "99999999999999999999999",
        ]
        for value in bad {
            // `--context-size=` with nothing after it is the parser's own usage error, so the
            // empty value is given as its own word.
            let words = value.isEmpty ? ["--context-size", ""] : ["--context-size=\(value)"]
            let run = try parsed(words)
            let refusal = try #require(run.refusal(), "\(value)")
            #expect(refusal.hasPrefix("--context-size must be auto or a whole number of tokens"))
            #expect(refusal.contains("100000 to 1000000"))
        }
    }

    @Test func theFlagHasNoShortForm() throws {
        let help = RunCommand.helpMessage()
        #expect(help.contains("--context-size <auto|tokens>"))
        #expect(!help.contains("-C, --context-size"))
    }

    @Test func aRefusedSizeNeverReachesTheDaemon() async throws {
        let world = try RunWorld()
        let status = try await world.run(["run", "--context-size", "99999", "--"])
        #expect(status == ExitStatus.usage)
        #expect(world.stderr.contains("--context-size must be"))
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func theDaemonsRefusalIsShownAsItIs() async throws {
        let world = try RunWorld()
        let text = "claude-code takes a context size from 100000 to 400000 tokens."
        world.daemon.state.withLock { $0.startError = AviaryError(.configInvalid, message: text) }
        let status = try await world.run(["run", "-i", "--context-size", "900000", "--"])
        #expect(status == 78)
        #expect(world.stderr.contains(text))
        #expect(world.daemon.state.withLock { $0.requests.last?.contextSize } == "900000")
    }
}

@Suite(.serialized) struct ContextSettingsTests {
    private func perform(_ words: [String], world: RunWorld) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["settings"] + words)
        let services = world.services()
        switch command {
        case let list as SettingsCommand.List:
            return await list.perform(in: world.context, services: services)
        case let set as SettingsCommand.Set:
            return await set.perform(in: world.context, services: services)
        case let unset as SettingsCommand.Unset:
            return await unset.perform(in: world.context, services: services)
        default:
            Issue.record("not a settings command")
            return -1
        }
    }

    @Test func eachContextKeyIsSentAsOneValue() async throws {
        let cases: [(words: [String], key: String, value: String)] = [
            (["context.size", "250000"], "run.context.size", "250000"),
            (["run.context.size", "auto"], "run.context.size", "auto"),
            (["context.warnAt", "60"], "run.context.warnAt", "60"),
            (["context.actAt", "95"], "run.context.actAt", "95"),
            (["context.atAct", "notify"], "run.context.atAct", "notify"),
            (["auto.context", "suggest"], "auto.context", "suggest"),
            (["auto.memory", "off"], "auto.memory", "off"),
            (["auto.model", "suggest"], "auto.model", "suggest"),
            (["auto.provider", "rules"], "auto.provider", "rules"),
        ]
        for item in cases {
            let world = try RunWorld()
            #expect(try await perform(["set", "r1"] + item.words, world: world) == 0)
            #expect(
                world.daemon.settings.withLock { $0.saved }
                    == [SetProjectSettingRequest(runId: "r1", key: item.key, value: item.value)])
            #expect(world.stdout.contains("Saved \(item.key) = \(item.value)"))
        }
    }

    @Test func theDaemonsRefusalOfAValueNotBuiltIsShownAsItIs() async throws {
        for (key, value) in [
            ("auto.context", "apply"), ("context.atAct", "compact"), ("context.atAct", "pause"),
            ("auto.provider", "local-model"), ("context.size", "99999"),
        ] {
            let world = try RunWorld()
            let text = "\(value) is not available in this version."
            world.daemon.settings.withLock {
                $0.saveError = AviaryError(.configInvalid, message: text)
            }
            let status = try await perform(["set", "r1", key, value], world: world)
            #expect(status == 78)
            #expect(world.stderr.contains(text))
            #expect(world.stdout.isEmpty)
        }
    }

    @Test func unsetOfAContextKeySendsNoValue() async throws {
        let world = try RunWorld()
        #expect(try await perform(["unset", "r1", "auto.context"], world: world) == 0)
        #expect(
            world.daemon.settings.withLock { $0.saved }
                == [SetProjectSettingRequest(runId: "r1", key: "auto.context")])
    }

    @Test func listShowsWhatEachKeyAccepts() async throws {
        let world = try RunWorld()
        world.daemon.settings.withLock {
            $0.rows["r1"] = [
                RunSettingRow(
                    key: "run.context.size", value: "auto", level: .default, savable: true,
                    limits: RunSettingLimits(
                        minimum: 100_000, maximum: 1_000_000, choices: ["auto"])),
                RunSettingRow(
                    key: "run.context.atAct", value: "notify", level: .default, savable: true,
                    limits: RunSettingLimits(
                        choices: ["notify", "compact", "pause"], unavailable: ["compact", "pause"])),
                RunSettingRow(key: "run.vm.cpus", value: "4", level: .project, savable: true),
            ]
        }
        #expect(try await perform(["r1"], world: world) == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(lines.first?.contains("ACCEPTS") == true)
        #expect(
            lines.contains {
                $0.contains("run.context.size") && $0.contains("auto, 100000 to 1000000")
            })
        #expect(
            lines.contains {
                $0.contains("run.context.atAct")
                    && $0.contains("notify (compact, pause: not in this version)")
                    && $0.hasSuffix("yes")
            })
        #expect(
            SettingsCommand.List.accepts(RunSettingLimits(minimum: 50, maximum: 95)) == "50 to 95")
        #expect(SettingsCommand.List.accepts(nil) == "-")
    }
}
