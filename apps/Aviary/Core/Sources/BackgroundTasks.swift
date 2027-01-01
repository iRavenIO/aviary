import AviaryKit
import Foundation

/// The tools that start, read and stop a background task, one table each, easy to extend for
/// another agent.
///
/// The names below are those of the Claude Code agent. Its shell tool `Bash`
/// takes `{"command": ..., "run_in_background": true}`; the result of such a call says
/// "Command running in background with ID: <id>" (newer versions add "Output is being written
/// to: <path>"). `BashOutput` (`bash_id`) and `TaskOutput` (`task_id`) read the output;
/// `KillShell` (`shell_id`), `KillBash` and `TaskStop` stop the task. No other agent's input
/// says it runs in the background, so no other agent is listed. A subagent in the background gets
/// its result at once, which says "Async agent launched successfully" and "agentId: <id>".
public enum BackgroundTools {
    /// The shell tools whose input can ask to run in the background, with the key of the command.
    public static let shellTools: [String: String] = ["Bash": "command"]
    /// The tools that start a subagent, with the key of its task. One in the background is a task too.
    public static let agentTools: [String: String] = ["Agent": "prompt", "Task": "prompt"]
    /// The key of a tool's input that asks to run in the background.
    public static let backgroundKey = "run_in_background"
    /// The tools that read the output of a background task.
    public static let readTools: Set<String> = ["BashOutput", "TaskOutput"]
    /// The tools that stop a background task.
    public static let stopTools: Set<String> = ["KillShell", "KillBash", "TaskStop"]
    /// The keys of a read or stop tool's input that name the task.
    public static let idKeys = ["bash_id", "shell_id", "task_id"]
    /// The words of a start result that come before the task's id.
    public static let launchMarker = "running in background with ID:"
    /// The words of a subagent's result that say it was only started, and those before its id.
    public static let agentLaunched = "Async agent launched"
    public static let agentIdMarker = "agentId:"
    public static let agentOutputMarker = "output_file:"
    /// The words of a start result that come before the file the output goes to.
    public static let outputMarker = "Output is being written to:"
}

/// What the run's data says of a background task. `unknown` when it cannot tell.
public enum BackgroundTaskState: String, Sendable, Equatable, CaseIterable {
    case running, ended, failed, stopped, unknown

    public var word: String {
        switch self {
        case .running: "Running"
        case .ended: "Ended"
        case .failed: "Failed"
        case .stopped: "Stopped"
        case .unknown: "Not known"
        }
    }
}

/// What a line of a task's log is.
public enum BackgroundLogKind: String, Sendable, Equatable {
    case start, read, stop

    public var heading: String {
        switch self {
        case .start: "Start"
        case .read: "Output read"
        case .stop: "Stop"
        }
    }
}

/// One part of a task's log: the result of the call that started, read or stopped it.
public struct BackgroundLogEntry: Identifiable, Equatable, Sendable {
    /// The id of the event the text comes from (the result, or the call when no result came).
    public let id: Int
    public let ts: EpochMicroseconds
    public let kind: BackgroundLogKind
    /// Guarded text: control characters made visible, cut at the log's limit.
    public let text: String
    public let isError: Bool
    /// The text is the event's one-line summary; the whole text is in a blob not loaded.
    public let isPartial: Bool
}

/// A file the command names.
public struct BackgroundFile: Identifiable, Equatable, Sendable {
    public var id: String { path }
    /// The path as the command writes it, guarded.
    public let path: String
    /// The file's content when the run's data holds it whole, guarded.
    public let content: String?
    /// Why there is no content.
    public let note: String?
}

/// A tool call of the run that asked to run in the background.
public struct RunBackgroundTask: Identifiable, Equatable, Sendable {
    /// The id of the call event.
    public let id: Int
    public let tool: String
    /// The id the start result gives the task, when it gives one.
    public let shellId: String?
    /// The whole command as far as the data holds it, guarded; empty when not recorded.
    public let command: String
    /// The command comes from a cut input, so its end may be missing.
    public let commandIsCut: Bool
    /// The command's first line, in one line.
    public let title: String
    public let ts: EpochMicroseconds
    /// When the task ended; nil while it runs and when the data does not say.
    public let endTs: EpochMicroseconds?
    public let state: BackgroundTaskState
    public let log: [BackgroundLogEntry]
    /// The log passed its limit and was cut.
    public let logIsCut: Bool
    public let files: [BackgroundFile]
    /// Events whose `text` blob holds more than the events themselves: loading them gives the
    /// whole command, the whole log and the input of the writes of the named files.
    public let blobIds: [Int]
}

/// The background tasks of a run, derived from its events only. Nothing is read from the Mac's
/// disk and no text is run or opened.
public enum BackgroundTasks {
    public static let emptyText = "No background tasks."
    public static let notRecorded = "Content not recorded."
    public static let commandNotRecorded = "The command was not recorded."
    public static let ambiguous =
        "Several files of this name were written in the run; which one the command used is not known."
    public static let partialNote = "Only the start of this text is in the event."
    public static let loadingNote = "Loading the rest of the text..."
    public static let noLoaderNote = "The rest of the text cannot be loaded in this version."
    public static let logCutNote = "The log is cut at 1 MB."
    /// The most scalars of the whole log, as the event detail window keeps of one part.
    public static let maxLogScalars = EventDetail.maxBytes
    /// The most files listed for one command.
    public static let maxFiles = 50
    /// The most blobs one window loads.
    public static let maxBlobs = 100
    /// The length of a task's title.
    public static let titleLimit = 120
    /// The most bytes of a command that are searched for paths.
    static let maxScanBytes = 65_536

    /// The tasks of a run, oldest first.
    /// - Parameters:
    ///   - texts: the `text` blobs already loaded, by event id; they stand in for the summary.
    ///   - runActive: a task the data last saw running is shown as running only while the run is
    ///     active; once the run ended its VM is gone and what became of the task is unknown.
    public static func tasks(
        from events: [Event], texts: [Int: String] = [:], runActive: Bool
    ) -> [RunBackgroundTask] {
        let sorted = events.sorted { ($0.ts, $0.id) < ($1.ts, $1.id) }
        var results: [String: Event] = [:]
        for event in sorted where EventRows.isToolResult(event) {
            if let key = event.toolUseId, results[key] == nil { results[key] = event }
        }
        let ends = TaskEnds(sorted)
        var out: [RunBackgroundTask] = []
        for event in sorted where event.kind == .tool && !EventRows.isToolResult(event) {
            guard let tool = FileTools.toolName(of: event),
                let commandKey = BackgroundTools.shellTools[tool]
                    ?? BackgroundTools.agentTools[tool]
            else { continue }
            let input = texts[event.id] ?? FileWrites.inputText(of: event, tool: tool)
            let shell = parseShell(input, commandKey: commandKey)
            let result = event.toolUseId.flatMap { results[$0] }
            let launch = result.map { text(of: $0, texts: texts).text }.flatMap {
                parseLaunch($0, ofAgent: BackgroundTools.agentTools[tool] != nil)
            }
            guard shell.background == true || launch != nil else { continue }
            out.append(
                task(
                    call: event, tool: tool, shell: shell, result: result, launch: launch,
                    sorted: sorted, results: results, ends: ends, texts: texts,
                    runActive: runActive))
        }
        return out
    }

    // MARK: One task

    private static func task(
        call: Event, tool: String, shell: ShellInput, result: Event?, launch: Launch?,
        sorted: [Event], results: [String: Event], ends: TaskEnds, texts: [Int: String],
        runActive: Bool
    ) -> RunBackgroundTask {
        var blobIds: [Int] = []
        if texts[call.id] == nil, FileWrites.hasTextBlob(call), shell.isCut {
            blobIds.append(call.id)
        }
        var log = LogBuilder()
        var state: BackgroundTaskState = .unknown
        if let result {
            let read = text(of: result, texts: texts)
            if read.isPartial { blobIds.append(result.id) }
            log.add(result, kind: .start, read)
            if result.status == .error {
                state = .failed
            } else if launch != nil {
                state = .running
            }
        }
        if let id = launch?.id ?? nil {
            for event in sorted where event.ts >= call.ts && event.id != call.id {
                guard event.kind == .tool, !EventRows.isToolResult(event),
                    let name = FileTools.toolName(of: event)
                else { continue }
                let input = texts[event.id] ?? FileWrites.inputText(of: event, tool: name)
                let kind: BackgroundLogKind
                let readsFile = FileTools.readTools.contains(name)
                if BackgroundTools.readTools.contains(name), taskId(in: input) == id {
                    kind = .read
                } else if BackgroundTools.stopTools.contains(name), taskId(in: input) == id {
                    kind = .stop
                } else if readsFile, let path = launch?.outputPath,
                    FileWrites.parse(input: input).path == path
                {
                    // The agent reads the file the start result named as the task's output.
                    kind = .read
                } else {
                    continue
                }
                guard let answer = event.toolUseId.flatMap({ results[$0] }) else {
                    if kind == .stop {
                        log.add(message: event, kind: kind, "No result was seen.")
                    }
                    continue
                }
                let read = text(of: answer, texts: texts)
                if read.isPartial { blobIds.append(answer.id) }
                log.add(answer, kind: kind, read)
                if kind == .stop {
                    if answer.status != .error { state = .ended }
                } else if answer.status != .error, !readsFile, let seen = statusIn(read.text) {
                    state = seen
                }
            }
        }
        let end = ends.end(ofCall: call.toolUseId, taskId: launch?.id)
        if let end, state != .failed { state = end.state }
        if state == .running && !runActive { state = .unknown }
        let raw = shell.command ?? ""
        let files = files(
            named: raw, before: call.ts, sorted: sorted, results: results, texts: texts,
            blobIds: &blobIds)
        return RunBackgroundTask(
            id: call.id, tool: tool, shellId: (launch?.id).flatMap { $0 },
            command: EventDetail.safeBlock(raw, limit: EventDetail.maxBytes),
            commandIsCut: shell.isCut, title: agentTitle(call, tool: tool) ?? title(of: raw),
            ts: call.ts, endTs: end?.ts,
            state: state,
            log: log.entries, logIsCut: log.isCut, files: files,
            blobIds: Array(blobIds.prefix(maxBlobs)))
    }

    /// "builder: Build it" for a subagent; nil for a shell command.
    private static func agentTitle(_ call: Event, tool: String) -> String? {
        guard BackgroundTools.agentTools[tool] != nil else { return nil }
        let input = FileWrites.inputText(of: call, tool: tool) ?? ""
        let name = SubagentList.field("subagent_type", in: input) ?? SubagentList.defaultName
        return ([name] + [SubagentList.field("description", in: input)].compactMap(\.self))
            .joined(separator: ": ")
    }

    /// The first line of a command that has text, in one line.
    static func title(of command: String) -> String {
        let line = command.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let line else { return commandNotRecorded }
        return EventRows.safe(line, limit: titleLimit)
    }

    /// Collects the log within its limit.
    private struct LogBuilder {
        var entries: [BackgroundLogEntry] = []
        var isCut = false
        var budget = BackgroundTasks.maxLogScalars

        mutating func add(_ event: Event, kind: BackgroundLogKind, _ read: EventText) {
            append(event, kind: kind, read.text, partial: read.isPartial)
        }

        mutating func add(message event: Event, kind: BackgroundLogKind, _ text: String) {
            append(event, kind: kind, text, partial: false)
        }

        private mutating func append(
            _ event: Event, kind: BackgroundLogKind, _ raw: String, partial: Bool
        ) {
            guard budget > 0 else {
                isCut = true
                return
            }
            let count = raw.unicodeScalars.count
            if count > budget { isCut = true }
            let text = EventDetail.safeBlock(raw, limit: budget)
            budget -= min(count, budget)
            entries.append(
                BackgroundLogEntry(
                    id: event.id, ts: event.ts, kind: kind, text: text,
                    isError: event.status == .error, isPartial: partial))
        }
    }

    // MARK: Reading events

    struct EventText {
        let text: String
        let isPartial: Bool
    }

    /// The text of a result: its loaded blob, else its summary without the tool's name.
    static func text(of event: Event, texts: [Int: String]) -> EventText {
        if let whole = texts[event.id] { return EventText(text: whole, isPartial: false) }
        var summary = event.summary
        let prefixes = [EventRows.textAttr(event, TraceKeys.tool), "Tool result"].compactMap { $0 }
        for prefix in prefixes where summary.hasPrefix(prefix) {
            summary = String(summary.dropFirst(prefix.count))
            if summary.hasPrefix(" ") { summary.removeFirst() }
            break
        }
        if summary == "(no output)" { summary = "" }
        return EventText(text: summary, isPartial: FileWrites.hasTextBlob(event))
    }

    struct ShellInput {
        let command: String?
        let background: Bool?
        /// The input did not parse whole: what was read is the part before the cut.
        let isCut: Bool
    }

    /// The command and the background flag of a shell tool's input.
    static func parseShell(_ input: String?, commandKey: String) -> ShellInput {
        guard let input, !input.isEmpty else {
            return ShellInput(command: nil, background: nil, isCut: true)
        }
        if input.utf8.count <= FileWrites.maxInputBytes,
            let object = try? JSONSerialization.jsonObject(with: Data(input.utf8))
                as? [String: Any]
        {
            let flag = object[BackgroundTools.backgroundKey]
            let background = (flag as? Bool) ?? (flag as? String).map { $0 == "true" }
            return ShellInput(
                command: object[commandKey] as? String, background: background, isCut: false)
        }
        let command = scanString(key: commandKey, in: input)
        return ShellInput(
            command: command?.value,
            background: scanBool(key: BackgroundTools.backgroundKey, in: input), isCut: true)
    }

    /// The id of a task in a read or stop tool's input.
    static func taskId(in input: String?) -> String? {
        guard let input, !input.isEmpty else { return nil }
        if input.utf8.count <= FileWrites.maxInputBytes,
            let object = try? JSONSerialization.jsonObject(with: Data(input.utf8))
                as? [String: Any]
        {
            return BackgroundTools.idKeys.lazy.compactMap { object[$0] as? String }.first
        }
        for key in BackgroundTools.idKeys {
            if let found = scanString(key: key, in: input), found.whole { return found.value }
        }
        return nil
    }

    struct Launch: Equatable {
        let id: String?
        let outputPath: String?
    }

    /// What a start result says: the task's id and the file its output goes to. Nil when the
    /// text does not say the command runs in the background.
    static func parseLaunch(_ text: String, ofAgent isAgent: Bool) -> Launch? {
        // The answer of a subagent is its own text, which may hold any words.
        if isAgent, !text.hasPrefix(BackgroundTools.agentLaunched) { return nil }
        let words = isAgent ? BackgroundTools.agentIdMarker : BackgroundTools.launchMarker
        guard let marker = text.range(of: words) else {
            return isAgent ? Launch(id: nil, outputPath: nil) : nil
        }
        let id = word(after: marker.upperBound, in: text).flatMap { word -> String? in
            let ok =
                word.count <= 64 && !word.isEmpty
                && word.unicodeScalars.allSatisfy {
                    $0.isASCII
                        && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
                }
            return ok ? word : nil
        }
        var path: String?
        if let at = text.range(
            of: isAgent ? BackgroundTools.agentOutputMarker : BackgroundTools.outputMarker),
            let found = word(after: at.upperBound, in: text), found.hasPrefix("/"),
            found.count <= 1000
        {
            path = found
        }
        return Launch(id: id, outputPath: path)
    }

    /// The next word after `index`, without a sentence's closing mark.
    private static func word(after index: String.Index, in text: String) -> String? {
        let rest = text[index...].drop { $0 == " " || $0 == "\t" }
        var word = String(rest.prefix { !$0.isWhitespace })
        while let last = word.last, ".,;:)".contains(last) { word.removeLast() }
        return word.isEmpty ? nil : word
    }

    /// The `<status>` a read result reports, as a state; nil when it reports none this knows.
    static func statusIn(_ text: String) -> BackgroundTaskState? {
        guard let status = tag("status", in: text)?.lowercased() else { return nil }
        let exit = tag("exit_code", in: text).flatMap { Int($0) }
        switch status {
        case "running": return .running
        case "completed": return exit.map { $0 == 0 ? .ended : .failed } ?? .ended
        case "failed", "error": return .failed
        case "killed", "stopped", "cancelled", "canceled": return .ended
        default: return nil
        }
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
            let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        let value = text[open.upperBound..<close.lowerBound].trimmingCharacters(
            in: .whitespacesAndNewlines)
        return value.count <= 32 ? value : nil
    }

    /// The string value of `"key": "..."` in JSON text that may be cut. `whole` is false when the
    /// text ends inside the value; the value is then the part before the cut.
    static func scanString(key: String, in text: String) -> (value: String, whole: Bool)? {
        guard let range = text.range(of: "\"\(key)\"") else { return nil }
        var rest = text[range.upperBound...].drop { $0 == " " || $0 == ":" || $0 == "\n" }
        guard rest.first == "\"" else { return nil }
        rest = rest.dropFirst()
        var raw = "\""
        var escaped = false
        for ch in rest {
            if escaped {
                raw.append(ch)
                escaped = false
            } else if ch == "\\" {
                raw.append(ch)
                escaped = true
            } else if ch == "\"" {
                raw.append("\"")
                return decodeJSONString(raw).map { ($0, true) }
            } else {
                raw.append(ch)
            }
        }
        // Cut inside the value: drop a broken escape at the end, then close the string.
        for drop in 0...6 where raw.count - drop >= 1 {
            if let value = decodeJSONString(String(raw.dropLast(drop)) + "\"") {
                return (value, false)
            }
        }
        return nil
    }

    private static func decodeJSONString(_ raw: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed))
            as? String
    }

    /// The boolean value of `"key": true` in JSON text that may be cut.
    static func scanBool(key: String, in text: String) -> Bool? {
        guard let range = text.range(of: "\"\(key)\"") else { return nil }
        let rest = text[range.upperBound...].drop { $0 == " " || $0 == ":" || $0 == "\n" }
        if rest.hasPrefix("true") { return true }
        if rest.hasPrefix("false") { return false }
        return nil
    }

    // MARK: Files

    /// A token counts as a file when it holds a `/` and ends in an extension,
    /// or when its extension is one of these.
    static let knownExtensions: Set<String> = [
        "py", "sh", "bash", "zsh", "js", "mjs", "cjs", "ts", "tsx", "jsx", "json", "yaml", "yml",
        "toml", "txt", "md", "log", "csv", "tsv", "go", "rs", "swift", "rb", "c", "h", "cc", "cpp",
        "hpp", "java", "kt", "sql", "ipynb", "out", "html", "css", "xml", "cfg", "ini", "conf",
        "lock", "pl", "php", "r", "jl", "lua", "zig", "mk", "gradle", "patch", "diff",
    ]

    private static let separators = CharacterSet(charactersIn: " \t\n\r;|&<>()'\"`=,{}[]")
    private static let pathScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-~+@%")

    /// The paths a command names, in the order they first appear, conservative: a token that
    /// looks like a path with a file extension. Only the text is read; nothing on disk.
    public static func paths(in command: String) -> [String] {
        let text = String(decoding: command.utf8.prefix(maxScanBytes), as: UTF8.self)
        var seen = Set<String>()
        var out: [String] = []
        for piece in text.components(separatedBy: separators) {
            var token = piece
            while let last = token.last, ".:,".contains(last) { token.removeLast() }
            guard !token.isEmpty, token.count <= 1000, !token.hasPrefix("-"),
                token.unicodeScalars.allSatisfy(pathScalars.contains)
            else { continue }
            let name = token.split(separator: "/", omittingEmptySubsequences: false).last ?? ""
            guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { continue }
            let ext = name[name.index(after: dot)...]
            guard (1...10).contains(ext.count),
                ext.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }),
                ext.contains(where: \.isLetter),
                token.contains("/") || knownExtensions.contains(ext.lowercased())
            else { continue }
            if seen.insert(token).inserted { out.append(token) }
            if out.count >= maxFiles { break }
        }
        return out
    }

    /// Whether a path the command names is the path a tool wrote. An absolute path, a path with
    /// `~` and a path with `..` match only when equal; a relative path matches the end of the
    /// written path, since the command's folder is not known.
    static func same(named: String, written: String) -> Bool {
        if named == written { return true }
        let parts = named.split(separator: "/")
        guard !named.hasPrefix("/"), !named.hasPrefix("~"), !parts.contains("..") else {
            return false
        }
        var rest = Substring(named)
        while rest.hasPrefix("./") { rest = rest.dropFirst(2) }
        guard !rest.isEmpty else { return false }
        return written.hasSuffix("/" + rest)
    }

    private static func files(
        named command: String, before ts: EpochMicroseconds, sorted: [Event],
        results: [String: Event], texts: [Int: String], blobIds: inout [Int]
    ) -> [BackgroundFile] {
        let named = paths(in: command)
        guard !named.isEmpty else { return [] }
        var writes: [(event: Event, path: String, edit: FileEdit)] = []
        for event in sorted where event.ts <= ts && event.kind == .tool {
            guard !EventRows.isToolResult(event), let tool = FileTools.toolName(of: event),
                FileTools.writeTools.contains(tool)
            else { continue }
            if let result = event.toolUseId.flatMap({ results[$0] }), result.status == .error {
                continue
            }
            let input = texts[event.id] ?? FileWrites.inputText(of: event, tool: tool)
            let parsed = FileWrites.parse(input: input)
            guard let path = parsed.path, named.contains(where: { same(named: $0, written: path) })
            else { continue }
            if texts[event.id] == nil, FileWrites.hasTextBlob(event),
                case .unknown = parsed.edit
            {
                blobIds.append(event.id)
            }
            writes.append((event, path, parsed.edit))
        }
        return named.map { name in
            let mine = writes.filter { same(named: name, written: $0.path) }
            let shown = EventRows.safe(name, limit: 1000)
            guard !mine.isEmpty else {
                return BackgroundFile(path: shown, content: nil, note: notRecorded)
            }
            guard Set(mine.map(\.path)).count == 1 else {
                return BackgroundFile(path: shown, content: nil, note: ambiguous)
            }
            guard let content = rebuild(mine.map(\.edit)) else {
                return BackgroundFile(path: shown, content: nil, note: notRecorded)
            }
            return BackgroundFile(
                path: shown, content: EventDetail.safeBlock(content, limit: EventDetail.maxBytes),
                note: nil)
        }
    }

    /// The content after a list of writes and edits, oldest first: a write sets it, an edit
    /// changes it only when its old text is found exactly once (so a replace-all would give the
    /// same). Nil when any step cannot be followed.
    static func rebuild(_ edits: [FileEdit]) -> String? {
        var content: String?
        func apply(_ edit: FileEdit) {
            switch edit {
            case .write(let text): content = text
            case .replace(let old, let new):
                guard let current = content, !old.isEmpty,
                    current.components(separatedBy: old).count == 2
                else {
                    content = nil
                    return
                }
                content = current.replacingOccurrences(of: old, with: new)
            case .multi(let list): for item in list { apply(item) }
            case .unknown: content = nil
            }
        }
        for edit in edits { apply(edit) }
        return content
    }
}
