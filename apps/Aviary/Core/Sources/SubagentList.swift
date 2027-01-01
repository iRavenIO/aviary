import AviaryKit
import Foundation

/// The subagents a run started, for the session panel: one
/// row per call of the agent's `Agent` tool (`Task` in older versions), in order.
public struct SubagentRow: Sendable, Equatable, Identifiable {
    public let id: Int
    /// The subagent's type (`subagent_type`), or "general-purpose" when the call names none.
    public let name: String
    /// The call's short description, for the tooltip.
    public let detail: String?
    /// The model the subagent used: the call's own `model`, else the model of the first
    /// subagent request after the call. Nil when neither is known yet.
    public let model: String?
    /// For one in the background the result says only that it started, so its end comes from the
    /// agent's own notice.
    public let state: BackgroundTaskState
    /// The event that ended it, when there is one.
    public let endId: Int?

    public var isRunning: Bool { state == .running }

    /// The state as the lists of subagents write it.
    public var stateWord: String { state == .ended ? "Done" : state.word }
}

public enum SubagentList {
    static let toolNames: Set<String> = ["Agent", "Task"]
    static let defaultName = "general-purpose"

    /// `runActive` as in `BackgroundTasks.tasks`: what ran when the run ended is unknown.
    public static func rows(events: [Event], runActive: Bool = true) -> [SubagentRow] {
        var results: [String: Event] = [:]
        for event in events where EventRows.isToolResult(event) {
            if let id = event.toolUseId, results[id] == nil { results[id] = event }
        }
        let ends = TaskEnds(events)
        let subagentCalls = events.filter {
            $0.kind == .context && ContextLane.of($0) == .subagent
        }
        var rows: [SubagentRow] = []
        for event in events where event.kind == .tool && !EventRows.isToolResult(event) {
            guard let tool = FileTools.toolName(of: event), toolNames.contains(tool) else {
                continue
            }
            let input = FileWrites.inputText(of: event, tool: tool) ?? ""
            let named = field("model", in: input).map(modelName)
            let seen = subagentCalls.first { $0.id > event.id }
                .flatMap { EventRows.textAttr($0, TraceKeys.model) }
                .map(ModelName.short)
            let end = state(
                of: event, input: input, result: event.toolUseId.flatMap { results[$0] },
                ends: ends, runActive: runActive)
            rows.append(
                SubagentRow(
                    id: event.id,
                    name: field("subagent_type", in: input) ?? defaultName,
                    detail: field("description", in: input),
                    model: named ?? seen,
                    state: end.state, endId: end.id))
        }
        return rows
    }

    private static func state(
        of call: Event, input: String, result: Event?, ends: TaskEnds, runActive: Bool
    ) -> (state: BackgroundTaskState, id: Int?) {
        let answer = result.map { BackgroundTasks.text(of: $0, texts: [:]).text } ?? ""
        let launch = BackgroundTasks.parseLaunch(answer, ofAgent: true)
        let inBackground =
            launch != nil
            || BackgroundTasks.parseShell(input, commandKey: "prompt").background == true
        if inBackground, result?.status != .error {
            if let end = ends.end(ofCall: call.toolUseId, taskId: launch?.id) {
                return (end.state, end.eventId)
            }
            return (runActive ? .running : .unknown, nil)
        }
        if let result { return (.ended, result.id) }
        return (call.toolUseId != nil && runActive ? .running : .unknown, nil)
    }

    /// A string field of the call's input. The input may be cut by the adapter, so a field is
    /// read from the text when the whole is not valid JSON.
    static func field(_ key: String, in input: String) -> String? {
        if let data = input.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            return clean(object[key] as? String)
        }
        let pattern = "\"\(key)\"\\s*:\\s*\"([^\"]{1,80})\""
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(
                in: input, range: NSRange(input.startIndex..., in: input)),
            let range = Range(match.range(at: 1), in: input)
        else { return nil }
        return clean(String(input[range]))
    }

    private static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let text = EventRows.safe(value.trimmingCharacters(in: .whitespacesAndNewlines), limit: 80)
        return text.isEmpty ? nil : text
    }

    /// The call's `model`: an alias ("haiku") reads as its family name, a full id as its short
    /// name.
    static func modelName(_ value: String) -> String {
        ModelCatalog.shared.idPrefixes.contains(where: value.hasPrefix)
            ? ModelName.short(value) : value.capitalized
    }
}
