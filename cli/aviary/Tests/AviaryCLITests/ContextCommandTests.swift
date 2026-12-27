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

/// The first "Run started" event of an older run that recorded a compaction size.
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

    @Test func theCompactionSizeIsTheFullMark() {
        let reading = ContextReading(events: [
            started(1, size: "100000", compactAt: 100_000), request(2, tokens: 80_000),
        ])
        #expect(reading.compactAt == 100_000)
        #expect(reading.fullMark == 100_000)
        #expect(reading.percent == 80)
    }

    @Test func aLifecycleEventNotFromTheHostIsIgnored() {
        let reading = ContextReading(events: [
            started(1, size: "100000", compactAt: 100_000, trust: .agent),
            request(2, tokens: 80_000),
        ])
        #expect(reading.compactAt == nil)
        #expect(reading.fullMark == 200_000)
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
        #expect(out.contains("Requests: 2, of which 1 main."))
        #expect(!out.contains("Marks:") && !out.contains("Compactions"))
        #expect(out.contains("Fixed overhead: about 400 tokens (40%)"))
        #expect(out.contains("Parts (estimated from bytes):"))
        #expect(out.contains("github"))
        #expect(!out.contains("\u{1B}"))
        let asked = world.daemon.eventsFake.withLock { $0.asked }
        #expect(asked.first?.kinds == [.context, .lifecycle])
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
            "compactAt", "fullMark", "percent", "partsEstimated", "parts", "fixedOverhead",
            "mcpServers", "sift",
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

    static let sift = RunSiftSummary(
        level: "smart", calls: 12, bytesIn: 900_000, bytesOut: 88_000, linesLeftOut: 1_160,
        topRules: [
            .init(rule: "pytest", bytesSaved: 500_000),
            .init(rule: "pip-install", bytesSaved: 200_000),
            .init(rule: "git-commit", bytesSaved: 112_000),
        ])

    @Test func theSiftLineIsOneLine() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock { $0.events["r1"] = events() }
        world.daemon.state.withLock {
            $0.finalState = .completed
            $0.sift = Self.sift
        }
        #expect(try await perform(["r1"], world: world) == 0)
        let lines = [
            "Output sifting (smart) left out 812.0 KB of 900.0 KB in 12 calls, as reported "
                + "from inside the VM.",
            "Saved most: pytest 500.0 KB, pip-install 200.0 KB, git-commit 112.0 KB",
        ]
        #expect(world.stdout.split(separator: "\n").map(String.init).suffix(2) == lines[...])
    }

    @Test func theJSONCarriesTheSiftFields() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock { $0.events["r1"] = events() }
        world.daemon.state.withLock {
            $0.finalState = .completed
            $0.sift = Self.sift
        }
        #expect(try await perform(["r1", "--json"], world: world) == 0)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(world.stdout.utf8)) as? [String: Any])
        let sift = try #require(object["sift"] as? [String: Any])
        #expect(
            Set(sift.keys)
                == ["level", "calls", "bytesIn", "bytesOut", "linesLeftOut", "topRules"])
        #expect(sift["bytesIn"] as? Int == 900_000)
    }

    @Test func aDaemonWithoutTheSiftPartPrintsNoLine() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock { $0.events["r1"] = events() }
        world.daemon.state.withLock { $0.finalState = .completed }
        #expect(try await perform(["r1"], world: world) == 0)
        #expect(!world.stdout.contains("Output sifting"))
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

@Suite(.serialized) struct ModelFlagTests {
    private func parsed(_ words: [String]) throws -> RunCommand {
        try #require(try AviaryCommand.parseAsRoot(["run"] + words) as? RunCommand)
    }

    @Test func autoIsRefusedAndPlainValuesPass() throws {
        let auto = try parsed(["--model", "auto"])
        #expect(
            auto.refusal()
                == "auto is no longer a model; leave the flag out to use the agent's default")
        #expect(try parsed(["--model", "opus", "--effort", "high"]).refusal() == nil)
        #expect(try parsed([]).refusal() == nil)
    }

    @Test func theRemovedContextFlagIsUnknown() {
        #expect(throws: (any Error).self) {
            try AviaryCommand.parseAsRoot(["run", "--context-size", "250000"])
        }
        #expect(!RunCommand.helpMessage().contains("--context-size"))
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

    @Test func aKeyIsSentAsOneValue() async throws {
        let world = try RunWorld()
        #expect(try await perform(["set", "r1", "run.vm.cpus", "4"], world: world) == 0)
        #expect(
            world.daemon.settings.withLock { $0.saved }
                == [SetProjectSettingRequest(runId: "r1", key: "run.vm.cpus", value: "4")])
        #expect(world.stdout.contains("Saved run.vm.cpus = 4"))
    }

    @Test func theDaemonsRefusalIsShownAsItIs() async throws {
        let world = try RunWorld()
        let text = "99 is not available in this version."
        world.daemon.settings.withLock {
            $0.saveError = AviaryError(.configInvalid, message: text)
        }
        let status = try await perform(["set", "r1", "run.vm.cpus", "99"], world: world)
        #expect(status == 78)
        #expect(world.stderr.contains(text))
        #expect(world.stdout.isEmpty)
    }

    @Test func unsetSendsNoValue() async throws {
        let world = try RunWorld()
        #expect(try await perform(["unset", "r1", "run.vm.cpus"], world: world) == 0)
        #expect(
            world.daemon.settings.withLock { $0.saved }
                == [SetProjectSettingRequest(runId: "r1", key: "run.vm.cpus")])
    }

    @Test func listShowsWhatEachKeyAccepts() async throws {
        let world = try RunWorld()
        world.daemon.settings.withLock {
            $0.rows["r1"] = [
                RunSettingRow(
                    key: "run.vm.cpus", value: "4", level: .default, savable: true,
                    limits: RunSettingLimits(minimum: 1, maximum: 16)),
                RunSettingRow(
                    key: "run.example", value: "notify", level: .default, savable: true,
                    limits: RunSettingLimits(
                        choices: ["notify", "pause"], unavailable: ["pause"])),
            ]
        }
        #expect(try await perform(["r1"], world: world) == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(lines.first?.contains("ACCEPTS") == true)
        #expect(
            lines.contains {
                $0.contains("run.vm.cpus") && $0.contains("1 to 16")
            })
        #expect(
            lines.contains {
                $0.contains("run.example")
                    && $0.contains("notify (pause: not in this version)")
                    && $0.hasSuffix("yes")
            })
        #expect(
            SettingsCommand.List.accepts(RunSettingLimits(minimum: 50, maximum: 95)) == "50 to 95")
        #expect(SettingsCommand.List.accepts(nil) == "-")
    }
}
