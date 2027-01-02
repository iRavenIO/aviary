import AviaryKit
import CryptoKit
import Foundation

/// How much of a run goes to a trace store.
public enum TraceLevel: String, Codable, Sendable, CaseIterable {
    case off
    /// Times, numbers, the model and the names of built-in tools. No text of the run and no name of a file.
    case facts
    /// Also the texts of the steps, as the trace keeps them in their short form.
    case content
}

/// What is known about the run itself. Nothing here comes from its guest.
public struct TraceRun: Sendable, Equatable {
    public var id: RunID
    public var agentId: String
    public var version: String
    /// Its calls went through a model gateway, which reports them itself.
    public var throughGateway: Bool

    public init(id: RunID, agentId: String, version: String, throughGateway: Bool = false) {
        self.id = id
        self.agentId = agentId
        self.version = version
        self.throughGateway = throughGateway
    }
}

/// Makes OpenTelemetry spans of the steps of a run, in the JSON form of OTLP.
///
/// The ids come from the run and the number of its event, so a step that is sent again is the same span. Every
/// value of `facts` has a list or a form of its own here: an event comes from traffic that an agent wrote.
public struct TraceSpans: Sendable {
    public let run: TraceRun
    public let level: TraceLevel

    public init(run: TraceRun, level: TraceLevel) {
        self.run = run
        self.level = level
    }

    /// The kinds of events that become a span.
    public static let kinds: [EventKind] = [.user, .assistant, .tool, .context]

    /// The spans of `events`. `calls` are tool calls from before, by their id; those that are still open come back.
    public func spans(
        _ events: [Event], calls: inout [String: Event]
    ) -> [Span] {
        guard level != .off else { return [] }
        return events.compactMap { event in
            switch event.kind {
            case .context: return model(event)
            case .tool: return tool(event, &calls)
            case .user, .assistant: return level == .content ? said(event) : prompt(event)
            default: return nil
            }
        }
    }

    /// The span of the whole run, over all others. It is sent when the run has ended.
    public func whole(from: EpochMicroseconds, to: EpochMicroseconds, failed: Bool) -> Span {
        Span(
            traceId: trace, spanId: Self.id("run", run.id.rawValue, 8), parentSpanId: nil,
            name: "invoke_agent", from: from, to: max(from, to), failed: failed,
            attributes: base("invoke_agent") + [.text("gen_ai.agent.name", run.agentId)])
    }

    // MARK: One span for each step

    private func model(_ event: Event) -> Span {
        var out = base("chat")
        if let model = Self.fact(event.text(TraceKeys.model), Self.modelForm) {
            out.append(.text("gen_ai.request.model", model))
        }
        // The convention counts cached tokens as input.
        let read = event.count(TraceKeys.cacheReadTokens)
        let write = event.count(TraceKeys.cacheWriteTokens)
        if let input = event.count(TraceKeys.inputTokens) {
            let (some, over) = input.addingReportingOverflow(read ?? 0)
            let (all, overAll) = some.addingReportingOverflow(write ?? 0)
            if !over, !overAll { out.append(.count("gen_ai.usage.input_tokens", all)) }
        }
        for (name, value) in [
            ("gen_ai.usage.output_tokens", event.count(TraceKeys.outputTokens)),
            ("gen_ai.usage.cache_read.input_tokens", read),
            ("gen_ai.usage.cache_creation.input_tokens", write),
        ] {
            if let value { out.append(.count(name, value)) }
        }
        if let cost = Self.fact(event.text(TraceKeys.costUsd), Self.costForm) {
            out.append(.text("aviary.cost_usd", cost))
        }
        if let why = Self.fact(event.text(TraceKeys.stopReason), Self.wordForm) {
            out.append(.text("gen_ai.response.finish_reasons", why))
        }
        return step(event, "chat", out)
    }

    private func tool(_ event: Event, _ calls: inout [String: Event]) -> Span? {
        guard let id = event.toolUseId else { return nil }
        if event.text(TraceKeys.phase) == TraceKeys.phaseCall {
            calls[id] = event
            return nil
        }
        guard event.text(TraceKeys.phase) == TraceKeys.phaseResult else { return nil }
        let call = calls.removeValue(forKey: id)
        var out = base("execute_tool")
        out.append(.text("gen_ai.tool.name", toolName(event, call)))
        if level == .content {
            if let call { out.append(.text("gen_ai.tool.call.arguments", call.summary)) }
            out.append(.text("gen_ai.tool.call.result", event.summary))
        }
        return step(event, "execute_tool", out, from: call?.ts)
    }

    /// At `facts` a prompt is a moment with no text. An answer is not worth one: its model call has a span.
    private func prompt(_ event: Event) -> Span? {
        event.kind == .user && event.text(TraceKeys.side) == nil
            ? step(event, "prompt", base("prompt")) : nil
    }

    private func said(_ event: Event) -> Span {
        let asked = event.kind == .user
        let name = asked ? "prompt" : "answer"
        return step(
            event, name,
            base(name) + [
                .text(asked ? "gen_ai.input.messages" : "gen_ai.output.messages", event.summary)
            ])
    }

    private func step(
        _ event: Event, _ name: String, _ attributes: [Attribute], from: EpochMicroseconds? = nil
    ) -> Span {
        let to = max(event.ts, event.endTs ?? event.ts)
        var start = from ?? event.ts
        if from == nil, event.endTs == nil, let ms = event.count(TraceKeys.durationMs),
            ms <= Self.longest
        {
            start = event.ts - ms * 1000
        }
        return Span(
            traceId: trace, spanId: Self.id("event \(event.id)", run.id.rawValue, 8),
            parentSpanId: Self.id("run", run.id.rawValue, 8), name: name, from: min(start, to),
            to: to, failed: event.status == .error, attributes: attributes)
    }

    private func base(_ operation: String) -> [Attribute] {
        var out: [Attribute] = [
            .text("gen_ai.operation.name", operation), .text("session.id", run.id.rawValue),
        ]
        if run.throughGateway, operation == "chat" {
            // The gateway sends the same call with its cost. A reader counts only one of the two.
            out.append(.text("gen_ai.provider.name", "model-gateway"))
            out.append(.text("aviary.reported_by", "model-gateway"))
        }
        return out
    }

    /// The name of a tool of an MCP server says what a person has connected, so `facts` only says that it was one.
    private func toolName(_ result: Event, _ call: Event?) -> String {
        guard
            let name = Self.fact(
                call?.text(TraceKeys.tool) ?? result.text(TraceKeys.tool), Self.wordForm)
        else { return "unknown" }
        if level == .content { return name }
        return name.hasPrefix("mcp__") || name.contains(".") ? "mcp" : name
    }

    // MARK: Forms

    private static var modelForm: Regex<Substring> { #/[A-Za-z0-9][A-Za-z0-9._:\/@-]{0,99}/# }
    private static var wordForm: Regex<Substring> { #/[A-Za-z][A-Za-z0-9_.-]{0,63}/# }
    private static var costForm: Regex<Substring> { #/[0-9]{1,9}(?:[.][0-9]{1,12})?/# }
    /// A step of more than a week is a wrong number.
    private static let longest: Int64 = 7 * 24 * 3600 * 1000

    private static func fact(_ text: String?, _ form: some RegexComponent) -> String? {
        guard let text, text.utf8.count <= 128, text.wholeMatch(of: form) != nil else { return nil }
        return text
    }

    private var trace: String { Self.id("trace", run.id.rawValue, 16) }

    private static func id(_ what: String, _ run: String, _ bytes: Int) -> String {
        SHA256.hash(data: Data("aviary \(what) \(run)".utf8)).prefix(bytes)
            .map { String(format: "%02x", $0) }.joined()
    }
}

extension Event {
    fileprivate func value(_ key: String) -> RecordJSON? {
        guard case .object(let all) = attrs else { return nil }
        return all[key]
    }
    fileprivate func text(_ key: String) -> String? {
        if case .string(let text) = value(key) { text } else { nil }
    }
    fileprivate func count(_ key: String) -> Int64? {
        if case .int(let count) = value(key), count >= 0 { count } else { nil }
    }
}
