import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Builders shared by the three event test files.
enum EventFixtures {
    static let runId = RunID(rawValue: "run_01HZX3K5M7N9P2Q4R6S8T0V2W4")!
    static let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-03 10:15:30 UTC in microseconds.
    static let base: EpochMicroseconds = 1_796_292_930_000_000

    static func event(
        _ id: Int, kind: EventKind = .net, summary: String? = nil, status: EventStatus = .ok,
        trust: Trust = .host, source: EventSource = .hostGateway,
        attrs: [String: RecordJSON]? = nil,
        at offsetSeconds: Int = 0
    ) -> Event {
        Event(
            runId: runId, id: id, ts: base + EpochMicroseconds(offsetSeconds) * 1_000_000,
            kind: kind, source: source, trust: trust, summary: summary ?? "event \(id)",
            status: status, attrs: attrs.map { .object($0) })
    }

    static func net(
        _ id: Int, host: String = "example.com", path: String = "/", status: Int64 = 200,
        method: String = "GET", visibility: String = "inspected"
    ) -> Event {
        event(
            id, kind: .net, summary: "\(method) \(host)\(path) · \(status) · 1.2 MB",
            attrs: [
                "protocol": .string("https"), "visibility": .string(visibility),
                "method": .string(method), "host": .string(host), "path": .string(path),
                "status": .int(status), "bytesUp": .int(512), "bytesDown": .int(1_258_291),
                "durationMs": .int(1250), "ruleId": .string("allow-all"),
            ])
    }
}

@Suite struct EventRowsTests {
    @Test func timeIsHoursMinutesSecondsInTheZone() {
        #expect(EventRows.time(EventFixtures.base, timeZone: EventFixtures.utc) == "10:15:30")
        let plus2 = TimeZone(secondsFromGMT: 7200)!
        #expect(EventRows.time(EventFixtures.base, timeZone: plus2) == "12:15:30")
        let midnight = TimeZone(secondsFromGMT: 3600 * 14)!
        #expect(EventRows.time(EventFixtures.base, timeZone: midnight) == "00:15:30")
    }

    @Test func badgeWords() {
        #expect(EventRows.badge(for: .dns) == (type: "NET", word: "DNS"))
        #expect(EventRows.badge(for: .lifecycle) == (type: "APPLY", word: "RUN"))
        #expect(EventRows.badge(for: .checkpoint) == (type: "APPLY", word: "CHECKPOINT"))
        #expect(EventRows.badge(for: .blocked).word == "BLOCKED")
        for kind in EventKind.allCases { #expect(!EventRows.badge(for: kind).word.isEmpty) }
    }

    @Test func trustMarks() {
        #expect(EventRows.trustMark(EventFixtures.event(1)) == .host)
        #expect(EventRows.trustMark(EventFixtures.event(1, trust: .guest)) == .guest)
        #expect(EventRows.trustMark(EventFixtures.event(1, trust: .guestRoot)) == .guestRoot)
        #expect(
            EventRows.trustMark(EventFixtures.event(1, trust: .agent, source: .hostGateway))
                == .agentSeenByHost)
        #expect(
            EventRows.trustMark(EventFixtures.event(1, trust: .agent, source: .agentHook))
                == .agent)
    }

    @Test func aStatusInWordsStandsWhole() {
        let row = EventRows.networkRow(
            EventFixtures.event(1, kind: .net, attrs: ["status": .string("completed")]))
        #expect(row.status == "completed")
    }

    @Test func guestTextIsPlainAndMarked() {
        let hostile = "a\u{202E}b\u{200B}c\nd"
        let safe = EventRows.safe(hostile, limit: 100)
        #expect(safe == "a<U+202E>b<U+200B>c<U+000A>d")
        #expect(
            EventRows.safe(String(repeating: "x", count: 300), limit: 10) == "xxxxxxxxxx\u{2026}")
        // Markup and link text is not changed into anything: it is only text.
        #expect(EventRows.safe("[a](http://x) <b>", limit: 50) == "[a](http://x) <b>")
    }

    @Test func networkRowReadsEveryColumn() {
        let row = EventRows.networkRow(
            EventFixtures.net(7, host: "registry.npmjs.org", path: "/express"),
            timeZone: EventFixtures.utc)
        #expect(row.id == 7)
        #expect(row.time == "10:15:30")
        #expect(row.proto == "https")
        #expect(row.visibility == "Inspected")
        #expect(row.method == "GET")
        #expect(row.host == "registry.npmjs.org")
        #expect(row.path == "/express")
        #expect(row.status == "200")
        #expect(row.sent == "512 B")
        #expect(row.received == "1.3 MB")
        #expect(row.duration == "1.2 s")
        #expect(row.rule == "allow-all")
        #expect(row.isInspected && !row.isBlocked && !row.isMetadataOnly && !row.isError)
    }

    @Test func missingFieldsShowEmpty() {
        let row = EventRows.networkRow(EventFixtures.event(1, kind: .net, attrs: [:]))
        #expect(row.host == "" && row.path == "" && row.status == "" && row.sent == "")
        #expect(row.received == "" && row.duration == "" && row.rule == "" && row.method == "")
        let none = EventRows.networkRow(EventFixtures.event(2, kind: .net))
        #expect(none.host == "" && !none.isBlocked)
    }

    @Test func dnsRowGetsTheDnsWord() {
        let row = EventRows.networkRow(
            EventFixtures.event(
                1, kind: .dns,
                attrs: ["host": .string("example.com"), "visibility": .string("metadata-only")]))
        #expect(row.proto == "DNS")
        #expect(row.isMetadataOnly && row.visibility == "Metadata only")
    }

    @Test func blockedRowKeepsItsReason() {
        let row = EventRows.networkRow(
            EventFixtures.event(
                3, kind: .blocked, status: .blocked,
                attrs: ["host": .string("evil.test"), "reason": .string("not on the allowlist")]))
        #expect(row.isBlocked && row.isError)
        #expect(row.reason == "not on the allowlist")
        #expect(!row.isInspected)
    }

    @Test func serverErrorStatusIsAnError() {
        #expect(EventRows.networkRow(EventFixtures.net(1, status: 503)).isError)
        #expect(!EventRows.networkRow(EventFixtures.net(1, status: 404 - 204)).isError)
    }

    @Test func timelineRowFlagsAndDetails() {
        let row = EventRows.timelineRow(
            EventFixtures.event(
                9, kind: .lifecycle, summary: "Run failed: boom", status: .error,
                source: .hostVM, attrs: ["code": .int(2), "nested": .object(["a": .bool(true)])]),
            timeZone: EventFixtures.utc)
        #expect(row.badgeWord == "RUN" && row.isError && !row.isRunning)
        #expect(row.summary == "Run failed: boom")
        let keys = row.details.map(\.key)
        #expect(keys.first == "id")
        #expect(keys.contains("attrs.code") && keys.contains("attrs.nested"))
        #expect(row.details.first { $0.key == "attrs.nested" }?.value == "{\"a\":true}")
        #expect(row.details.first { $0.key == "attrs.code" }?.value == "2")
    }

    @Test func durationText() {
        #expect(EventRows.durationText(milliseconds: 12) == "12 ms")
        #expect(EventRows.durationText(milliseconds: 1500) == "1.5 s")
        #expect(EventRows.durationText(milliseconds: 754_000) == "12 min 34 s")
    }

    /// A call reads as what it did; text that is no such call stays as it is.
    @Test func aToolCallSaysWhatItDoes() {
        func words(_ text: String) -> String { ToolCallText.words(text) }
        #expect(words("Bash {\"command\":\"npm test\"}") == "Bash: npm test")
        #expect(
            words("Bash {\"description\":\"Run it\", \"command\": \"echo \\\"a\\\"\\n ls\"}")
                == "Bash: echo \"a\" ls")
        #expect(words("Read {\"file_path\":\"/w/a.ts\"}") == "Read: /w/a.ts")
        // The summary is cut at a length: in a word, and inside an escape.
        #expect(words("Bash {\"command\":\"npm te") == "Bash: npm te\u{2026}")
        #expect(words("Bash {\"command\":\"caf\\u00") == "Bash: caf\u{2026}")
        for same in ["Bash", "Fix {this}", "TodoWrite {\"todos\":[]}", "", " {\"command\":\"x\"}"] {
            #expect(words(same) == same)
        }
        // A key named inside a text is no key.
        #expect(words("Echo {\"text\":\"{\\\"command\\\":\\\"rm\\\"}\"}").hasPrefix("Echo {"))
    }

    @Test func failedFlowIsAnErrorButNotBlocked() {
        let event = EventFixtures.event(
            1, kind: .net, summary: "https host:443 · timed out", status: .error,
            attrs: ["host": .string("host")])
        let row = EventRows.networkRow(event)
        #expect(row.isError && !row.isBlocked)
        #expect(EventRows.timelineRow(event).isError)
        #expect(EventRows.isBlocked(EventFixtures.event(2, kind: .blocked, status: .blocked)))
        #expect(!EventRows.isBlocked(event))
    }

    @Test func blockedRequestThatWasReadIsStillInspected() {
        let row = EventRows.networkRow(
            EventFixtures.event(
                1, kind: .blocked, status: .blocked,
                attrs: ["method": .string("POST"), "visibility": .string("inspected")]))
        #expect(row.isBlocked && row.isInspected)
    }

    /// The row of a task's result: its words are cleaned, and an error looks like one.
    @Test(arguments: [false, true]) func theResultOfATaskIsARow(error: Bool) {
        let event = Event(
            runId: RunID(generator: ULIDGenerator()), id: 9, ts: 1, kind: .system,
            source: .guestTerminal, trust: .agent, summary: "All done\u{1B}[2J",
            status: error ? .error : .ok,
            attrs: .object([
                "note": .string("task-result"), "reason": .string("exited"),
                "error": .bool(error),
            ]))
        let row = EventRows.timelineRow(event)
        #expect(row.summary.contains("All done") && !row.summary.contains("\u{1B}"))
        #expect(row.isError == error && !row.isRunning)
        #expect(row.badgeWord == EventRows.badge(for: .system).word)
    }
}
