import AviaryKit
import Darwin
import Foundation
import Synchronization

/// The words of `--output`.
enum TaskOutput: String, CaseIterable {
    case text, patch, json
}

/// The task text of `--task`: the option's own value, or standard input for `-`.
enum TaskText {
    static func read(_ value: String, input: Int32) -> Result<String, UsageProblem> {
        guard value == "-" else { return .success(value) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while data.count <= RunPrompt.maxBytes {
            let count = Darwin.read(input, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else {
                return .failure(UsageProblem("the task could not be read from standard input"))
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[..<count])
        }
        guard data.count <= RunPrompt.maxBytes else {
            return .failure(
                UsageProblem(
                    "the task on standard input is longer than \(RunPrompt.maxBytes) bytes"))
        }
        guard let text = String(validating: data, as: UTF8.self) else {
            return .failure(UsageProblem("the task on standard input is not UTF-8 text"))
        }
        return .success(text)
    }

    struct UsageProblem: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }
}

/// `aviary <agent> run --task` after the run started: waits for its end, prints what it left and
/// gives the exit status.
struct TaskRun {
    let runId: String
    let output: TaskOutput
    let context: CLIContext
    let services: RunServices

    /// A run that reached its time limit exits as `timeout` does.
    static let timeLimitStatus: Int32 = 124
    /// Beside it, and free: 125 to 127 are what a shell and `env` say of a command.
    static let modelCallLimitStatus: Int32 = 123
    static let modelGatewayCeilingStatus: Int32 = 122
    /// How many questions in a row may fail before the daemon counts as gone.
    static let maxFailures = 5

    private var shownId: String { SafeText.clean(runId, keepNewlines: false) }

    func follow(_ first: DaemonConnection) async -> Int32 {
        let begin = services.clock()
        let signals = services.signals()
        let caught = Mutex<SessionSignal?>(nil)
        signals.start { signal in
            if signal != .windowChange { caught.withLock { $0 = $0 ?? signal } }
        }
        defer { signals.stop() }

        var connection = first
        defer { connection.close() }
        var failures = 0
        var paused = false
        var last: RunSummary?
        var reply: RunResultReply?
        while reply == nil {
            if let signal = caught.withLock({ $0 }) {
                return await stop(signal, connection: connection)
            }
            do {
                let asked = connection
                let run = try await DaemonCall.within(
                    services.stateTimeout, closing: connection
                ) { try await asked.getRun(runId) }
                last = run
                tellPause(run, was: &paused)
                if run.state.isEnded {
                    reply = try await DaemonCall.within(
                        services.stateTimeout, closing: connection
                    ) { try await asked.runResult(runId) }
                    break
                }
                failures = 0
            } catch {
                if let error = error as? AviaryError, error.code == .notFound {
                    context.result(.failure, SafeText.block(error.description, indent: "  "))
                    return RunExit.status(for: error)
                }
                failures += 1
                if failures >= Self.maxFailures {
                    context.printError(
                        RunText.prefix + "the Aviary daemon does not answer; run " + shownId
                            + " may still go on. See it with: aviary ps")
                    return RunExit.unavailable
                }
                // The run lives in the daemon, so a new connection finds it again.
                connection.close()
                // The person may have quit Aviary: a script does not open it again.
                var launcher = services.launcher
                launcher.mode = .retryOnly
                if case .success(let made) = await launcher.connect() {
                    connection = made
                }
            }
            await pause(caught)
        }
        guard let reply else { return ExitStatus.failure }
        // The run is over, so from here on a signal only ends this command, as by default.
        signals.stop()
        if let signal = caught.withLock({ $0 }) { return Self.status(of: signal) }
        let elapsed = RunText.duration(services.clock().timeIntervalSince(begin))
        let notes = RunSummary.boundedNotes(last?.notes ?? [])
        let written = await write(reply, notes: notes, connection: connection)
        tellEnd(reply, notes: notes)
        context.printNote(
            RunText.prefix + "run " + shownId + " " + Self.ending(reply.result) + " after "
                + elapsed)
        // A daemon that did not answer in time: 70, whatever the program's status.
        if written == .timedOut { return ExitStatus.failure }
        let status = Self.status(of: reply.result)
        return status == 0 && written != .whole ? ExitStatus.failure : status
    }

    /// One line when the run becomes paused, and one when it goes on. Nobody is at the run, so a
    /// silent wait would read as a slow task.
    private func tellPause(_ run: RunSummary, was paused: inout Bool) {
        let now = run.state == .paused
        guard now != paused, !run.state.isEnded else { return }
        paused = now
        guard now else {
            context.printNote(RunText.prefix + "run " + shownId + " goes on")
            return
        }
        context.printNote(
            RunText.prefix + "run " + shownId + " is paused"
                + (run.pauseReason.map { ": " + $0.words } ?? "")
                // Time the Mac sleeps does not count.
                + (run.pauseReason == .macSleep ? "." : ". Its time limit goes on counting."))
    }

    /// What the run's end left to say, before the last line: what was cut, the daemon's notes and
    /// the stored reason. Notes and reason can carry words of the guest, so they are cleaned.
    private func tellEnd(_ reply: RunResultReply, notes: [String]) {
        let result = reply.result
        if result.messageCut == true {
            context.printNote(
                RunText.prefix + "the last message was longer than "
                    + "\(RunResult.maxMessageBytes >> 10) KiB, so its end is missing")
        }
        if result.droppedOutputBytes > 0 {
            context.printNote(
                RunText.prefix + "the program wrote more than Aviary keeps: the first "
                    + "\(result.droppedOutputBytes) bytes of its output are missing")
        }
        if result.isUnknown == true {
            context.printNote(
                RunText.prefix
                    + (result.droppedOutputBytes > 0
                        ? "without them the result could not be read"
                        : "the result of the program was not stored")
                    + ", so it is not known whether the task succeeded")
        }
        for note in notes {
            context.printNote(RunText.prefix + SafeText.clean(note, keepNewlines: false))
        }
        if let reason = reply.failureReason, !notes.contains(where: { $0.contains(reason) }) {
            context.printNote(
                RunText.prefix + "reason: " + SafeText.clean(reason, keepNewlines: false))
        }
    }

    /// Waits `taskPoll` in short steps, so that Control-C is not kept waiting.
    private func pause(_ caught: borrowing Mutex<SessionSignal?>) async {
        let end = Date(timeIntervalSinceNow: services.taskPoll)
        while Date() < end, caught.withLock({ $0 }) == nil {
            let left = max(0, min(0.2, end.timeIntervalSinceNow))
            try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000))
        }
    }

    /// Control-C, and a request to end this process: nobody is left to read the result.
    private func stop(_ signal: SessionSignal, connection: DaemonConnection) async -> Int32 {
        do {
            _ = try await DaemonCall.within(RunCommand.saveWait, closing: connection) {
                try await connection.stopRun(runId)
            }
            context.printNote(RunText.prefix + "stopped run " + shownId)
        } catch {
            context.printError(
                RunText.prefix + "the stop of run " + shownId
                    + " was not confirmed; stop it with: aviary stop " + shownId)
        }
        return Self.status(of: signal)
    }

    private static func status(of signal: SessionSignal) -> Int32 {
        signal == .interrupt ? RunExit.stopped : 128 + signal.number
    }

    // MARK: The exit status

    static func status(of result: RunResult) -> Int32 {
        switch result.endReason {
        // Before the program's own status, which is then only the signal that stopped it.
        case .timeLimit: return timeLimitStatus
        case .modelCallLimit: return modelCallLimitStatus
        case .modelGatewayCeiling: return modelGatewayCeilingStatus
        case .stopped: return RunExit.stopped
        // Nobody chose this end: the caller may start the task again when the daemon is back.
        case .daemonStopped: return RunExit.unavailable
        // The same, unless the program left a status that says it failed. A status of 0 is not
        // enough: the daemon went away before the work of the run was kept.
        case .daemonRestarted where (result.exitStatus ?? 0) == 0: return RunExit.unavailable
        case .exited, .clientClosed, .daemonRestarted, .gatewayStopped, .failed, .interrupted:
            break
        }
        if let status = result.exitStatus, status != 0 { return RunCommand.status(of: status) }
        // A run that did not end with its program has failed, whatever it said.
        if result.endReason != .exited { return ExitStatus.failure }
        return result.isError || result.isUnknown == true ? 1 : 0
    }

    static func ending(_ result: RunResult) -> String {
        switch result.endReason {
        case .exited:
            result.isError
                ? "ended with an error"
                : result.isUnknown == true ? "ended with an unknown result" : "finished"
        case .timeLimit: "reached its time limit"
        case .modelCallLimit: "reached its limit of model calls"
        case .modelGatewayCeiling: "reached a ceiling of cost of the model gateway"
        case .stopped: "was stopped"
        case .daemonStopped: "was ended because the Aviary daemon stopped,"
        case .failed: "failed"
        case .daemonRestarted: "was interrupted because the Aviary daemon started again,"
        case .clientClosed, .gatewayStopped, .interrupted: "was interrupted"
        }
    }

    // MARK: What is printed

    /// How much of the result was printed.
    private enum Written { case whole, incomplete, timedOut }

    private func write(
        _ reply: RunResultReply, notes: [String], connection: DaemonConnection
    ) async -> Written {
        let message = reply.result.lastMessage
        if message == nil, let tail = reply.result.errorTail {
            context.printNote(RunText.prefix + "the program's error:")
            // Cleaned by the daemon too; the daemon is not trusted here.
            context.writeError(Self.lineEnded(SafeText.clean(tail)))
        }
        switch output {
        case .text:
            guard let message else {
                context.printNote(RunText.prefix + "the program left no message")
                return .whole
            }
            writeOutput(Self.lineEnded(message))
            return .whole
        case .patch:
            if let message { writeError(Self.lineEnded(message)) }
            let changes = await changes(connection)
            guard let rows = changes.rows, !changes.failed else {
                return changes.timedOut ? .timedOut : .incomplete
            }
            // Printed once, when every part is there: `git apply` at the other end of a pipe takes
            // half a patch for a whole one and does not see this command's status.
            var patch = ""
            for row in rows {
                var diff: FileDiffReply?
                if PatchWriter.needsDiff(row) {
                    let request = FileDiffRequest(runId: runId, path: row.change.path)
                    do {
                        diff = try await within(connection) {
                            try await connection.fileDiff(request)
                        }
                    } catch {
                        if tellTimeout(error) { return .timedOut }
                        context.printError(
                            RunText.prefix + "the diff of "
                                + SafeText.clean(row.displayPath, keepNewlines: false)
                                + " could not be read, so the patch is not complete and is not "
                                + "printed. See the changes with: aviary review " + shownId)
                        return .incomplete
                    }
                }
                patch += PatchWriter.part(row, diff: diff)
                guard patch.utf8.count <= services.maxPatchBytes else {
                    context.printError(
                        RunText.prefix + "the patch is larger than "
                            + "\(services.maxPatchBytes >> 20) MiB, so it is not printed. "
                            + "See the changes with: aviary review " + shownId)
                    return .incomplete
                }
            }
            if !patch.isEmpty { writeOutput(patch) }
            return .whole
        case .json:
            let changes = await changes(connection)
            guard let text = TaskReport(reply, changes: changes, notes: notes).text else {
                return .incomplete
            }
            context.print(text)
            return changes.timedOut ? .timedOut : changes.failed ? .incomplete : .whole
        }
    }

    private func within<T: Sendable>(
        _ connection: DaemonConnection, _ call: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await DaemonCall.within(services.changesTimeout, closing: connection, call)
    }

    /// True for a question the daemon did not answer in time, which is said with the way to read
    /// the changes later.
    private func tellTimeout(_ error: any Error) -> Bool {
        guard error as? AviaryError == DaemonCall.timedOut else { return false }
        context.printError(
            RunText.prefix + "the Aviary daemon did not answer in time, so the changes of run "
                + shownId + " are not all printed. They are kept. See them with: aviary review "
                + shownId)
        return true
    }

    /// The run's final change set. What is missing in it is said on the error output.
    private func changes(_ connection: DaemonConnection) async -> TaskChanges {
        do {
            let sets = try await within(connection) {
                try await connection.changeSets(runId: runId)
            }
            guard let summary = sets.last(where: { !$0.changeSet.isLive }) else {
                context.printError(
                    RunText.prefix + "run " + shownId + " has no list of its changed files. A "
                        + "run on a directly mounted folder never has one: its changes are "
                        + "already in the folder.")
                return TaskChanges(state: .unavailable)
            }
            var rows: [ChangeRow] = []
            var whole = !summary.changeSet.incomplete && summary.warning == nil
            var after: String?
            var stuck = false
            repeat {
                let request = ChangeSetRequest(
                    runId: runId, changeSetId: summary.changeSet.id, after: after)
                let page = try await within(connection) {
                    try await connection.changeSet(request)
                }
                rows += page.rows
                // A page that does not move on would never end.
                if page.nextAfter != nil, page.nextAfter == after {
                    whole = false
                    stuck = true
                    break
                }
                after = page.nextAfter
            } while after != nil
            if !whole {
                context.printError(
                    RunText.prefix + "the list of changed files is not complete. "
                        + SafeText.clean(
                            summary.warning ?? ChangeSetWarning.incomplete, keepNewlines: false))
            }
            return TaskChanges(
                state: whole ? .complete : .incomplete, rows: rows, failed: stuck)
        } catch {
            if tellTimeout(error) {
                return TaskChanges(state: .unavailable, failed: true, timedOut: true)
            }
            context.printError(RunText.prefix + "the changed files could not be read.")
            return TaskChanges(state: .unavailable, failed: true)
        }
    }

    /// The text of an untrusted run: filtered at a terminal, else the bytes as they are.
    private func writeOutput(_ text: String) {
        context.writeOutput(Self.shown(text, at: services.standard.output))
    }

    private func writeError(_ text: String) {
        context.writeError(Self.shown(text, at: services.standard.error))
    }

    static func shown(_ text: String, at descriptor: Int32) -> String {
        isatty(descriptor) == 1 ? SafeText.clean(text) : text
    }

    /// `text` with a line break at its end. By bytes: Swift reads CR LF as one character.
    static func lineEnded(_ text: String) -> String {
        text.utf8.last == 0x0A ? text : text + "\n"
    }
}

/// The changed files of a task's run. No list is not the same as no change.
struct TaskChanges {
    enum State: String, Encodable {
        case complete, incomplete, unavailable
    }
    var state: State
    /// Nil when the list is `unavailable`.
    var rows: [ChangeRow]?
    /// The list may be there, but could not be read.
    var failed = false
    /// The daemon did not answer in time.
    var timedOut = false

    /// The paths of the rows that can be applied, or of those that cannot.
    func paths(appliable: Bool) -> [String]? {
        rows?.filter { $0.change.flags.contains(.notAppliable) != appliable }.map(\.change.path)
    }
}

/// The object of `--output json`. A value that is not known is null.
struct TaskReport: Encodable {
    let reply: RunResultReply
    let changes: TaskChanges
    let notes: [String]

    init(_ reply: RunResultReply, changes: TaskChanges, notes: [String] = []) {
        self.reply = reply
        self.notes = notes
        self.changes = changes
    }

    private enum CodingKeys: String, CodingKey {
        case run, state, exitStatus, signal, endReason, isError, lastMessage, refusedToolCalls
        case errorTail, changes, changedPaths, notAppliablePaths
        case droppedOutputBytes, messageCut, failureReason, notes
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        let result = reply.result
        try values.encode(reply.runId, forKey: .run)
        try values.encode(reply.state, forKey: .state)
        try values.encode(result.exitStatus, forKey: .exitStatus)
        try values.encode(result.signal, forKey: .signal)
        try values.encode(result.endReason, forKey: .endReason)
        try values.encode(result.isUnknown == true ? nil : result.isError, forKey: .isError)
        try values.encode(result.lastMessage, forKey: .lastMessage)
        try values.encode(result.refusedToolCalls, forKey: .refusedToolCalls)
        try values.encode(result.errorTail, forKey: .errorTail)
        try values.encode(result.droppedOutputBytes, forKey: .droppedOutputBytes)
        try values.encode(result.messageCut ?? false, forKey: .messageCut)
        try values.encode(reply.failureReason, forKey: .failureReason)
        try values.encode(notes, forKey: .notes)
        try values.encode(changes.state, forKey: .changes)
        try values.encode(changes.paths(appliable: true), forKey: .changedPaths)
        try values.encode(changes.paths(appliable: false), forKey: .notAppliablePaths)
    }

    /// The object as text. The encoder escapes only the C0 characters; the others that could act
    /// on a terminal stand inside strings only, so they are escaped here too.
    var text: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return nil }
        var out = ""
        for scalar in String(decoding: data, as: UTF8.self).unicodeScalars {
            switch scalar.value {
            case 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069:
                out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
