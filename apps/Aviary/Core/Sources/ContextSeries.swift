import AviaryKit
import Foundation

/// The Context tab of a run (rulings X1 to X4 and X7 of `docs/plans/context-plan.md`), as a pure
/// function of the run's events: every `context` event in id order, the newest main request,
/// the full mark, the compactions and whether the run passed the warn and act marks.
///
/// - The meter and the Parts follow the newest main request: `requestClass` nil or `main`, and
///   not a side call. `subagent`, `workflow`, `compaction` and `auxiliary` do not move them.
/// - The warn and act marks look at every request whatever its class (amendment C44): the class
///   is the agent's own word, so it cannot hold a mark back.
public struct ContextSeries: Sendable, Equatable {
    /// Every `context` event of the run, oldest first.
    public let requests: [ContextRequest]
    /// The compactions, oldest first.
    public let compactions: [ContextCompaction]
    /// Where the agent compacts, from the run's first "Run started" event (amendment C45); nil
    /// for an older run or when the daemon did not know it.
    public let compactAt: Int64?
    /// The context size the run started with (`auto` or digits), from the same event.
    public let startSize: String?
    /// The marks, in percent of the full mark.
    public let marks: ContextMarks
    /// The newest main request; nil when the run has none.
    public let newestMain: ContextRequest?
    /// True when some request, of any class, reached the warn mark.
    public let passedWarn: Bool
    /// True when some request, of any class, reached the act mark.
    public let passedAct: Bool
    /// The largest share of its full mark any request reached, of any class; nil with no mark.
    public let peakFraction: Double?
    /// The newest main request's split, read with `SessionUse`; nil when it carried no sizes.
    public let parts: ContextParts?
    /// The fixed overhead share of each main request that carried sizes, oldest first (the
    /// second small chart of ruling X4).
    public let overheadPoints: [ContextOverheadPoint]
    /// The newest main request's event, for the side bar's split by kind.
    public let newestMainEvent: Event?

    public init(events: [Event], marks: ContextMarks = ContextMarks()) {
        self.marks = marks
        var start: Event?
        var contexts: [Event] = []
        for event in events {
            switch event.kind {
            case .context: contexts.append(event)
            case .lifecycle:
                // Only the host writes the start record; the first one with the attribute counts.
                if event.trust == .host,
                    Self.count(event, Self.compactAtKey) != nil
                        || Self.text(event, Self.contextSizeKey) != nil,
                    start.map({ event.id < $0.id }) ?? true
                {
                    start = event
                }
            default: break
            }
        }
        let sorted = Self.isSorted(contexts) ? contexts : contexts.sorted { $0.id < $1.id }
        let compactAt = start.flatMap { Self.count($0, Self.compactAtKey) }.flatMap {
            $0 > 0 ? $0 : nil
        }
        self.compactAt = compactAt
        startSize = start.flatMap { Self.text($0, Self.contextSizeKey) }

        var requests: [ContextRequest] = []
        requests.reserveCapacity(sorted.count)
        var compactions: [ContextCompaction] = []
        var previousMain: Int64?
        var compactionSinceMain = false
        var newestMainEvent: Event?
        var overheadPoints: [ContextOverheadPoint] = []
        for (index, event) in sorted.enumerated() {
            let lane = ContextLane.of(event)
            let request = ContextRequest(
                id: event.id, index: index, ts: event.ts,
                tokens: Self.count(event, TraceKeys.contextTokens),
                window: Self.count(event, TraceKeys.contextWindow).flatMap { $0 > 0 ? $0 : nil },
                requestClass: event.requestClass, lane: lane,
                turn: EventRows.intAttr(event, TraceKeys.turn).flatMap { $0 > 0 ? $0 : nil })
            requests.append(request)
            if event.requestClass == .compaction {
                compactions.append(
                    ContextCompaction(id: event.id, index: index, reason: .compactionRequest))
                compactionSinceMain = true
            }
            guard lane == .main else { continue }
            newestMainEvent = event
            if let overhead = ContextParts(event: event)?.overhead {
                overheadPoints.append(ContextOverheadPoint(index: index, share: overhead.share))
            }
            guard let tokens = request.tokens else { continue }
            // A drop of more than half between two main requests: tokens * 2 < previous.
            if let previous = previousMain, previous > 0, tokens <= (previous - 1) / 2,
                !compactionSinceMain
            {
                compactions.append(ContextCompaction(id: event.id, index: index, reason: .drop))
            }
            previousMain = tokens
            compactionSinceMain = false
        }
        self.requests = requests
        self.compactions = compactions
        self.overheadPoints = overheadPoints
        let newest = newestMainEvent.flatMap { event in requests.last { $0.id == event.id } }
        newestMain = newest
        parts = newestMainEvent.flatMap(ContextParts.init(event:))
        self.newestMainEvent = newestMainEvent

        // The marks look at every request whatever its class.
        let fallbackWindow = newest?.window ?? requests.last { $0.window != nil }?.window
        var warn = false
        var act = false
        var peak: Double?
        for request in requests {
            guard let tokens = request.tokens,
                let mark = compactAt ?? request.window ?? fallbackWindow, mark > 0
            else { continue }
            if !warn, Self.reaches(tokens, percent: marks.warnAt, of: mark) { warn = true }
            if !act, Self.reaches(tokens, percent: marks.actAt, of: mark) { act = true }
            let share = Double(tokens) / Double(mark)
            peak = max(peak ?? 0, share)
        }
        passedWarn = warn
        passedAct = act
        peakFraction = peak
    }

    /// True when the run has at least one `context` event.
    public var hasEvents: Bool { !requests.isEmpty }

    /// The size the meter fills to: the run's `compactAt`, else the newest main request's
    /// window. Nil when neither is known.
    public var fullMark: Int64? { compactAt ?? newestMain?.window }

    /// The tokens of the newest main request; nil when it reported none.
    public var tokens: Int64? { newestMain?.tokens }

    /// The newest main request's share of the full mark, from 0 to 1; nil when unknown.
    public var fraction: Double? {
        guard let used = tokens, let mark = fullMark, mark > 0 else { return nil }
        return min(1, max(0, Double(used) / Double(mark)))
    }

    /// The level of the newest main request against the marks.
    public var level: ContextLevel {
        guard let used = tokens, let mark = fullMark, mark > 0 else { return .normal }
        if Self.reaches(used, percent: marks.actAt, of: mark) { return .act }
        if Self.reaches(used, percent: marks.warnAt, of: mark) { return .warn }
        return .normal
    }

    /// The main requests with tokens, for the main line of the chart.
    public var mainPoints: [ContextRequest] {
        requests.filter { $0.lane == .main && $0.tokens != nil }
    }

    /// The subagent and workflow requests with tokens, drawn apart from the main line.
    public var subagentPoints: [ContextRequest] {
        requests.filter { $0.lane == .subagent && $0.tokens != nil }
    }

    /// The top of the chart: the full mark or the largest request, at least 1.
    public var chartTop: Int64 {
        var top = max(Int64(1), fullMark ?? 1)
        for request in requests { if let t = request.tokens, t > top { top = t } }
        return top
    }

    /// The tokens of a mark in percent of the full mark; nil without a full mark.
    public func markTokens(percent: Int) -> Int64? {
        guard let mark = fullMark else { return nil }
        let (q, _) = Int64(100).dividingFullWidth(mark.multipliedFullWidth(by: Int64(percent)))
        return q
    }

    // MARK: Reading

    /// The attributes of the "Run started" event (amendment C45).
    static let compactAtKey = "compactAt"
    static let contextSizeKey = "contextSize"

    /// tokens * 100 >= percent * mark, in full width so that no value overflows.
    static func reaches(_ tokens: Int64, percent: Int, of mark: Int64) -> Bool {
        let left = tokens.multipliedFullWidth(by: 100)
        let right = mark.multipliedFullWidth(by: Int64(max(0, percent)))
        return left.high != right.high ? left.high > right.high : left.low >= right.low
    }

    private static func isSorted(_ events: [Event]) -> Bool {
        zip(events, events.dropFirst()).allSatisfy { $0.id < $1.id }
    }

    /// A non-negative whole number; anything else is ignored.
    static func count(_ event: Event, _ key: String) -> Int64? {
        switch SessionUse.attr(event, key) {
        case .int(let v)?: return v >= 0 ? v : nil
        case .double(let v)?:
            guard v.isFinite, v >= 0, v < 9.0e18, v == v.rounded() else { return nil }
            return Int64(v)
        default: return nil
        }
    }

    static func text(_ event: Event, _ key: String) -> String? {
        guard case .string(let s)? = SessionUse.attr(event, key) else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.count > 16 ? nil : trimmed
    }
}

/// Which line of the chart a request belongs to.
public enum ContextLane: Sendable, Equatable {
    /// No class or `main`, and not a side call: the meter and the main line.
    case main
    /// `subagent` or `workflow`: drawn apart.
    case subagent
    /// `compaction`, `auxiliary` or a side call: not drawn; a compaction is marked.
    case other

    static func of(_ event: Event) -> ContextLane {
        if SessionUse.isSide(event) { return .other }
        switch event.requestClass {
        case nil, .main?: return .main
        case .subagent?, .workflow?: return .subagent
        case .compaction?, .auxiliary?: return .other
        }
    }
}

/// One `context` event of the series.
public struct ContextRequest: Sendable, Equatable, Identifiable {
    /// The event's id.
    public let id: Int
    /// The place in the series, from 0: the chart's x.
    public let index: Int
    public let ts: EpochMicroseconds
    public let tokens: Int64?
    public let window: Int64?
    public let requestClass: RequestClass?
    public let lane: ContextLane
    /// The turn the event names, when it names one above 0.
    public var turn: Int? = nil
}

/// The fixed overhead share of one main request, for the small chart of ruling X4.
public struct ContextOverheadPoint: Sendable, Equatable {
    /// The place in the series: the same x as the main chart.
    public let index: Int
    /// From 0 to 1.
    public let share: Double
}

/// What the main line does over the run, for the line of words of ruling X4.
public enum ContextTrend: Sendable, Equatable {
    /// No main request with tokens.
    case none
    /// One main request with tokens.
    case single
    /// The change per step is under `steadyTokens` either way.
    case steady
    /// About this many tokens more (or fewer, when negative) per step. `perTurn` is false when
    /// the requests name no turns and the step is a request.
    case changes(tokens: Int64, perTurn: Bool)

    /// Spec is silent: a change under this many tokens a step counts as steady.
    public static let steadyTokens: Int64 = 1_000

    /// The trend of the main requests since the last compaction (all of them when fewer than
    /// two came after it). With turns, the last request of each turn counts, so a turn with many
    /// tool calls is one step.
    public static func of(_ series: ContextSeries) -> ContextTrend {
        let points = series.mainPoints
        let lastCompaction = series.compactions.map(\.index).max() ?? -1
        var segment = points.filter { $0.index >= lastCompaction }
        if segment.count < 2 { segment = points }
        guard let first = segment.first?.tokens else { return .none }
        guard segment.count > 1, let last = segment.last?.tokens else { return .single }
        var perTurn: [(turn: Int, tokens: Int64)] = []
        if segment.allSatisfy({ $0.turn != nil }) {
            for point in segment {
                guard let turn = point.turn, let tokens = point.tokens else { continue }
                if let lastTurn = perTurn.last?.turn, lastTurn == turn {
                    perTurn[perTurn.count - 1].tokens = tokens
                } else {
                    perTurn.append((turn, tokens))
                }
            }
        }
        let change: Int64
        let byTurn: Bool
        if perTurn.count > 1, let a = perTurn.first, let b = perTurn.last, b.turn > a.turn {
            change = clampedDifference(b.tokens, a.tokens) / Int64(b.turn - a.turn)
            byTurn = true
        } else {
            change = clampedDifference(last, first) / Int64(segment.count - 1)
            byTurn = false
        }
        if change.magnitude < steadyTokens.magnitude { return .steady }
        return .changes(tokens: change, perTurn: byTurn)
    }

    private static func clampedDifference(_ a: Int64, _ b: Int64) -> Int64 {
        let (d, overflow) = a.subtractingReportingOverflow(b)
        return overflow ? (a > b ? .max : .min + 1) : d
    }
}

/// A compaction of the context.
public struct ContextCompaction: Sendable, Equatable, Identifiable {
    public enum Reason: Sendable, Equatable {
        /// A main request with less than half the tokens of the one before.
        case drop
        /// A request the agent named `compaction`.
        case compactionRequest
    }

    /// The event the mark sits on.
    public let id: Int
    public let index: Int
    public let reason: Reason
}

/// How full the context is against the marks.
public enum ContextLevel: Sendable, Equatable {
    case normal, warn, act
}

/// The warn and act marks in percent, from the settings rows; the defaults of amendment C45
/// when a row is missing or not a number.
public struct ContextMarks: Sendable, Equatable {
    public static let defaultWarnAt = ProjectSettingLimits.contextWarnAtDefault
    public static let defaultActAt = ProjectSettingLimits.contextActAtDefault

    public let warnAt: Int
    public let actAt: Int

    public init(warnAt: Int = ContextMarks.defaultWarnAt, actAt: Int = ContextMarks.defaultActAt) {
        self.warnAt = min(100, max(0, warnAt))
        self.actAt = min(100, max(0, actAt))
    }

    public init(rows: [RunSettingRow]) {
        func value(_ key: RunSettingKey) -> Int? {
            rows.first { $0.key == key.rawValue }?.value.flatMap {
                Int($0.trimmingCharacters(in: .whitespaces))
            }
        }
        self.init(
            warnAt: value(.contextWarnAt) ?? Self.defaultWarnAt,
            actAt: value(.contextActAt) ?? Self.defaultActAt)
    }
}

/// The Parts of the newest main request (ruling X7), and its fixed overhead (ruling X3). The
/// sizes are bytes, so every share and token count here is an estimate.
public struct ContextParts: Sendable, Equatable {
    public let rows: [ContextPartRow]
    /// System prompt, agent tool definitions and MCP tool definitions together.
    public let overhead: ContextOverhead

    /// Nil when the event carried no valid split (an older run).
    public init?(event: Event) {
        let use = SessionUse(events: [event])
        guard !use.contextParts.isEmpty else { return nil }
        var total: Int64 = 0
        for part in use.contextParts {
            let (sum, overflow) = total.addingReportingOverflow(part.bytes)
            guard !overflow else { return nil }
            total = sum
        }
        let estimated = use.estimatedTokens()
        let servers = event.mcpServers
        rows = use.contextParts.map { part in
            let tokens = estimated.first { $0.part.kind == part.kind }?.tokens
            return ContextPartRow(
                kind: part.kind, bytes: part.bytes, share: Self.share(part.bytes, of: total),
                aboutTokens: tokens,
                servers: part.kind == .mcpTools
                    ? servers.map {
                        ContextServerRow(
                            name: $0.server, tools: $0.tools, bytes: $0.bytes,
                            share: Self.share($0.bytes, of: total))
                    } : [])
        }
        var fixed: Int64 = 0
        var fixedTokens: Int64?
        for row in rows where ContextOverhead.kinds.contains(row.kind) {
            fixed = Int64.addingClamped(fixed, row.bytes)
            if let t = row.aboutTokens { fixedTokens = Int64.addingClamped(fixedTokens ?? 0, t) }
        }
        overhead = ContextOverhead(
            bytes: fixed, totalBytes: total, share: Self.share(fixed, of: total),
            aboutTokens: fixedTokens)
    }

    static func share(_ part: Int64, of total: Int64) -> Double {
        total > 0 ? min(1, max(0, Double(max(0, part)) / Double(total))) : 0
    }
}

/// One row of the Parts: a part of the request with its bytes and share of the request.
public struct ContextPartRow: Sendable, Equatable, Identifiable {
    public let kind: ContextPart.Kind
    public let bytes: Int64
    /// The share of the request's bytes, from 0 to 1.
    public let share: Double
    /// The share times the request's tokens; nil when the tokens are not known.
    public let aboutTokens: Int64?
    /// The MCP servers, under the MCP row only (amendment C44).
    public let servers: [ContextServerRow]

    public var id: ContextPart.Kind { kind }
    public var label: String { kind.label }
}

/// One MCP server under the MCP row, as the agent named it (for display only).
public struct ContextServerRow: Sendable, Equatable, Identifiable {
    public let name: String
    public let tools: Int64
    public let bytes: Int64
    /// The share of the request's bytes, from 0 to 1.
    public let share: Double

    public var id: String { name }
}

/// The fixed overhead (ruling X3): paid on every request.
public struct ContextOverhead: Sendable, Equatable {
    /// The parts that count as fixed.
    public static let kinds: Set<ContextPart.Kind> = [.systemPrompt, .tools, .mcpTools]

    public let bytes: Int64
    public let totalBytes: Int64
    /// From 0 to 1.
    public let share: Double
    public let aboutTokens: Int64?
}

extension Int64 {
    fileprivate static func addingClamped(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }
}

/// The words of the Context tab.
public enum ContextTabText {
    public static let now = "Now"
    public static let overTime = "Over time"
    public static let parts = "Parts"
    public static let suggestions = "Suggestions"
    public static let settings = "Settings"
    public static let empty = "This run has no context measurements yet."
    public static let loading = "Reading the run's events…"
    public static let notMeasured = "Not measured for this request."
    public static let notMeasuredLong =
        "The sizes of the parts were not measured for this request. Runs recorded before this "
        + "version have none."
    public static let noFullMark = "The size of the window is not known."
    public static let estimated = "Estimated from the size of each part."
    public static let overheadTitle = "Fixed overhead"
    public static let overheadMeaning =
        "Paid on every request. The rest grows with the conversation."
    public static let subagentNote = "Subagent requests are drawn below the main line."
    public static let settingsNote =
        "Saved for the project. They hold from the next start or Resume."
    public static let settingsUnavailable =
        "The settings are not available because the daemon is not reachable."
    public static let unavailableReason = "Not available in this version."
    public static let unavailableShort = "not available in this version"
    public static let noSizeControl = "This agent takes no context size setting."
    public static let auto = "Auto"
    public static let suggestionsPlaceholder = "No suggestions yet."
    public static let overheadChart = "Fixed overhead share per request"
    public static let overheadChartEmpty =
        "The fixed overhead was not measured for these requests."

    /// The words of the overhead chart for VoiceOver: "Newest 42%, lowest 30%, highest 55%."
    public static func overheadChartLabel(_ series: ContextSeries) -> String {
        let shares = series.overheadPoints.map(\.share)
        guard let newest = shares.last, let low = shares.min(), let high = shares.max() else {
            return overheadChartEmpty
        }
        func pct(_ v: Double) -> String { "\(Int((min(1, max(0, v)) * 100).rounded()))%" }
        return "Newest \(pct(newest)), lowest \(pct(low)), highest \(pct(high))."
    }

    /// The line of words of ruling X4: "Grows about 8.1K tokens a turn, compacted 2 times."
    public static func trend(_ series: ContextSeries) -> String {
        let compacted = series.compactions.count
        let tail =
            compacted == 0 ? "" : ", compacted \(compacted) time" + (compacted == 1 ? "" : "s")
        switch ContextTrend.of(series) {
        case .none: return "No main requests yet."
        case .single: return "One main request so far" + tail + "."
        case .steady: return "Holds steady" + tail + "."
        case .changes(let tokens, let perTurn):
            let step = perTurn ? "a turn" : "a request"
            let verb = tokens < 0 ? "Shrinks" : "Grows"
            return "\(verb) about \(SessionText.tokens(Int64(tokens.magnitude))) \(step)" + tail
                + "."
        }
    }

    /// "48K of 400K tokens".
    public static func detail(tokens: Int64, of mark: Int64) -> String {
        "\(SessionText.compact(tokens)) of \(SessionText.tokens(mark))"
    }

    /// Where the full mark comes from.
    public static func markSource(compactAt: Int64?, window: Int64?) -> String? {
        switch (compactAt, window) {
        case (let c?, let w?):
            "The agent compacts at \(SessionText.compact(c)); the window is \(SessionText.tokens(w))."
        case (let c?, nil): "The agent compacts at \(SessionText.tokens(c))."
        case (nil, let w?):
            "The window is \(SessionText.tokens(w)). Where the agent compacts is not known for this run."
        case (nil, nil): nil
        }
    }

    public static func marks(_ marks: ContextMarks) -> String {
        "Warn at \(marks.warnAt)%, act at \(marks.actAt)%"
    }

    public static func passed(_ series: ContextSeries) -> String? {
        if series.passedAct { return "This run reached the act mark." }
        if series.passedWarn { return "This run reached the warn mark." }
        return nil
    }

    /// "12 requests, compacted 2 times".
    public static func summary(_ series: ContextSeries) -> String {
        let main = series.mainPoints.count
        var parts = ["\(main) main request" + (main == 1 ? "" : "s")]
        let sub = series.subagentPoints.count
        if sub > 0 { parts.append("\(sub) subagent request" + (sub == 1 ? "" : "s")) }
        let compacted = series.compactions.count
        parts.append(
            compacted == 0
                ? "no compaction" : "compacted \(compacted) time" + (compacted == 1 ? "" : "s"))
        return parts.joined(separator: ", ")
    }

    /// The spoken summary of the chart.
    public static func chartLabel(_ series: ContextSeries) -> String {
        var text = summary(series)
        if let peak = series.peakFraction {
            text += ", peak \(SessionText.percent(peak)) of the full mark"
        }
        return text
    }

    /// "5 tools, 12.0 KB, 8%".
    public static func server(_ row: ContextServerRow) -> String {
        "\(row.tools) tool" + (row.tools == 1 ? "" : "s") + ", \(SessionText.bytes(row.bytes)), "
            + SessionText.percent(row.share)
    }

    /// The size setting as words: "Auto" or "400K tokens".
    public static func size(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return RunSettingsText.notSet }
        if text == ProjectSettingLimits.contextSizeAuto { return auto }
        if let n = Int64(text) { return SessionText.tokens(n) }
        return RunSettingsText.middleCut(text, limit: 32)
    }
}
