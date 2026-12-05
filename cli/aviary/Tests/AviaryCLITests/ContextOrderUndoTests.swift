import ArgumentParser
import AviaryKit
import Foundation
import Testing

@testable import aviary

private let orderRun = RunID(generator: ULIDGenerator())

private func call(_ id: Int, tokens: Int64, kind: String? = nil, extra: [String: RecordJSON] = [:])
    -> Event
{
    var attrs = extra
    attrs[TraceKeys.contextTokens] = .int(tokens)
    attrs[TraceKeys.contextWindow] = .int(1_000_000)
    if let kind { attrs[TraceKeys.requestClass] = .string(kind) }
    return Event(
        runId: orderRun, id: id, ts: Int64(id), kind: .context, source: .hostGateway,
        trust: .host, summary: "call", status: .ok, attrs: .object(attrs))
}

private let heavy: [String: RecordJSON] = [
    TraceKeys.systemPromptBytes: .int(100), TraceKeys.toolDefsBytes: .int(100),
    TraceKeys.mcpToolDefsBytes: .int(0), TraceKeys.userTextBytes: .int(100),
    TraceKeys.agentTextBytes: .int(100), TraceKeys.toolCallsBytes: .int(0),
    TraceKeys.toolResultsBytes: .int(600), TraceKeys.remindersBytes: .int(0),
    TraceKeys.otherBytes: .int(0), TraceKeys.inputTokens: .int(1000),
    TraceKeys.cacheReadTokens: .int(5000), TraceKeys.cacheWriteTokens: .int(0),
]

private func started(_ id: Int, size: Int64 = 100_000) -> Event {
    Event(
        runId: orderRun, id: id, ts: Int64(id), kind: .lifecycle, source: .hostVM, trust: .host,
        summary: "Run started", status: .ok,
        attrs: .object([
            "state": .string("running"), "contextSize": .string(String(size)),
            "compactAt": .int(size),
        ]))
}

private func busy() -> [Event] {
    [
        started(1), call(2, tokens: 90_000), call(3, tokens: 90_000, kind: "compaction"),
        call(4, tokens: 30_000), call(5, tokens: 90_000, kind: "compaction"),
        call(6, tokens: 80_000, extra: heavy),
    ]
}

private func advisor(_ id: Int, _ suggestion: SuggestionID, _ result: AdviceResult) -> Event {
    var event = AdvisorStep(domain: .context, suggestionId: suggestion, result: result)
        .event(runId: orderRun, at: Int64(id))!
    event.id = id
    return event
}

@Suite(.serialized) struct ContextOrderUndoTests {
    private func world(events: [Event] = busy()) throws -> RunWorld {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock { $0.events["r1"] = events }
        world.daemon.settings.withLock {
            $0.rows["r1"] = [
                RunSettingRow(key: "auto.context", value: "suggest", level: .project)
            ]
        }
        return world
    }

    private func perform(_ words: [String], world: RunWorld) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["context"] + words) as? ContextUseCommand)
        return await command.perform(in: world.context, services: world.services())
    }

    private func ids(_ world: RunWorld) throws -> [String] {
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(world.stdout.utf8)) as? [String: Any])
        return (object["suggestions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    private func object(_ world: RunWorld) throws -> [String: Any] {
        try #require(
            try JSONSerialization.jsonObject(with: Data(world.stdout.utf8)) as? [String: Any])
    }

    @Test func rulesOrderWithoutAReply() async throws {
        let plain = try world()
        #expect(try await perform(["r1", "--json"], world: plain) == 0)
        let rules = try ids(plain)
        #expect(rules.count == 3)
        #expect(try object(plain)["orderedBy"] as? String == "rules")
        #expect(try object(plain)["orderFellBack"] as? Bool == false)
        #expect(!plain.stdout.contains("model on this Mac"))
    }

    @Test func replyOrdersAndIgnoresUnknownIds() async throws {
        let base = try world()
        #expect(try await perform(["r1", "--json"], world: base) == 0)
        let rules = try ids(base)
        let first = try #require(SuggestionID(rawValue: rules[2]))
        let absent = SuggestionID.allCases.first { !rules.contains($0.rawValue) }!
        let world = try world()
        world.daemon.eventsFake.withLock {
            $0.rankReply = RankAdviceReply(
                order: [absent, first], provider: .localModel, fellBack: false)
        }
        #expect(try await perform(["r1", "--json"], world: world) == 0)
        #expect(try ids(world) == [rules[2], rules[0], rules[1]])
        #expect(try object(world)["orderedBy"] as? String == "local-model")
        #expect(world.daemon.eventsFake.withLock { $0.rankAsked.count } == 1)

        let text = try self.world()
        text.daemon.eventsFake.withLock {
            $0.rankReply = RankAdviceReply(order: [first], provider: .localModel, fellBack: false)
        }
        #expect(try await perform(["r1"], world: text) == 0)
        #expect(text.stdout.contains("Ordered by the model on this Mac."))
    }

    @Test func fallBackLineAndKey() async throws {
        let world = try world()
        world.daemon.eventsFake.withLock {
            $0.rankReply = RankAdviceReply(order: [], provider: .localModel, fellBack: true)
        }
        #expect(try await perform(["r1"], world: world) == 0)
        #expect(
            world.stdout.contains(
                "The model on this Mac gave no order. This is the order of the rules."))
        let json = try self.world()
        json.daemon.eventsFake.withLock {
            $0.rankReply = RankAdviceReply(order: [], provider: .localModel, fellBack: true)
        }
        #expect(try await perform(["r1", "--json"], world: json) == 0)
        #expect(try object(json)["orderFellBack"] as? Bool == true)
    }

    /// Review M1: the daemon's act at the act mark is `applied` too, but it is not a size.
    @Test func theActAtTheActMarkIsNotAnAppliedSize() async throws {
        let events = busy() + [advisor(7, .passedActMark, .applied)]
        let world = try world(events: events)
        #expect(try await perform(["r1"], world: world) == 0)
        #expect(!world.stdout.contains("Aviary set the context size"))
        #expect(!world.stdout.contains("undo passedActMark"))
        let json = try self.world(events: events)
        #expect(try await perform(["r1", "--json"], world: json) == 0)
        #expect(try object(json)["applied"] as? [String] == [])
    }

    @Test func appliedLineAndKeys() async throws {
        let events = busy() + [advisor(7, .compactsOften, .applied)]
        let world = try world(events: events)
        #expect(try await perform(["r1"], world: world) == 0)
        #expect(
            world.stdout.contains(
                "Aviary set the context size of this run to 100,000 tokens, from the numbers of "
                    + "the last completed run. Undo: aviary context r1 undo compactsOften"))
        let json = try self.world(events: events)
        #expect(try await perform(["r1", "--json"], world: json) == 0)
        #expect(try object(json)["applied"] as? [String] == ["compactsOften"])
        #expect(try object(json)["undone"] as? [String] == [])

        let undone = try self.world(events: events + [advisor(8, .compactsOften, .undone)])
        #expect(try await perform(["r1", "--json"], world: undone) == 0)
        #expect(try object(undone)["applied"] as? [String] == [])
        #expect(try object(undone)["undone"] as? [String] == ["compactsOften"])
        let again = try self.world(events: events + [advisor(8, .compactsOften, .undone)])
        #expect(try await perform(["r1"], world: again) == 0)
        #expect(!again.stdout.contains("Aviary set the context size"))
    }

    @Test func undoSuccessAndTwice() async throws {
        let world = try world()
        world.daemon.eventsFake.withLock {
            $0.undoReplies = [UndoAdviceReply(undone: true), UndoAdviceReply(undone: false)]
        }
        #expect(try await perform(["r1", "undo", "compactsOften"], world: world) == 0)
        #expect(
            world.stdout.contains(
                "Undone. auto.context is now suggest for this project. This run keeps its size "
                    + "until it ends."))
        let asked = world.daemon.eventsFake.withLock { $0.undoAsked }
        #expect(
            asked == [
                UndoAdviceRequest(runId: "r1", suggestionId: .compactsOften, domain: .context)
            ])

        let second = try self.world()
        second.daemon.eventsFake.withLock { $0.undoReplies = [UndoAdviceReply(undone: false)] }
        #expect(try await perform(["r1", "undo", "compactsOften"], world: second) == 70)
        #expect(second.stdout.contains("Nothing to undo: this was undone before."))
    }

    @Test func unknownIdIsRefusedBeforeACall() async throws {
        let world = try world()
        #expect(try await perform(["r1", "undo", "nonsense"], world: world) == 64)
        #expect(world.stderr.contains("compactsOften"))
        #expect(world.daemon.eventsFake.withLock { $0.undoAsked.isEmpty })
    }

    @Test func daemonErrorIsCleaned() async throws {
        let world = try world()
        world.daemon.eventsFake.withLock {
            $0.undoError = AviaryError(.invalidState, message: "bad \u{1B}[31mred\u{7} state")
        }
        #expect(try await perform(["r1", "undo", "compactsOften"], world: world) != 0)
        #expect(!world.stderr.contains("\u{1B}"))
        #expect(!world.stderr.contains("\u{7}"))
        #expect(world.stderr.contains("bad"))
    }
}
