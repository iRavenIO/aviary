import AviaryKit
import Foundation

/// The tool calls that write a file, and the files that count as the agent's memory. One table
/// each, easy to extend for another agent (ruling of the A9 wave).
public enum FileTools {
    /// The names of the tools that write a file.
    public static let writeTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    /// The names of the tools that read a file.
    public static let readTools: Set<String> = ["Read"]

    /// What a call of this tool does to its file.
    public static func op(ofTool tool: String) -> FileOp {
        if readTools.contains(tool) { return .read }
        return tool == "Write" ? .write : .edit
    }
    /// The keys of a tool's input that hold the path, in the order they are tried.
    public static let pathKeys = ["file_path", "notebook_path", "path"]
    /// File names that are agent memory, whatever the folder (compared without case).
    public static let memoryFileNames: Set<String> = ["claude.md", "memory.md", "agents.md"]
    /// A path with these folders in this order is agent memory: `.claude/.../memory/...`.
    public static let memoryFolders: [[String]] = [[".claude", "memory"]]

    /// Whether a path is the agent's memory.
    public static func isMemory(path: String) -> Bool {
        let parts = path.split(separator: "/").map { $0.lowercased() }
        guard let name = parts.last else { return false }
        if memoryFileNames.contains(name) { return true }
        let folders = parts.dropLast()
        return memoryFolders.contains { chain in
            var rest = chain[...]
            for folder in folders {
                if folder == rest.first { rest = rest.dropFirst() }
                if rest.isEmpty { return true }
            }
            return false
        }
    }

    /// The tool's name on a call event: its `tool` attribute, else the first word of the summary.
    public static func toolName(of event: Event) -> String? {
        if let name = EventRows.textAttr(event, TraceKeys.tool) { return name }
        return event.summary.split(separator: " ", maxSplits: 1).first.map(String.init)
    }
}

/// What happened to a file (ruling E65). The first three come from tool calls, create, write and
/// delete also from the host watcher.
public enum FileOp: String, Sendable, CaseIterable {
    case read, create, write, edit, delete
}

/// What a file-writing tool call did to the file, as far as its input says.
public enum FileEdit: Equatable, Sendable {
    /// `Edit`: this text became that text.
    case replace(old: String, new: String)
    /// `Write`: the file got this content.
    case write(content: String)
    /// `MultiEdit`: several replacements, in order.
    case multi([FileEdit])
    /// The input is cut, or was not captured, or has no form this table knows.
    case unknown(reason: String)
}

/// One tool call that writes a file.
public struct FileWrite: Identifiable, Equatable, Sendable {
    /// The id of the call event; the row of the Timeline.
    public let id: Int
    public let ts: EpochMicroseconds
    /// When the result came, or the call's own end; the call's time when there is none.
    public let endTs: EpochMicroseconds
    public let tool: String
    public let path: String
    public let isMemory: Bool
    /// What the input says, when the event holds it whole.
    public let edit: FileEdit
    /// The event names a `text` blob that holds the whole input.
    public let hasBlob: Bool

    /// What the call did: read, write (`Write`) or edit (every other tool).
    public var op: FileOp { FileTools.op(ofTool: tool) }

    /// Whether `changePath`, a path of the project as the Changes tab holds it, is this file:
    /// equal, or the tool's path ends with it (the tool sees the guest's absolute path).
    public func touches(changePath: String) -> Bool {
        let a = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let b = changePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return !b.isEmpty && (a == b || a.hasSuffix("/" + b))
    }
}

public enum FileWrites {
    /// The most bytes of one tool input that are parsed.
    public static let maxInputBytes = 1 << 20
    public static let cutReason = "The input is cut, so the change cannot be shown."
    public static let notCapturedReason = "The input was not captured."

    /// The writes of a run, oldest first: every call of a file-writing tool with a path.
    public static func writes(from events: [Event]) -> [FileWrite] {
        calls(from: events).filter { $0.op != .read }
    }

    /// Every call of a file tool with a path, reads included, oldest first.
    public static func calls(from events: [Event]) -> [FileWrite] {
        var results: [String: Event] = [:]
        for event in events where EventRows.isToolResult(event) {
            if let key = event.toolUseId { results[key] = event }
        }
        var out: [FileWrite] = []
        for event in events where event.kind == .tool && !EventRows.isToolResult(event) {
            guard let tool = FileTools.toolName(of: event),
                FileTools.writeTools.contains(tool) || FileTools.readTools.contains(tool)
            else { continue }
            let parsed = parse(input: inputText(of: event, tool: tool))
            guard let path = parsed.path else { continue }
            let hasBlob = hasTextBlob(event)
            let end = max(
                event.ts, event.toolUseId.flatMap { results[$0]?.ts } ?? event.endTs ?? event.ts)
            out.append(
                FileWrite(
                    id: event.id, ts: event.ts, endTs: end, tool: tool,
                    path: EventRows.safe(path, limit: 1000),
                    isMemory: FileTools.isMemory(path: path),
                    edit: parsed.edit, hasBlob: hasBlob))
        }
        return out.sorted { ($0.ts, $0.id) < ($1.ts, $1.id) }
    }

    static func hasTextBlob(_ event: Event) -> Bool {
        guard case .object(let map)? = event.blobs, let value = map[TraceKeys.blobText] else {
            return false
        }
        return value != .null
    }

    /// The input of a call as JSON text: the `input` attribute (cut by the adapter) or, when the
    /// adapter stored an object, that object written out.
    /// The gateway sends no `input` attribute; the summary is `<tool> <input>` cut to 200
    /// characters (ruling E64), so the text after the tool name stands in for it.
    static func inputText(of event: Event, tool: String? = nil) -> String? {
        guard case .object(let attrs)? = event.attrs, let value = attrs[TraceKeys.input] else {
            return summaryInput(of: event, tool: tool)
        }
        switch value {
        case .string(let text): return text
        case .object, .array:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
        default: return nil
        }
    }

    private static func summaryInput(of event: Event, tool: String?) -> String? {
        guard let tool = tool ?? FileTools.toolName(of: event),
            let space = event.summary.firstIndex(of: " "), event.summary[..<space] == tool
        else { return nil }
        let rest = event.summary[event.summary.index(after: space)...]
        return rest.isEmpty ? nil : String(rest)
    }

    /// The path and the edit of a tool input. A cut input still gives its path when the path came
    /// before the cut; its edit is then `unknown`.
    public static func parse(input: String?) -> (path: String?, edit: FileEdit) {
        guard let input, !input.isEmpty else { return (nil, .unknown(reason: notCapturedReason)) }
        guard input.utf8.count <= maxInputBytes, let data = input.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return (scanPath(in: input), .unknown(reason: cutReason)) }
        let path = FileTools.pathKeys.lazy.compactMap { object[$0] as? String }.first
        func text(_ key: String) -> String? { object[key] as? String }
        if let edits = object["edits"] as? [[String: Any]] {
            let list = edits.compactMap { item -> FileEdit? in
                guard let old = item["old_string"] as? String,
                    let new = item["new_string"] as? String
                else { return nil }
                return .replace(old: old, new: new)
            }
            return (
                path,
                list.isEmpty
                    ? .unknown(reason: "The edits have no form this view knows.") : .multi(list)
            )
        }
        if let old = text("old_string"), let new = text("new_string") {
            return (path, .replace(old: old, new: new))
        }
        if let content = text("content") ?? text("new_source") {
            return (path, .write(content: content))
        }
        return (path, .unknown(reason: "The input has no form this view knows."))
    }

    /// The first path in cut JSON text: `"file_path": "..."`.
    static func scanPath(in text: String) -> String? {
        for key in FileTools.pathKeys {
            guard let range = text.range(of: "\"\(key)\"") else { continue }
            var rest = text[range.upperBound...].drop { $0 == " " || $0 == ":" || $0 == "\n" }
            guard rest.first == "\"" else { continue }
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
                    return
                        (try? JSONSerialization.jsonObject(
                            with: Data(raw.utf8), options: .fragmentsAllowed)) as? String
                } else {
                    raw.append(ch)
                }
            }
        }
        return nil
    }

    /// The diff of an edit, in the form the Changes tab's diff view draws: removed lines, then
    /// added lines for a replacement; every line added for a write. Nil for an unknown edit.
    public static func diff(path: String, edit: FileEdit) -> FileDiffReply? {
        let limit = 5000
        func lines(_ text: String) -> [String] {
            text.isEmpty
                ? []
                : text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        }
        var truncated = false
        func hunk(old: [String], new: [String]) -> DiffHunk {
            let o = Array(old.prefix(limit))
            let n = Array(new.prefix(limit))
            if o.count < old.count || n.count < new.count { truncated = true }
            return DiffHunk(
                baseStart: o.isEmpty ? 0 : 1, baseLines: o.count, headStart: n.isEmpty ? 0 : 1,
                headLines: n.count,
                lines: o.map { DiffLine(op: .removed, text: $0) }
                    + n.map { DiffLine(op: .added, text: $0) })
        }
        var hunks: [DiffHunk] = []
        func add(_ edit: FileEdit) {
            switch edit {
            case .replace(let old, let new): hunks.append(hunk(old: lines(old), new: lines(new)))
            case .write(let content): hunks.append(hunk(old: [], new: lines(content)))
            case .multi(let list): list.forEach(add)
            case .unknown: break
            }
        }
        add(edit)
        guard !hunks.isEmpty else { return nil }
        return FileDiffReply(path: path, hunks: hunks, truncated: truncated)
    }
}

/// One thing that happened to a file in a run: a tool call, or a change the host saw in the share.
public struct FileActivity: Sendable, Equatable {
    public let eventId: Int64
    public let ts: Int64
    public let path: String
    public let op: FileOp
    public let isMemory: Bool
    /// The event names a `text` blob that holds the whole input.
    public let hasTextBlob: Bool
}

extension FileWrites {
    /// The file activity of a run, oldest first: every file tool call with a path, and the host
    /// events of kind `file` from `host.share` whose `op` is `create`, `change` or `delete`.
    public static func ops(from events: [Event]) -> [FileActivity] {
        var out: [FileActivity] = calls(from: events).map {
            FileActivity(
                eventId: Int64($0.id), ts: $0.ts, path: $0.path, op: $0.op, isMemory: $0.isMemory,
                hasTextBlob: $0.hasBlob)
        }
        for event in events where event.kind == .file && event.source == .hostShare {
            guard let name = EventRows.textAttr(event, "op"),
                let path = EventRows.textAttr(event, "path")
            else { continue }
            let op: FileOp
            switch name {
            case "create": op = .create
            case "change": op = .write
            case "delete": op = .delete
            default: continue
            }
            out.append(
                FileActivity(
                    eventId: Int64(event.id), ts: event.ts, path: EventRows.safe(path, limit: 1000),
                    op: op, isMemory: FileTools.isMemory(path: path),
                    hasTextBlob: hasTextBlob(event)))
        }
        return out.sorted { ($0.ts, $0.eventId) < ($1.ts, $1.eventId) }
    }
}
