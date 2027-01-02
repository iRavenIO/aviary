import AviaryImages
import AviaryKit
import AviaryWorkspace
import Foundation

// What a task's program said, read from its standard output. The
// output is untrusted: the readers are pure functions over at most `HeadlessOutput.outputLimit`
// bytes, they never throw, and an output they cannot read gives no message.

/// What a result form found in an output.
struct HeadlessReading: Sendable, Equatable {
    /// The program's last message, cut at `RunResult.maxMessageBytes`.
    var lastMessage: String?
    /// The program itself called the result an error.
    var isError = false
    /// `lastMessage` lost its end.
    var messageCut = false
    /// How many tool calls were refused; nil when the output does not say.
    var refusedToolCalls: Int?
    /// Why the program failed, in its own words, when it left no message. Cleaned and bounded as
    /// `RunResult.errorTail`; nil when the output does not say.
    var errorText: String?
    /// The output held a result. False: nothing can be said of it.
    var understood: Bool { lastMessage != nil || isError || refusedToolCalls != nil }
}

/// How a task ended, for its run's last move.
public struct RunTaskEnd: Sendable {
    var result: RunResult
    /// The trace gets a row with the last message's first line.
    var inTimeline: Bool
}

public enum HeadlessResult {
    /// The member of `runs.stats` that holds the result.
    static let member = "taskResult"

    // MARK: The result forms

    static func read(
        _ form: AgentDefinition.Launch.ResultForm, _ output: Data
    ) -> HeadlessReading {
        guard output.count <= HeadlessOutput.outputLimit else { return HeadlessReading() }
        return switch form {
        case .claudeCodeJson: claudeCodeJSON(output)
        case .codexEvents: codexEvents(output)
        }
    }

    /// `claude -p --output-format json`: one JSON object with `result`, `is_error` and
    /// `permission_denials`. Other members are left alone.
    static func claudeCodeJSON(_ output: Data) -> HeadlessReading {
        guard let object = object(output) else { return HeadlessReading() }
        let message = object["result"] as? String
        return HeadlessReading(
            lastMessage: message.map(cut), isError: object["is_error"] as? Bool ?? false,
            messageCut: message.map(isTooLong) ?? false,
            refusedToolCalls: (object["permission_denials"] as? [Any])?.count)
    }

    /// `codex exec --json`: one JSON object per line. The message is the text of the last
    /// `item.completed` whose item is an `agent_message`. Without one, an `error` or
    /// `turn.failed` line makes the result an error. The lines are read from the end, so the
    /// usual output needs only a few. These lines name no refused call, so the
    /// count is not known.
    ///
    /// The run's end waits for this, and the program chooses the lines. So a line too short for an
    /// event is passed over, and the reading ends after `maxBadLines` lines that are no event.
    static func codexEvents(_ output: Data) -> HeadlessReading {
        var parsed = 0
        return codexEvents(output, parsed: &parsed)
    }

    /// The most lines that look like an event and are none.
    static let maxBadLines = 1_000
    /// The bytes of `{"type":"error"}`, the shortest line that says something here.
    private static let shortestEvent = 16

    /// `parsed` counts the lines given to the JSON parser.
    static func codexEvents(_ output: Data, parsed: inout Int) -> HeadlessReading {
        let bytes = [UInt8](output)
        var failed = false
        var errorText: String?
        var bad = 0
        var end = bytes.count
        while end > 0, bad < maxBadLines {
            var start = end
            while start > 0, bytes[start - 1] != UInt8(ascii: "\n") { start -= 1 }
            defer { end = start - 1 }
            guard end - start >= shortestEvent, bytes[start] == UInt8(ascii: "{") else { continue }
            parsed += 1
            // A pool per line: a whole output of small lines holds no more than one.
            let message = autoreleasepool { () -> String? in
                guard let line = object(Data(bytes[start..<end])),
                    let type = line["type"] as? String
                else {
                    bad += 1
                    return nil
                }
                if type == "error" || type == "turn.failed" {
                    failed = true
                    // Read from the end, so the first text found is the last one written.
                    if errorText == nil { errorText = codexError(line).flatMap(Self.errorText) }
                }
                guard type == "item.completed", let item = line["item"] as? [String: Any],
                    item["type"] as? String == "agent_message"
                else { return nil }
                return item["text"] as? String
            }
            if let message {
                return HeadlessReading(
                    lastMessage: cut(message), messageCut: isTooLong(message))
            }
        }
        return HeadlessReading(isError: failed, errorText: errorText)
    }

    /// The text of an `error` line (`message`) or a `turn.failed` line (`error.message`).
    private static func codexError(_ line: [String: Any]) -> String? {
        line["message"] as? String ?? (line["error"] as? [String: Any])?["message"] as? String
    }

    /// One JSON object, or nil. `JSONSerialization` refuses a nesting over 512 levels.
    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func isTooLong(_ text: String) -> Bool {
        text.utf8.count > RunResult.maxMessageBytes
    }

    /// `text` cut at `RunResult.maxMessageBytes`, on a character's first byte.
    static func cut(_ text: String) -> String {
        let limit = RunResult.maxMessageBytes
        guard isTooLong(text) else { return text }
        var bytes = Array(text.utf8.prefix(limit + 1))
        // The byte after the cut must start a character; while it does not, the cut moves back.
        while let last = bytes.last, last & 0xC0 == 0x80 { bytes.removeLast() }
        if !bytes.isEmpty { bytes.removeLast() }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: The stored result

    /// The result of a run that ends as `finish`. `exit` is the program's own exit, kept also
    /// when a later step failed. `cause` is what ended the run when `finish` does not say it: a
    /// later step can turn the end into a failure. The output is read outside the caller's actor.
    static func make(
        _ output: HeadlessOutput?, _ headless: AgentDefinition.Launch.Headless?,
        _ finish: RunFinish, _ exit: (code: Int, signal: Int)?, cause: RunEndReason? = nil
    ) async -> RunResult {
        var result = RunResult(endReason: cause ?? reason(finish))
        if let exit {
            result.exitStatus = RunCoordinator.exitCode(exit.code, exit.signal)
            if exit.signal > 0 { result.signal = exit.signal }
        }
        guard let output, let headless else { return result }
        let kept = output.taken()
        let reading = await Task.detached(executorPreference: DiskWork.executor) {
            read(headless.result, kept.output)
        }.value
        result.lastMessage = reading.lastMessage
        result.isError = reading.isError
        result.refusedToolCalls = reading.refusedToolCalls
        result.droppedOutputBytes = kept.droppedOutput
        result.droppedErrorBytes = kept.droppedError
        if reading.messageCut { result.messageCut = true }
        // The part that is gone may have said that the program failed.
        if !reading.understood, kept.droppedOutput > 0 { result.isUnknown = true }
        if result.lastMessage == nil, let status = result.exitStatus, status != 0 {
            result.errorTail = reading.errorText ?? errorTail(kept.error)
        }
        return result
    }

    /// An error message of the program, cleaned and bounded as `errorTail`. It keeps the start,
    /// where a message says what went wrong.
    static func errorText(_ message: String) -> String? {
        errorTail(Data(message.utf8.prefix(RunResult.maxErrorTailBytes)))
    }

    /// The end of an error output, at most `RunResult.maxErrorTailBytes`, from the start of a line
    /// when it holds one, and without what could act on a terminal. Nil when nothing is left.
    static func errorTail(_ error: Data) -> String? {
        var bytes = Array(error.suffix(RunResult.maxErrorTailBytes))
        if bytes.count < error.count {
            let before = error[error.endIndex - bytes.count - 1]
            if before != 0x0A, let line = bytes.firstIndex(of: 0x0A), line + 1 < bytes.count {
                bytes.removeFirst(line + 1)
            }
        }
        // Bytes that are not UTF-8 go: their marker is longer than they are, and the text must
        // stay within its bound.
        var text = String.UnicodeScalarView()
        text.append(
            contentsOf: String(decoding: bytes, as: UTF8.self).unicodeScalars
                .filter { $0 != "\u{FFFD}" })
        let clean = MemoryText.clean(String(text))
        return clean.contains { !$0.isWhitespace } ? clean : nil
    }

    /// The member of `runs.stats` with the reason of an end.
    static let reasonMember = "endReason"

    /// The reason the row of any run keeps. `stoppedBy` is nil when the daemon ended the run for
    /// itself.
    static func reason(_ finish: RunFinish, limit: RunEndReason?, stoppedBy: EventActor?)
        -> RunEndReason
    {
        if let limit { return limit }
        let reason = reason(finish)
        return reason == .stopped && (stoppedBy == nil || stoppedBy == .macSystem)
            ? .daemonStopped : reason
    }

    /// The reason in the row of an ended run; nil for a run of an older version and for a reason
    /// that does not fit how it ended.
    public static func storedReason(_ run: Run) -> RunEndReason? {
        guard run.state.isEnded, case .object(let stats)? = run.stats,
            case .string(let text)? = stats[reasonMember],
            let reason = RunEndReason(rawValue: text),
            fits(reason, run.state)
        else { return nil }
        return reason
    }

    private static func reason(_ finish: RunFinish) -> RunEndReason {
        switch finish {
        case .completed: .exited
        case .failed: .failed
        case .interrupted(.stopped, _): .stopped
        case .interrupted(.clientClosed, _): .clientClosed
        case .interrupted(.daemonRestarted, _): .daemonRestarted
        case .interrupted(.gatewayStopped, _): .gatewayStopped
        case .interrupted(.timeLimit, _): .timeLimit
        case .interrupted(.modelCallLimit, _): .modelCallLimit
        case .interrupted(.modelGatewayCeiling, _): .modelGatewayCeiling
        }
    }

    static func record(_ result: RunResult) throws -> RecordJSON {
        try JSONDecoder().decode(RecordJSON.self, from: JSONEncoder().encode(result))
    }

    /// The answer of `runResult` from the run's row. A run that stored no result (a session, an
    /// older run, or a task the daemon lost) is answered with what the row says. The row's state is
    /// the truth: a stored end that does not fit it, which a daemon that died could leave, gives
    /// way to the end the row says.
    public static func reply(for run: Run) throws(AviaryError) -> RunResultReply {
        guard run.state.isEnded else {
            throw AviaryError(
                .invalidState, message: "The run \(run.id.rawValue) has not ended yet.")
        }
        let byRow = derived(run)
        var result = stored(run) ?? byRow
        if !fits(result.endReason, run.state) { result.endReason = byRow.endReason }
        return RunResultReply(
            runId: run.id.rawValue, state: run.state, result: result,
            failureReason: failureReason(run))
    }

    private static func failureReason(_ run: Run) -> String? {
        guard case .object(let stats)? = run.stats,
            case .string(let reason)? = stats["failureReason"]
        else { return nil }
        return reason
    }

    private static func fits(_ reason: RunEndReason, _ state: RunState) -> Bool {
        switch reason {
        case .exited: state == .completed
        case .failed: state == .failed
        // A step after the limit can fail; the run is then Failed, and the limit ended it.
        case .timeLimit, .modelCallLimit, .modelGatewayCeiling:
            state == .interrupted || state == .failed
        case .stopped, .daemonStopped, .clientClosed, .daemonRestarted, .gatewayStopped,
            .interrupted:
            state == .interrupted
        }
    }

    private static func stored(_ run: Run) -> RunResult? {
        guard case .object(let stats)? = run.stats, let value = stats[member],
            let data = try? JSONEncoder().encode(value)
        else { return nil }
        return try? JSONDecoder().decode(RunResult.self, from: data)
    }

    private static func derived(_ run: Run) -> RunResult {
        let reason: RunEndReason =
            switch run.state {
            case .completed: .exited
            case .failed, .interrupted:
                if RunTimeLimit.reached(run) != nil {
                    .timeLimit
                } else if RunModelCalls.reached(run) != nil {
                    .modelCallLimit
                } else if RunModelGateway.reached(run) != nil {
                    .modelGatewayCeiling
                } else if run.state == .failed {
                    .failed
                } else {
                    // Every end of a task by this daemon stores its result.
                    RunStartFacts.isTask(run) ? .daemonRestarted : .interrupted
                }
            default: .interrupted
            }
        // Every task that ran stores its result. A Completed one without it lost what its program
        // said, so its status alone must not read as a success.
        let lost = run.state == .completed && RunStartFacts.hasNobody(run)
        return RunResult(
            exitStatus: run.exitCode, endReason: reason, isUnknown: lost ? true : nil)
    }

    // MARK: The Timeline

    /// The trace's line: the last message's first line, without control and format characters,
    /// which could move or hide text where it is shown.
    static func summary(_ result: RunResult) -> String {
        guard let line = firstLine(result.lastMessage ?? "") else {
            return result.isError
                ? "Task ended with an error and no message" : "Task ended with no message"
        }
        return (result.isError ? "Task ended with an error: " : "Task result: ") + line
    }

    static func firstLine(_ text: String) -> String? {
        var line = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                let ends =
                    scalar == "\n" || scalar == "\r" || scalar.value == 0x2028
                    || scalar.value == 0x2029
                // White space before the first character is left out.
                if line.isEmpty { continue }
                if ends { break }
                line.append(" ")
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .privateUse, .surrogate, .unassigned: continue
            default: line.append(scalar)
            }
            if line.count >= Event.maxSummaryScalars { break }
        }
        return line.isEmpty ? nil : String(line)
    }
}
