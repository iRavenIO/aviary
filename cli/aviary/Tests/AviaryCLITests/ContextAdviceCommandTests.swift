import ArgumentParser
import AviaryKit
import Foundation
import Testing

@testable import aviary

/// The run every test event belongs to; the fake daemon files events by the asked id.
private let adviceRun = RunID(generator: ULIDGenerator())

/// A `context` event as the gateway records it.
private func call(
    _ id: Int, tokens: Int64, kind: String? = nil, extra: [String: RecordJSON] = [:]
) -> Event {
    var attrs = extra
    attrs[TraceKeys.contextTokens] = .int(tokens)
    attrs[TraceKeys.contextWindow] = .int(1_000_000)
    if let kind { attrs[TraceKeys.requestClass] = .string(kind) }
    return Event(
        runId: adviceRun, id: id, ts: Int64(id), kind: .context, source: .hostGateway,
        trust: .host, summary: "call", status: .ok, attrs: .object(attrs))
}

/// The first "Run started" event, with the run's compaction size.
private func begun(_ id: Int, compactAt: Int64) -> Event {
    Event(
        runId: adviceRun, id: id, ts: Int64(id), kind: .lifecycle, source: .hostVM, trust: .host,
        summary: "Run started", status: .ok,
        attrs: .object([
            "state": .string("running"), "contextSize": .string(String(compactAt)),
            "compactAt": .int(compactAt),
        ]))
}

/// The sizes of a request whose tool results are 60% of it.
private let toolHeavy: [String: RecordJSON] = [
    TraceKeys.systemPromptBytes: .int(100), TraceKeys.toolDefsBytes: .int(100),
    TraceKeys.mcpToolDefsBytes: .int(0), TraceKeys.userTextBytes: .int(100),
    TraceKeys.agentTextBytes: .int(100), TraceKeys.toolCallsBytes: .int(0),
    TraceKeys.toolResultsBytes: .int(600), TraceKeys.remindersBytes: .int(0),
    TraceKeys.otherBytes: .int(0), TraceKeys.inputTokens: .int(1000),
    TraceKeys.cacheReadTokens: .int(5000), TraceKeys.cacheWriteTokens: .int(0),
]

/// A run that gives three suggestions: it compacts often (two compaction requests in the same
/// turn), its tool output fills the newest request, and it passed the warn mark.
private func busyRun() -> [Event] {
    [
        begun(1, compactAt: 100_000), call(2, tokens: 90_000),
        call(3, tokens: 90_000, kind: "compaction"), call(4, tokens: 30_000),
        call(5, tokens: 90_000, kind: "compaction"), call(6, tokens: 80_000, extra: toolHeavy),
    ]
}

/// The settings rows of a run: `auto.context` (nil: a row with no value) and the size range.
private func rows(level: String?) -> [RunSettingRow] {
    [
        RunSettingRow(key: "auto.context", value: level, level: .project),
        RunSettingRow(
            key: "run.context.size", value: "100000", level: .project,
            limits: RunSettingLimits(minimum: 100_000, maximum: 1_000_000, choices: ["auto"])),
    ]
}

@Suite(.serialized) struct ContextAdviceCommandTests {
    private func perform(_ words: [String], world: RunWorld) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["context"] + words) as? ContextUseCommand)
        return await command.perform(in: world.context, services: world.services())
    }

    private func world(level: String?, events: [Event] = busyRun()) throws -> RunWorld {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock { $0.events["r1"] = events }
        world.daemon.settings.withLock { $0.rows["r1"] = rows(level: level) }
        return world
    }

    private func json(_ world: RunWorld) throws -> [String: Any] {
        try #require(
            try JSONSerialization.jsonObject(with: Data(world.stdout.utf8)) as? [String: Any])
    }

    private func reported(_ world: RunWorld) -> [ReportAdviceStepRequest] {
        world.daemon.eventsFake.withLock { $0.reported }
    }

    @Test func offShowsOneLineAndReportsNothing() async throws {
        for level in ["off", nil, "someday"] {
            let world = try world(level: level)
            #expect(try await perform(["r1"], world: world) == 0)
            let lines = world.stdout.split(separator: "\n").filter { $0.contains("Suggestion") }
            #expect(lines.count == 1, "\(String(describing: level))")
            #expect(lines.first?.hasPrefix("Suggestions: off (auto.context is off).") == true)
            #expect(!world.stdout.contains("Measured:"))
            #expect(reported(world).isEmpty)
        }
    }

    @Test func offInJSONHasTheLevelAndNoSuggestions() async throws {
        let world = try world(level: "off")
        #expect(try await perform(["r1", "--json"], world: world) == 0)
        let object = try json(world)
        #expect(object["adviceLevel"] as? String == "off")
        #expect((object["suggestions"] as? [Any])?.isEmpty == true)
        #expect(reported(world).isEmpty)
    }

    @Test func settingsThatCannotBeReadHideTheSuggestions() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock { $0.events["r1"] = busyRun() }
        #expect(try await perform(["r1"], world: world) == 0)
        #expect(world.stdout.contains("Suggestions: not shown, the run's auto.context could not"))
        #expect(reported(world).isEmpty)

        let again = try RunWorld()
        again.daemon.eventsFake.withLock { $0.events["r1"] = busyRun() }
        #expect(try await perform(["r1", "--json"], world: again) == 0)
        #expect(try json(again)["adviceLevel"] is NSNull)
    }

    @Test func suggestShowsWhatWasMeasuredAndWhatIsProposed() async throws {
        let world = try world(level: "suggest")
        #expect(try await perform(["r1"], world: world) == 0)
        let out = world.stdout
        #expect(out.contains("Suggestions (auto.context is suggest; nothing changes by itself):"))
        #expect(out.contains("1. This run compacts often."))
        #expect(out.contains("Measured: 2 compactions, two of them within 0 turns"))
        #expect(
            out.contains(
                "200,000 tokens. To save it for the next runs: aviary settings set "
                    + "r1 context.size 200000"))
        #expect(out.contains("Tool output fills the context."))
        #expect(out.contains("Measured: tool results are 60% of the newest request."))
        #expect(out.contains("80% of the window is used."))
        #expect(out.contains("Proposed: compact now."))
        #expect(world.stderr.isEmpty)
    }

    @Test func eachShownSuggestionIsReportedOnce() async throws {
        let world = try world(level: "suggest")
        #expect(try await perform(["r1"], world: world) == 0)
        let steps = reported(world)
        #expect(steps.map(\.suggestionId) == [.compactsOften, .toolOutputFills, .passedWarnMark])
        #expect(steps.allSatisfy { $0.result == .shown && $0.domain == .context })
        #expect(steps.allSatisfy { $0.runId == "r1" })
    }

    @Test func applyIsReadAsSuggest() async throws {
        let world = try world(level: "apply")
        #expect(try await perform(["r1"], world: world) == 0)
        #expect(world.stdout.contains("Suggestions (auto.context is apply;"))
        #expect(reported(world).count == 3)
    }

    @Test func theSuggestionsAreThoseOfTheSharedRules() async throws {
        let world = try world(level: "suggest")
        #expect(try await perform(["r1", "--json"], world: world) == 0)
        let object = try json(world)
        #expect(object["adviceLevel"] as? String == "suggest")
        let entries = try #require(object["suggestions"] as? [[String: Any]])
        let shared = ContextAdvice.suggestions(
            events: busyRun(),
            settings: ContextAdviceSettings(
                size: "100000", compactAt: 100_000, level: .suggest,
                sizeRange: 100_000...1_000_000))
        #expect(entries.map { $0["id"] as? String } == shared.map(\.id.rawValue))
        for entry in entries {
            #expect(Set(entry.keys) == ["id", "signals", "action", "candidate"])
            let signals = try #require(entry["signals"] as? [[String: Any]])
            #expect(signals.allSatisfy { Set($0.keys) == ["name", "value"] })
        }
        let often = try #require(entries.first)
        #expect(often["action"] as? String == "setContextSize")
        #expect(often["candidate"] as? Int == 200_000)
        let signals = try #require(often["signals"] as? [[String: Any]])
        #expect(signals.first?["name"] as? String == "compactions")
        #expect(signals.first?["value"] as? Int == 2)
        #expect(entries[1]["action"] as? String == "compactNow")
        #expect(entries[1]["candidate"] is NSNull)
        #expect(object["compactions"] as? Int == ContextAdvice.compactionCount(events: busyRun()))
        #expect(reported(world).count == 3)
    }

    @Test func anEndedRunGetsTheWholeRunSuggestion() async throws {
        let events = [begun(1, compactAt: 1_000_000), call(2, tokens: 100_000)]
        let running = try world(level: "suggest", events: events)
        #expect(try await perform(["r1"], world: running) == 0)
        #expect(!running.stdout.contains("never comes near"))
        #expect(running.stdout.contains("Suggestions (auto.context is suggest): none."))

        let ended = try world(level: "suggest", events: events)
        ended.daemon.eventsFake.withLock { $0.runState = .completed }
        #expect(try await perform(["r1"], world: ended) == 0)
        #expect(ended.stdout.contains("This project never comes near its limit."))
        #expect(ended.stdout.contains("the peak was 100,000 tokens, 10% of the compaction size"))
        #expect(reported(ended).map(\.suggestionId) == [.neverNearLimit])
    }

    @Test func aFailingReportKeepsTheExitStatus() async throws {
        let world = try world(level: "suggest")
        world.daemon.eventsFake.withLock {
            $0.reportError = AviaryError(.invalidState, message: "not now")
        }
        #expect(try await perform(["r1"], world: world) == 0)
        #expect(world.stdout.contains("This run compacts often."))
        #expect(world.stderr.contains("did not record that 3 of 3 suggestions were shown"))
        #expect(reported(world).count == 3)
    }

    @Test func theCompactionCountIsTheSharedOne() {
        let sets: [[Event]] = [
            busyRun(),
            [
                call(1, tokens: 100_000), call(2, tokens: 40_000), call(3, tokens: 100_000),
                call(4, tokens: 1_000),
            ],
            [
                call(1, tokens: 10, kind: "compaction"), call(2, tokens: 100_000),
                call(3, tokens: 10_000),
            ],
        ]
        for events in sets {
            #expect(
                ContextReading(events: events).compactions
                    == ContextAdvice.compactionCount(events: events))
        }
    }
}

@Suite(.serialized) struct ContextExportTests {
    private let lines =
        #"{"runId":"r1","suggestionId":"compactsOften"}"# + "\n"
        + #"{"runId":"r1","suggestionId":"passedWarnMark"}"# + "\n"

    private func perform(_ words: [String], world: RunWorld) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["context"] + words) as? ContextUseCommand)
        return await command.perform(in: world.context, services: world.services())
    }

    private func world(records: String?) throws -> RunWorld {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.finalState = .running }
        if let records { world.daemon.eventsFake.withLock { $0.records["r1"] = records } }
        return world
    }

    @Test func aLineWithAControlCharacterIsRefusedWhole() async throws {
        for bad in ["\u{85}", "\u{9B}", "\u{2028}", "\u{2029}", "\u{1B}", "\r", "\t", "\u{7F}"] {
            let text = lines + #"{"runId":"r1","x":""# + bad + #""}"# + "\n"
            let world = try world(records: text)
            #expect(
                try await perform(["r1", "export"], world: world) == ExitStatus.failure,
                "\(bad.unicodeScalars.first!.value)")
            #expect(world.stdout.isEmpty)
            #expect(world.stderr.contains("hold a control character; nothing was exported"))
            let path = world.base + "/bad.jsonl"
            #expect(
                try await perform(["r1", "export", "-o", path], world: world) == ExitStatus.failure)
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test func anUnknownRunIsNotFoundBeforeTheRecordsAreAsked() async throws {
        let world = try world(records: "")
        world.daemon.state.withLock { $0.unknownRuns = ["r1"] }
        #expect(try await perform(["r1", "export"], world: world) == ExitStatus.usage)
        #expect(world.stderr.contains("No such run."))
        #expect(!world.stderr.contains("has no suggestion records"))
        #expect(world.daemon.eventsFake.withLock { $0.recordsAsked.isEmpty })
    }

    @Test func aFailedWriteLeavesAnEmptyFileAndSaysSo() throws {
        let world = try RunWorld()
        let path = world.base + "/half.jsonl"
        var calls = 0
        let result = ContextExport.write(Data(lines.utf8), to: path) { fd, base, count in
            calls += 1
            if calls == 1 { return Darwin.write(fd, base, min(count, 10)) }
            errno = EIO
            return -1
        }
        guard case .failure(let problem) = result else {
            Issue.record("the write did not fail")
            return
        }
        #expect(problem.text.contains("an empty file was left at the path"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)).isEmpty)
    }

    @Test func exportPrintsTheLinesAsTheDaemonGaveThem() async throws {
        let world = try world(records: lines)
        #expect(try await perform(["r1", "export"], world: world) == 0)
        #expect(world.stdout == lines)
        #expect(
            world.daemon.eventsFake.withLock { $0.recordsAsked }
                == [AdviceRecordsRequest(runId: "r1")])
        // Export reads no events and reports nothing.
        #expect(world.daemon.eventsFake.withLock { $0.asked.isEmpty && $0.reported.isEmpty })
    }

    @Test func exportToAFileWritesANewPrivateFile() async throws {
        let world = try world(records: lines)
        let path = world.base + "/records.jsonl"
        #expect(try await perform(["r1", "export", "-o", path], world: world) == 0)
        #expect(try String(contentsOfFile: path, encoding: .utf8) == lines)
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o600)
        #expect(world.stdout == "Saved 2 suggestion records to \(path)\n")
    }

    @Test func aRelativePathIsInTheCurrentFolder() async throws {
        let world = try world(records: lines)
        #expect(try await perform(["r1", "export", "--output", "out.jsonl"], world: world) == 0)
        #expect(try String(contentsOfFile: world.working + "/out.jsonl", encoding: .utf8) == lines)
    }

    @Test func anExistingFileIsNotReplaced() async throws {
        let world = try world(records: lines)
        let path = world.base + "/kept.jsonl"
        try "keep me".write(toFile: path, atomically: false, encoding: .utf8)
        #expect(
            try await perform(["r1", "export", "-o", path], world: world) == ExitStatus.failure)
        #expect(world.stderr.contains("it already exists; name a new file"))
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "keep me")

        let link = world.base + "/link.jsonl"
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: world.base + "/target.jsonl")
        #expect(
            try await perform(["r1", "export", "-o", link], world: world) == ExitStatus.failure)
        #expect(!FileManager.default.fileExists(atPath: world.base + "/target.jsonl"))
    }

    @Test func aRunWithoutRecordsPrintsNothing() async throws {
        let world = try world(records: "")
        #expect(try await perform(["r1", "export"], world: world) == 0)
        #expect(world.stdout.isEmpty)
        #expect(world.stderr.contains("run r1 has no suggestion records"))

        let file = try self.world(records: "")
        let path = file.base + "/empty.jsonl"
        #expect(try await perform(["r1", "export", "-o", path], world: file) == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)).isEmpty)
        #expect(file.stdout.contains("Saved 0 suggestion records"))
    }

    @Test func anUnknownRunShowsTheDaemonsAnswer() async throws {
        let world = try world(records: nil)
        #expect(try await perform(["r1", "export"], world: world) == ExitStatus.usage)
        #expect(world.stderr.contains("No such run."))
        #expect(world.stdout.isEmpty)
    }

    @Test func wrongCombinationsAreUsageErrors() async throws {
        let world = try world(records: lines)
        #expect(try await perform(["r1", "export", "--json"], world: world) == ExitStatus.usage)
        #expect(
            try await perform(["r1", "-o", world.base + "/x"], world: world) == ExitStatus.usage)
        #expect(world.daemon.eventsFake.withLock { $0.recordsAsked.isEmpty })
        #expect(!FileManager.default.fileExists(atPath: world.base + "/x"))
        #expect(throws: (any Error).self) {
            // `compact` and `clear` are actions since amendment C47; another word is not.
            try AviaryCommand.parseAsRoot(["context", "r1", "summarize"])
        }
    }
}
