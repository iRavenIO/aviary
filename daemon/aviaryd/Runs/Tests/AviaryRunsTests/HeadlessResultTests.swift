import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The result forms and the bounded output.
@Suite struct HeadlessResultTests {
    private func claude(_ text: String) -> HeadlessReading {
        HeadlessResult.read(.claudeCodeJson, Data(text.utf8))
    }

    private func codex(_ lines: String...) -> HeadlessReading {
        HeadlessResult.read(.codexEvents, Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    private static let started = #"{"type":"thread.started","thread_id":"t"}"#
    private static let completed =
        #"{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":2}}"#
    private static func message(_ text: String) -> String {
        #"{"type":"item.completed","item":{"id":"item_1","type":"agent_message","text":"\#(text)"}}"#
    }

    // MARK: claude-code-json

    @Test func claudeGivesItsResult() {
        let reading = claude(
            """
            {"type":"result","subtype":"success","is_error":false,"num_turns":1,
             "result":"All done.\\nTwo files.","stop_reason":"end_turn","session_id":"s",
             "total_cost_usd":0.1,"usage":{"input_tokens":1},"permission_denials":[],
             "a_later_member":{"x":[null]}}
            """)
        #expect(
            reading
                == HeadlessReading(
                    lastMessage: "All done.\nTwo files.", isError: false, refusedToolCalls: 0))
    }

    @Test func claudeCountsRefusedToolCalls() {
        let reading = claude(
            """
            {"is_error":false,"subtype":"success","result":"I could not.",
             "permission_denials":[{"tool_name":"Bash","tool_input":{"command":"touch x"}},
                                   {"tool_name":"Write"}]}
            """)
        #expect(reading.refusedToolCalls == 2)
        #expect(!reading.isError)
    }

    @Test func claudeCallsAnErrorAnError() {
        let reading = claude(
            #"{"is_error":true,"result":"Invalid API key","permission_denials":[]}"#)
        #expect(reading.isError && reading.lastMessage == "Invalid API key")
    }

    // MARK: codex-events

    @Test func codexGivesItsLastMessage() {
        let reading = codex(
            Self.started, #"{"type":"turn.started"}"#, Self.message("first"),
            #"{"type":"item.completed","item":{"type":"command_execution","exit_code":1}}"#,
            Self.message("last"),
            #"{"type":"item.completed","item":{"type":"reasoning","text":"no"},"new":1}"#,
            Self.completed)
        #expect(reading == HeadlessReading(lastMessage: "last"))
    }

    @Test(arguments: [
        #"{"type":"error","message":"no"}"#,
        #"{"type":"turn.failed","error":{"message":"no"}}"#,
    ])
    func codexFailsOnlyWithoutAMessage(line: String) {
        #expect(codex(Self.started, line) == HeadlessReading(isError: true, errorText: "no"))
        #expect(
            codex(line, Self.message("then fine"))
                == HeadlessReading(lastMessage: "then fine"))
        #expect(
            codex(Self.message("before"), line) == HeadlessReading(lastMessage: "before"))
    }

    /// Without an agent message the last error that has a text says why the program failed.
    @Test func codexGivesTheTextOfItsLastError() {
        let first = #"{"type":"error","message":"trying again"}"#
        let last = #"{"type":"turn.failed","error":{"message":"the key is refused"}}"#
        #expect(
            codex(Self.started, first, last)
                == HeadlessReading(isError: true, errorText: "the key is refused"))
        #expect(codex(last, first).errorText == "trying again")
        // An error with no text, or one that is no text, does not hide an earlier one.
        for silent in [
            #"{"type":"turn.failed"}"#, #"{"type":"error","message":7}"#,
            #"{"type":"error","message":" \n"}"#, #"{"type":"turn.failed","error":"no object"}"#,
        ] {
            #expect(codex(silent) == HeadlessReading(isError: true))
            #expect(codex(first, silent).errorText == "trying again")
        }
        #expect(codex(first, Self.message("fine")) == HeadlessReading(lastMessage: "fine"))
    }

    /// Security negative test: the text is the program's, so it is bounded and cannot act on a
    /// terminal.
    @Test func codexErrorTextIsBoundedAndClean() throws {
        func text(_ message: String) throws -> String? {
            let line = try JSONSerialization.data(
                withJSONObject: ["type": "error", "message": message])
            return HeadlessResult.read(.codexEvents, line).errorText
        }
        #expect(try text("\u{1B}[2J\u{1B}]52;c;aGk=\u{07}key refused") == "key refused")
        let c1 = try #require(try text("key \u{9B}31mrefused"))
        #expect(!c1.unicodeScalars.contains { (0x7F...0x9F).contains($0.value) })
        for filler in ["a", "\u{E9}", "\u{1F600}", "\u{1B}[2Jx"] {
            let huge = try #require(
                try text("refused: " + String(repeating: filler, count: 1 << 18)))
            #expect(huge.hasPrefix("refused: "))
            #expect(huge.utf8.count <= RunResult.maxErrorTailBytes)
            #expect(!huge.contains("\u{FFFD}") && !huge.contains("\u{1B}"))
        }
    }

    @Test func codexSkipsALineItCannotRead() {
        let reading = codex("a warning", Self.message("fine"), "{\"type\":", "[1]", "")
        #expect(reading == HeadlessReading(lastMessage: "fine"))
    }

    // MARK: Hostile output

    /// Negative: no output is a fault of the run, and none stops the daemon.
    @Test(arguments: AgentForm.allCases)
    func anOutputThatDoesNotParseGivesNoMessage(form: AgentForm) {
        let deep = 200_000
        let samples: [Data] = [
            Data(), Data("plain text".utf8), Data("{".utf8), Data("[]".utf8), Data("null".utf8),
            Data("{\"result\":".utf8), Data([0xFF, 0xFE, 0x00, 0x7B]),
            Data(#"{"result":7,"is_error":"yes","permission_denials":"x"}"#.utf8),
            Data(#"{"type":"item.completed","item":"x"}"#.utf8),
            Data(#"{"type":"item.completed","item":{"type":"agent_message","text":7}}"#.utf8),
            Data((#"{"a":"# + String(repeating: "[", count: deep)).utf8),
            Data(
                (#"{"a":"# + String(repeating: "[", count: deep)
                    + String(repeating: "]", count: deep) + "}").utf8),
            Data(repeating: UInt8(ascii: "\n"), count: 100_000),
        ]
        for (index, sample) in samples.enumerated() {
            let reading = HeadlessResult.read(form.form, sample)
            #expect(reading.lastMessage == nil && !reading.isError, "sample \(index)")
        }
    }

    /// Negative: the run's end waits for the reader, and the program chooses the lines. The work is
    /// counted, not timed.
    @Test func brokenLinesAreReadOnlyUpToABound() {
        let limit = HeadlessOutput.outputLimit
        func filled(_ line: String) -> Data {
            Data(String(repeating: line + "\n", count: limit / (line.utf8.count + 1)).utf8)
        }
        for (line, most) in [
            ("{", 0), ("{}", 0), (#"{"type":"error""#, 0),
            (#"{"type":"error"]}"#, HeadlessResult.maxBadLines),
            (#"{"no":"type at all"}"#, HeadlessResult.maxBadLines),
        ] {
            var parsed = 0
            let reading = HeadlessResult.codexEvents(filled(line), parsed: &parsed)
            #expect(reading == HeadlessReading(), "\(line)")
            #expect(parsed == most, "\(line)")
        }
        // Fewer bad lines than that do not hide the message.
        var parsed = 0
        let bad = String(
            repeating: #"{"type":"error"]}"# + "\n", count: HeadlessResult.maxBadLines - 1)
        let output = Data((Self.message("fine") + "\n" + bad).utf8)
        #expect(HeadlessResult.codexEvents(output, parsed: &parsed).lastMessage == "fine")
        #expect(parsed == HeadlessResult.maxBadLines)
        // The shortest event counts.
        #expect(codex(#"{"type":"error"}"#).isError)
    }

    /// Security negative test: the end of the error output is untrusted, bounded and cleaned.
    @Test func theErrorTailIsBoundedAndClean() {
        func tail(_ text: String) -> String? { HeadlessResult.errorTail(Data(text.utf8)) }
        let most = RunResult.maxErrorTailBytes
        #expect(tail("") == nil && tail(" \n\u{1B}[2J") == nil)
        #expect(tail("key refused\n") == "key refused\n")
        #expect(tail("a\u{1B}]0;t\u{07}b\u{9B}\u{202E}\u{0}c\r\n") == "abc\n")
        // Cut at a line start, or, in one long line, at any character.
        let line = String(repeating: "x", count: 99) + "\n"
        let lines = tail("first\n" + String(repeating: line, count: 50))
        #expect(lines == String(repeating: line, count: 20))
        #expect(tail(String(repeating: "x", count: most) + "\n" + "y")?.hasSuffix("y") == true)
        #expect(
            tail("z\n" + String(repeating: "x", count: most)) == String(repeating: "x", count: most)
        )
        for sample in [
            Data(String(repeating: "\u{1F600}", count: most).utf8),
            Data(repeating: 0xFF, count: most * 2) + Data("end".utf8),
        ] {
            let text = HeadlessResult.errorTail(sample)
            #expect(text.map { $0.utf8.count <= most } == true)
            #expect(text?.unicodeScalars.contains("\u{FFFD}") == false)
        }
    }

    enum AgentForm: CaseIterable {
        case claude, codex
        var form: AgentDefinition.Launch.ResultForm {
            self == .claude ? .claudeCodeJson : .codexEvents
        }
    }

    @Test func anOutputAtTheBoundIsReadAndOneOverItIsNot() {
        let head = #"{"result":"ok","pad":""#
        let tail = #""}"#
        let limit = HeadlessOutput.outputLimit
        func output(_ size: Int) -> Data {
            Data((head + String(repeating: "x", count: size - head.count - tail.count) + tail).utf8)
        }
        #expect(HeadlessResult.read(.claudeCodeJson, output(limit)).lastMessage == "ok")
        #expect(HeadlessResult.read(.claudeCodeJson, output(limit + 1)) == HeadlessReading())
    }

    // MARK: The bounds

    @Test func theLastMessageIsCutOnACharacter() {
        let limit = RunResult.maxMessageBytes
        let exact = String(repeating: "a", count: limit)
        #expect(HeadlessResult.cut(exact) == exact)
        #expect(HeadlessResult.cut(exact + "b") == exact)
        // Three bytes each, and the limit is no multiple of three.
        let wide = HeadlessResult.cut(String(repeating: "日", count: limit))
        #expect(wide.utf8.count == limit / 3 * 3)
        #expect(!wide.contains("\u{FFFD}"))
        #expect(claude(#"{"result":"\#(exact)bb"}"#).lastMessage == exact)
    }

    @Test func theNewestBytesAreKeptAndTheRestIsCounted() {
        var kept = NewestBytes(limit: 5)
        var all: [UInt8] = []
        for size in [0, 3, 2, 1, 4, 5, 12, 1, 1, 3, 5, 6] {
            let more = (0..<size).map { UInt8((all.count + $0) % 251) }
            kept.append(more)
            all += more
            #expect(Array(kept.data) == all.suffix(5))
            #expect(kept.dropped == Int64(max(all.count - 5, 0)))
        }
    }

    /// Negative: a program that writes without end does not fill the daemon's memory, and its
    /// last message is still found.
    @Test func anEndlessOutputStaysBounded() {
        let output = HeadlessOutput()
        let chunk = [UInt8](repeating: UInt8(ascii: "x"), count: 64 << 10)
        for _ in 0..<100 {
            output.take(.data(chunk))
            output.take(.stderr(chunk))
        }
        let end = Array(("\n" + Self.message("the end") + "\n").utf8)
        output.take(.data(end))
        output.take(.exit(code: 0, signal: 0))
        let kept = output.taken()
        #expect(kept.output.count == HeadlessOutput.outputLimit)
        #expect(kept.error.count == HeadlessOutput.errorLimit)
        let written = 100 * chunk.count
        #expect(kept.droppedOutput == Int64(written + end.count - HeadlessOutput.outputLimit))
        #expect(kept.droppedError == Int64(written - HeadlessOutput.errorLimit))
        #expect(HeadlessResult.read(.codexEvents, kept.output).lastMessage == "the end")
    }

    // MARK: The Timeline

    @Test func theRowHoldsTheFirstLineWithoutControlCharacters() {
        func line(_ message: String?, error: Bool = false) -> String {
            HeadlessResult.summary(
                RunResult(endReason: .exited, lastMessage: message, isError: error))
        }
        #expect(line("\n  Fixed it.\nMore") == "Task result: Fixed it.")
        #expect(line("a\u{1B}[2J\u{202E}b\u{0}\tc") == "Task result: a[2Jb c")
        #expect(line("no key", error: true) == "Task ended with an error: no key")
        #expect(line(nil) == "Task ended with no message")
        #expect(line(" \n\u{1B}", error: true) == "Task ended with an error and no message")
        #expect(HeadlessResult.firstLine(String(repeating: "a", count: 9000))?.count == 200)
    }
}
