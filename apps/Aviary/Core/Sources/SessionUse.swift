import AviaryKit
import Foundation

/// The use of one agent session, computed from a run's events as `docs/trace-contract.md`
/// states. It knows no agent. Every agent number is nil when no event reported it; the
/// host numbers are there for every run.
public struct SessionUse: Sendable, Equatable {
    // Agent numbers (from `context`, `user` and `tool` events).
    public var model: String?
    public var contextWindow: Int64?
    public var contextTokens: Int64?
    public var turns: Int?
    public var toolCalls: Int?
    public var inputTokens: Int64?
    public var outputTokens: Int64?
    /// Cache read and cache write together; the Agent group shows it as "Cached tokens".
    public var cachedTokens: Int64?
    public var cacheReadTokens: Int64?
    public var cacheWriteTokens: Int64?
    /// Input, output, cache read and cache write together; nil when no event reported any.
    public var totalTokens: Int64?
    /// The tokens of each model of the run, largest total first.
    public var modelTokens: [ModelTokens] = []
    public var costUsd: Double?
    /// The run's cost at API list prices (`ModelPrices`), from every model call; nil when no
    /// call had a price.
    public var priceCost: Double?
    /// True when at least one call named a model without a price, so `priceCost` leaves it out.
    public var priceCostMissing = false
    /// The sizes in bytes of the parts of the newest main-thread request, in a fixed
    /// order; empty when that event carried no valid split (older runs).
    public var contextParts: [ContextPart] = []
    /// The output tokens of the newest main-thread answer, part of `contextTokens`.
    public var contextAnswerTokens: Int64?
    /// The split of every model call of the run, side calls and subagents included; nil when no
    /// call reported a count.
    public var tokenSplit: TokenSplit?
    /// The split of each turn, in order; a turn with no reported call is left out.
    public var turnTokens: [TurnTokens] = []

    // Host numbers (from `net` and `blocked` events).
    public var requests = 0
    public var blocked = 0
    public var bytesSent: Int64 = 0
    public var bytesReceived: Int64 = 0

    public init() {}

    public init(events: [Event]) {
        var newestContext: Event?
        var userCount = 0
        var toolCount = 0
        var input: Int64?
        var output: Int64?
        var cacheRead: Int64?
        var cacheWrite: Int64?
        var total: Int64?
        var perModel: [String: Int64] = [:]
        var cost: Double?
        var perTurn: [TurnTokens] = []
        var priced: Double?
        var unpriced = false

        for event in events {
            switch event.kind {
            case .user: if !Self.isSide(event) { userCount += 1 }
            case .tool:
                if !EventRows.isToolResult(event) { toolCount += 1 }
            case .context:
                if !Self.isSide(event), newestContext.map({ event.id >= $0.id }) ?? true {
                    newestContext = event
                }
                // Every model call counts, side calls and subagents included.
                let counts = [
                    TraceKeys.inputTokens, TraceKeys.outputTokens, TraceKeys.cacheReadTokens,
                    TraceKeys.cacheWriteTokens,
                ].map { Self.count(event, $0) }
                input = Self.add(input, counts[0])
                output = Self.add(output, counts[1])
                cacheRead = Self.add(cacheRead, counts[2])
                cacheWrite = Self.add(cacheWrite, counts[3])
                let eventTotal = counts.reduce(nil as Int64?) { Self.add($0, $1) }
                total = Self.add(total, eventTotal)
                if eventTotal != nil {
                    // A call before the first prompt counts to turn 1.
                    let turn = max(1, userCount)
                    if perTurn.last?.turn != turn {
                        perTurn.append(TurnTokens(turn: turn, split: TokenSplit()))
                    }
                    perTurn[perTurn.count - 1].split.add(
                        input: counts[0], cacheRead: counts[2], cacheWrite: counts[3],
                        output: counts[1])
                    let callCost = ModelPrices.cost(
                        model: Self.text(event, TraceKeys.model), input: counts[0],
                        cacheRead: counts[2], cacheWrite: counts[3], output: counts[1])
                    if let callCost {
                        priced = Self.add(priced, callCost)
                        perTurn[perTurn.count - 1].cost =
                            Self.add(perTurn[perTurn.count - 1].cost, callCost)
                    } else {
                        unpriced = true
                    }
                }
                // A call that names no model is left out of the per-model lines.
                if let name = Self.text(event, TraceKeys.model), let eventTotal {
                    perModel[name] = Self.clampedAdd(perModel[name] ?? 0, eventTotal)
                }
                cost = Self.add(cost, Self.money(event, TraceKeys.costUsd))
            case .net, .blocked:
                if event.kind == .net { requests = Self.clampedAdd(requests, 1) }
                if event.kind == .blocked { blocked = Self.clampedAdd(blocked, 1) }
                bytesSent = Self.clampedAdd(bytesSent, Self.count(event, TraceKeys.bytesUp) ?? 0)
                bytesReceived = Self.clampedAdd(
                    bytesReceived, Self.count(event, TraceKeys.bytesDown) ?? 0)
            default: break
            }
        }
        if let newestContext {
            model = Self.text(newestContext, TraceKeys.model)
            contextWindow = Self.count(newestContext, TraceKeys.contextWindow)
            contextTokens = Self.count(newestContext, TraceKeys.contextTokens)
            contextAnswerTokens = Self.count(newestContext, TraceKeys.outputTokens)
            contextParts = Self.parts(newestContext)
        }
        turns = userCount > 0 ? userCount : nil
        toolCalls = toolCount > 0 ? toolCount : nil
        inputTokens = input
        outputTokens = output
        cacheReadTokens = cacheRead
        cacheWriteTokens = cacheWrite
        cachedTokens = Self.add(cacheRead, cacheWrite)
        totalTokens = total
        if total != nil {
            tokenSplit = TokenSplit(
                input: input ?? 0, cacheRead: cacheRead ?? 0, cacheWrite: cacheWrite ?? 0,
                output: output ?? 0)
        }
        turnTokens = perTurn
        modelTokens = perModel.map { ModelTokens(model: $0.key, total: $0.value) }
            .sorted { $0.total != $1.total ? $0.total > $1.total : $0.model < $1.model }
        costUsd = cost
        priceCost = priced
        priceCostMissing = unpriced
    }

    /// Whether the agent reported any number at all.
    public var hasAgentNumbers: Bool {
        model != nil || contextWindow != nil || contextTokens != nil || turns != nil
            || toolCalls != nil || inputTokens != nil || outputTokens != nil
            || cachedTokens != nil || costUsd != nil
    }

    /// The part of the window in use, from 0 to 1; nil when the window or the tokens are not
    /// known or the window is zero.
    public var contextFraction: Double? {
        guard let window = contextWindow, let used = contextTokens, window > 0 else { return nil }
        return min(1, max(0, Double(used) / Double(window)))
    }

    /// The tokens of the request: the context tokens less the newest answer's output.
    private var requestTokens: Int64? {
        guard let used = contextTokens else { return nil }
        return used - min(used, max(0, contextAnswerTokens ?? 0))
    }

    /// The estimated tokens of each part: its share of the bytes of all parts, times the tokens
    /// of the request. Largest remainder rounding makes them add up to the request's tokens
    /// exactly. Empty when there is no split, no context tokens or no bytes.
    public func estimatedTokens() -> [(part: ContextPart, tokens: Int64)] {
        guard let request = requestTokens, !contextParts.isEmpty else { return [] }
        var total: Int64 = 0
        for part in contextParts {
            let (sum, overflow) = total.addingReportingOverflow(part.bytes)
            guard !overflow, part.bytes >= 0 else { return [] }
            total = sum
        }
        guard total > 0 else { return [] }
        // Each share is request * bytes / total in full width: bytes <= total, so the quotient
        // is at most the request and fits.
        var shares: [(tokens: Int64, rest: Int64)] = contextParts.map { part in
            let (q, r) = total.dividingFullWidth(request.multipliedFullWidth(by: part.bytes))
            return (q, r)
        }
        var left = request - shares.reduce(Int64(0)) { $0 + $1.tokens }
        let order = shares.indices.sorted {
            shares[$0].rest != shares[$1].rest ? shares[$0].rest > shares[$1].rest : $0 < $1
        }
        for index in order where left > 0 && shares[index].rest > 0 {
            shares[index].tokens += 1
            left -= 1
        }
        return zip(contextParts, shares).map { ($0, $1.tokens) }
    }

    /// The rows of the context split: one per part with estimated tokens, then the newest
    /// answer. Each fraction is a share of the window, or of the tokens in use when they are
    /// more than the window, so the rows never add up to more than the bar. Empty when there is
    /// no split, no context tokens or no window.
    public var contextSplit: [ContextShare] {
        guard let window = contextWindow, window > 0 else { return [] }
        var rows: [(ContextPart.Kind, Int64)] = estimatedTokens().compactMap {
            $0.tokens > 0 ? ($0.part.kind, $0.tokens) : nil
        }
        guard !rows.isEmpty else { return [] }
        if let answer = contextAnswerTokens, answer > 0 { rows.append((.answer, answer)) }
        let inUse = rows.reduce(Int64(0)) { Self.clampedAdd($0, $1.1) }
        let scale = max(window, inUse)
        return rows.map { ContextShare(kind: $0.0, tokens: $0.1, scale: scale) }
    }

    /// The window's free tokens and their share, when the split is shown; 0 when the tokens in
    /// use fill or pass the window.
    public var contextFree: ContextShare? {
        guard let window = contextWindow, window > 0, let used = contextTokens,
            !contextSplit.isEmpty
        else { return nil }
        return ContextShare(kind: .free, tokens: window - min(window, used), scale: window)
    }

    /// The sizes of a `context` event: the eight request parts must all be valid,
    /// else there is no split. `otherBytes` came later: an event without it (runs recorded
    /// before it) still has a split; an event with an invalid one has none.
    private static func parts(_ event: Event) -> [ContextPart] {
        var out: [ContextPart] = []
        for kind in ContextPart.Kind.requestParts {
            if kind == .other, attr(event, TraceKeys.otherBytes) == nil { continue }
            guard let key = kind.key, let bytes = count(event, key) else { return [] }
            out.append(ContextPart(kind: kind, bytes: bytes))
        }
        return out
    }

    // MARK: Reading attrs

    /// Contract section 5: `side` = 1 marks a step of a side call.
    static func isSide(_ event: Event) -> Bool {
        switch attr(event, TraceKeys.side) {
        case .int(let v)?: return v == 1
        case .double(let v)?: return v == 1
        case .string(let s)?: return s == "1"
        case .bool(let b)?: return b
        default: return false
        }
    }

    static func attr(_ event: Event, _ key: String) -> RecordJSON? {
        guard case .object(let map)? = event.attrs else { return nil }
        return map[key]
    }

    /// A non-negative whole number; anything else is ignored.
    private static func count(_ event: Event, _ key: String) -> Int64? {
        switch attr(event, key) {
        case .int(let v)?: return v >= 0 ? v : nil
        case .double(let v)?:
            guard v.isFinite, v >= 0, v < 9.0e18, v == v.rounded() else { return nil }
            return Int64(v)
        default: return nil
        }
    }

    private static func text(_ event: Event, _ key: String) -> String? {
        guard case .string(let s)? = attr(event, key) else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A non-negative decimal, given as text (contract) or as a number.
    private static func money(_ event: Event, _ key: String) -> Double? {
        let value: Double?
        switch attr(event, key) {
        case .string(let s)?: value = Double(s.trimmingCharacters(in: .whitespaces))
        case .double(let v)?: value = v
        case .int(let v)?: value = Double(v)
        default: value = nil
        }
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    // MARK: Sums that never overflow

    static func clampedAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int64.max : sum
    }

    private static func clampedAdd(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? Int.max : sum
    }

    private static func add(_ a: Int64?, _ b: Int64?) -> Int64? {
        guard let b else { return a }
        return clampedAdd(a ?? 0, b)
    }

    private static func add(_ a: Double?, _ b: Double?) -> Double? {
        guard let b else { return a }
        let sum = (a ?? 0) + b
        return sum.isFinite ? sum : Double.greatestFiniteMagnitude
    }
}

/// One part of a request, by kind, with its size in bytes.
public struct ContextPart: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case systemPrompt, tools, mcpTools, userText, agentText, toolCalls, toolResults
        case reminders, other, answer, free

        /// The parts a request's split names, in the order the panel shows them.
        public static let requestParts: [Kind] = [
            .systemPrompt, .tools, .mcpTools, .reminders, .userText, .agentText, .toolCalls,
            .toolResults, .other,
        ]

        public var label: String {
            switch self {
            case .systemPrompt: "System prompt"
            case .tools: "Agent tools"
            case .mcpTools: "MCP tools"
            case .userText: "Your text"
            case .agentText: "Agent text"
            case .toolCalls: "Tool calls"
            case .toolResults: "Tool results"
            case .reminders: "Reminders"
            case .other: "Images and other"
            case .answer: "Latest answer"
            case .free: "Free space"
            }
        }

        /// The event key of the part's bytes; nil for the rows that are not request parts.
        public var key: String? {
            switch self {
            case .systemPrompt: TraceKeys.systemPromptBytes
            case .tools: TraceKeys.toolDefsBytes
            case .mcpTools: TraceKeys.mcpToolDefsBytes
            case .userText: TraceKeys.userTextBytes
            case .agentText: TraceKeys.agentTextBytes
            case .toolCalls: TraceKeys.toolCallsBytes
            case .toolResults: TraceKeys.toolResultsBytes
            case .reminders: TraceKeys.remindersBytes
            case .other: TraceKeys.otherBytes
            case .answer, .free: nil
            }
        }
    }

    public let kind: Kind
    public let bytes: Int64

    public var label: String { kind.label }

    public init(kind: Kind, bytes: Int64) {
        self.kind = kind
        self.bytes = bytes
    }
}

/// A row of the context split: estimated tokens and their share of `scale` (the window, or the
/// tokens in use when they are more).
public struct ContextShare: Sendable, Equatable, Identifiable {
    public let kind: ContextPart.Kind
    public let tokens: Int64
    /// From 0 to 1.
    public let fraction: Double

    public var id: ContextPart.Kind { kind }
    public var label: String { kind.label }

    public init(kind: ContextPart.Kind, tokens: Int64, scale: Int64) {
        self.kind = kind
        self.tokens = max(0, tokens)
        fraction = scale > 0 ? min(1, max(0, Double(max(0, tokens)) / Double(scale))) : 0
    }
}

/// The tokens of the model calls of one part of a run, split as the provider bills them: fresh input, input read
/// from the cache, input written to the cache, and output.
public struct TokenSplit: Sendable, Equatable {
    public var input: Int64 = 0
    public var cacheRead: Int64 = 0
    public var cacheWrite: Int64 = 0
    public var output: Int64 = 0

    public init(input: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0, output: Int64 = 0) {
        self.input = input
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.output = output
    }

    public var total: Int64 {
        [input, cacheRead, cacheWrite, output].reduce(0, SessionUse.clampedAdd)
    }

    /// The part of the input that came from the cache, 0 to 1; nil when there was no input.
    public var cacheHit: Double? {
        let all = [input, cacheRead, cacheWrite].reduce(0, SessionUse.clampedAdd)
        guard all > 0 else { return nil }
        return Double(cacheRead) / Double(all)
    }

    mutating func add(input: Int64?, cacheRead: Int64?, cacheWrite: Int64?, output: Int64?) {
        self.input = SessionUse.clampedAdd(self.input, max(0, input ?? 0))
        self.cacheRead = SessionUse.clampedAdd(self.cacheRead, max(0, cacheRead ?? 0))
        self.cacheWrite = SessionUse.clampedAdd(self.cacheWrite, max(0, cacheWrite ?? 0))
        self.output = SessionUse.clampedAdd(self.output, max(0, output ?? 0))
    }
}

/// The tokens of one turn: the model calls from one prompt of the person to the next.
public struct TurnTokens: Sendable, Equatable, Identifiable {
    /// The prompt's number, from 1. Calls before the first prompt count to turn 1.
    public let turn: Int
    public var split: TokenSplit
    /// The turn's cost at API list prices; nil when none of its calls had a price.
    public var cost: Double?

    public var id: Int { turn }

    public init(turn: Int, split: TokenSplit) {
        self.turn = turn
        self.split = split
    }
}

/// The tokens one model used over a run.
public struct ModelTokens: Sendable, Equatable {
    public let model: String
    public let total: Int64

    public init(model: String, total: Int64) {
        self.model = model
        self.total = total
    }
}

/// How the session panel writes numbers for people.
public enum SessionText {
    public static let notReported = "Not known"
    public static let noTokens = "No tokens reported yet."
    public static let laterVersion = "The agent reported no steps for this run."

    /// "950", "12.4K", "1.2M", "3B".
    public static func compact(_ value: Int64) -> String {
        let units: [(String, Double)] = [("", 1), ("K", 1e3), ("M", 1e6), ("B", 1e9)]
        var index = 0
        var scaled = Double(max(0, value))
        while index < units.count - 1 && scaled >= 1000 {
            scaled /= 1000
            index += 1
        }
        if index == 0 { return "\(Int(scaled))" }
        var rounded = (scaled * 10).rounded() / 10
        if rounded >= 1000, index < units.count - 1 {
            rounded = 1
            index += 1
        }
        let text =
            rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
        return text + units[index].0
    }

    public static func tokens(_ value: Int64) -> String { compact(value) + " tokens" }

    /// "512 B", "1.2 MB".
    public static func bytes(_ value: Int64) -> String { Formatting.byteSize(value) }

    /// "42 s", "3 min 12 s", "1 h 05 min": the one style of the app.
    public static func duration(_ seconds: TimeInterval) -> String {
        Formatting.duration(seconds.isFinite ? min(seconds, 1e9) : 0)
    }

    public static func cost(_ usd: Double) -> String {
        if usd > 0 && usd < 0.01 { return "under $0.01" }
        return String(format: "$%.2f", usd)
    }

    /// "12%", and "under 1%" for a share that is there and is less: "0%" would say it is not.
    public static func percent(_ fraction: Double) -> String {
        if fraction > 0 && fraction < 0.01 { return "under 1%" }
        return "\(Int((min(1, max(0, fraction)) * 100).rounded()))%"
    }
}

/// A line of the session panel: a key and the text of its value.
public struct SessionLine: Sendable, Equatable {
    public let key: String
    public let value: String
    /// True until the value can be known; the panel draws a loading mark.
    public var isLoading = false
    /// False for "Not known", which the panel draws quietly.
    public var isKnown: Bool { value != SessionText.notReported }
}

extension SessionUse {
    /// The lines of the Agent group; a number nobody reported reads "Not known". The model and the
    /// cost have no row then. With no agent number at all there are no lines: the panel
    /// shows one sentence instead (`SessionText.laterVersion`).
    public var agentLines: [SessionLine] {
        guard hasAgentNumbers else { return [] }
        func line(_ key: String, _ value: String?) -> SessionLine {
            SessionLine(key: key, value: value ?? SessionText.notReported)
        }
        var lines = [
            line("Turns", turns.map { String($0) }),
            line("Tool calls", toolCalls.map { String($0) }),
        ]
        if let model { lines.insert(line("Model", ModelName.short(model)), at: 0) }
        if let costUsd { lines.append(line("Cost", SessionText.cost(costUsd))) }
        return lines
    }

    /// The lines of the Tokens group: sums over every model call of the run. A number
    /// no event carried reads "Not known", never 0. No lines while no number is known: the panel
    /// shows one sentence then (`SessionText.noTokens`). No cost is computed here.
    public var tokenLines: [SessionLine] {
        let known = [inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens, totalTokens]
        guard known.contains(where: { $0 != nil }) else { return [] }
        func line(_ key: String, _ value: Int64?) -> SessionLine {
            SessionLine(key: key, value: value.map(SessionText.compact) ?? SessionText.notReported)
        }
        return [
            line("Input", inputTokens),
            line("Output", outputTokens),
            line("Cache read", cacheReadTokens),
            line("Cache write", cacheWriteTokens),
            line("Total", totalTokens),
        ]
    }

    /// One line per model with its total, only when the run used more than one model. A model
    /// shows by its short name; two models of one short name keep their ids, so each
    /// line stays its own.
    public var modelTokenLines: [SessionLine] {
        guard modelTokens.count > 1 else { return [] }
        let names = modelTokens.map { ModelName.short($0.model) }
        return zip(modelTokens, names).map { tokens, name in
            let shared = names.filter { $0 == name }.count > 1
            return SessionLine(
                key: shared
                    ? RunSettingsText.middleCut(tokens.model, limit: ModelName.unknownLimit)
                    : name,
                value: SessionText.compact(tokens.total))
        }
    }

    /// The lines of the Host group. `duration` is the run's duration as text, when known. While the
    /// events load the counts are not 0 but unknown.
    public func hostLines(duration: String?, loading: Bool = false) -> [SessionLine] {
        [
            SessionLine(key: "Requests", value: String(requests), isLoading: loading),
            SessionLine(key: "Blocked", value: String(blocked), isLoading: loading),
            SessionLine(
                key: "Sent", value: SessionText.bytes(bytesSent), isLoading: loading),
            SessionLine(
                key: "Received", value: SessionText.bytes(bytesReceived), isLoading: loading),
            SessionLine(key: "Duration", value: duration ?? SessionText.notReported),
        ]
    }
}
