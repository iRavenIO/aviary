import Foundation

/// The level of one `auto.<domain>` key (amendment C45, plan `context-plan.md` section 10 B).
public enum AdviceLevel: String, Sendable, Codable, CaseIterable {
    /// Aviary shows data only.
    case off
    /// Aviary shows a suggestion; nothing changes without a click.
    case suggest
    /// As `suggest`, and at the start of a run the daemon may set the run's context size by
    /// itself from the rules on the newest completed run of the same project and agent
    /// (rulings B1 to B5 of `context-stage4-plan.md`). It records the step, and a person can
    /// undo it. The rules themselves still only list.
    case apply
}

/// A domain of advice (plan section 10 C).
public enum AdviceDomain: String, Sendable, Codable, CaseIterable {
    case context, memory, model
}

/// Who gave a suggestion: the rules, or the local model that ordered them (stage 4).
public enum AdviceProvider: String, Sendable, Codable, CaseIterable {
    case rules
    case localModel = "local-model"
}

/// A step of a suggestion, the `result` of an `advisor` event (amendment C45).
public enum AdviceResult: String, Sendable, Codable, CaseIterable {
    case shown, accepted, dismissed, applied, undone, fellBack

    /// The steps a client may report. The others are the daemon's own and are refused from a
    /// client.
    public static let fromClient: Set<AdviceResult> = [.shown, .accepted, .dismissed]
}

/// The closed list of suggestions, one per row of the table in `context-plan.md` section 6.
public enum SuggestionID: String, Sendable, Codable, CaseIterable {
    /// Fixed overhead above the mark for the newest requests.
    case fixedOverhead
    /// The run compacted often within a span of turns.
    case compactsOften
    /// The peak stayed under the mark over a whole run.
    case neverNearLimit
    /// Tool results fill most of the newest request.
    case toolOutputFills
    /// Little of the context is read from the cache.
    case lowCacheReuse
    /// The context passed the warn mark.
    case passedWarnMark
    /// The daemon acted at the act mark (amendment C47): it typed the compact command or put
    /// the run on standby (`applied`), or held back (`fellBack`). No rule gives it as a
    /// suggestion; it only names the daemon's own act in an `advisor` event, so a client may
    /// never report it.
    case passedActMark
    /// The daemon picked the model of a run with model `auto` at its start (amendment C69,
    /// domain `model`). No rule gives it as a suggestion; a client may never report it. The
    /// event names the model and the reason.
    case modelAtStart

    /// The domain of the suggestion: `model` for the model pick, `context` for the others.
    public var domain: AdviceDomain { self == .modelAtStart ? .model : .context }

    /// True for an id that names an act of the daemon, never a suggestion a client shows.
    /// `reportAdviceStep` refuses it.
    public var isDaemonAct: Bool { self == .passedActMark || self == .modelAtStart }
}

/// The closed list of signal names a suggestion or a record may carry. Names and numbers only.
public enum AdviceSignalName: String, Sendable, Codable, CaseIterable {
    case fixedPercent, requests, toolResultsPercent, compactions, turnSpan, peakTokens
    case peakPercent, compactAt, cacheReadPercent, usedTokens, usedPercent, warnAt, actAt
    case markTokens
    /// The context size the daemon set at the start of a run (ruling B4 of
    /// `context-stage4-plan.md`); only in the record of an applied suggestion.
    case appliedSize
}

/// One number that caused a suggestion.
public struct AdviceSignal: Sendable, Equatable, Codable {
    public var name: AdviceSignalName
    public var value: Int64

    public init(_ name: AdviceSignalName, _ value: Int64) {
        self.name = name
        self.value = value
    }
}

/// What a suggestion's button does.
public enum ContextAdviceAction: Sendable, Equatable {
    /// Write `run.context.size` with this number of tokens. It lies inside the agent's range.
    case setContextSize(Int)
    /// Type the agent's own compact command (amendment C45).
    case compactNow
}

/// One suggestion of the rules.
public struct ContextSuggestion: Sendable, Equatable {
    public var id: SuggestionID
    public var signals: [AdviceSignal]
    public var action: ContextAdviceAction?

    public init(id: SuggestionID, signals: [AdviceSignal], action: ContextAdviceAction? = nil) {
        self.id = id
        self.signals = signals
        self.action = action
    }

    /// The value of signal `name`, if the suggestion has it.
    public func signal(_ name: AdviceSignalName) -> Int64? {
        signals.first { $0.name == name }?.value
    }
}

/// The resolved settings the rules read.
public struct ContextAdviceSettings: Sendable, Equatable {
    /// `run.context.size`: `auto` or a number of tokens as text; nil when unknown.
    public var size: String?
    /// The tokens at which the agent compacts (the run's `compactAt`); nil when unknown.
    public var compactAt: Int?
    /// `run.context.warnAt`, a percent of `compactAt`.
    public var warnAt: Int
    /// `run.context.actAt`, a percent of `compactAt`.
    public var actAt: Int
    /// `auto.context`.
    public var level: AdviceLevel
    /// The agent's `context.sizeRange`; nil when the agent has no size control.
    public var sizeRange: ClosedRange<Int>?
    /// Whether the run has ended. "Over a whole run" needs it.
    public var runEnded: Bool

    public init(
        size: String? = nil, compactAt: Int? = nil, warnAt: Int = 70, actAt: Int = 90,
        level: AdviceLevel = .off, sizeRange: ClosedRange<Int>? = nil, runEnded: Bool = false
    ) {
        self.size = size
        self.compactAt = compactAt
        self.warnAt = warnAt
        self.actAt = actAt
        self.level = level
        self.sizeRange = sizeRange
        self.runEnded = runEnded
    }
}

/// The numbers of the table in `context-plan.md` section 6, in one place. "Above" and "under"
/// are strict; "or more" and "after" include the mark.
public enum ContextAdviceTable {
    /// Row 1: fixed overhead (system prompt and tool definitions) above this percent of the
    /// request ...
    public static let fixedOverheadPercent: Int64 = 40
    /// ... for this many of the newest requests that carry sizes, each.
    public static let fixedOverheadRequests = 5
    /// Row 2: this many compactions or more ...
    public static let compactions = 2
    /// ... whose turns differ by at most this many turns.
    public static let compactionTurnSpan = 20
    /// Row 2: the candidate is the compaction size times this factor, capped at the top of the
    /// agent's range.
    public static let sizeStepFactor = 2
    /// Row 3: the peak under this percent of the compaction size over a whole, ended run.
    public static let neverNearPercent: Int64 = 40
    /// Row 4: tool results above this percent of the newest request.
    public static let toolResultsPercent: Int64 = 50
    /// Row 5: cache reads under this percent of the input ...
    public static let cacheReadPercent: Int64 = 20
    /// ... once at least this many requests were made.
    public static let cacheReadAfterRequests = 10
    /// Row 2: a request whose context is under this percent of the request before it counts
    /// as a compaction, also when the agent names no request class.
    public static let compactionDropPercent: Int64 = 50
}

/// The act mark of a run, passed (amendment C47).
public struct ContextActMark: Sendable, Equatable {
    /// The highest context tokens since the last reset.
    public var highestTokens: Int64
    /// The compaction size, or the window when the size is unknown.
    public var markTokens: Int64
    /// `run.context.actAt`.
    public var actAt: Int
    /// The id of the `context` event of the last compaction, 0 before the first: it names
    /// this crossing. A compaction starts a new one.
    public var crossingStart: Int64

    public init(highestTokens: Int64, markTokens: Int64, actAt: Int, crossingStart: Int64) {
        self.highestTokens = highestTokens
        self.markTokens = markTokens
        self.actAt = actAt
        self.crossingStart = crossingStart
    }
}

/// The rules of the context advice: a pure function of a run's events and the resolved
/// settings, so the app and the CLI give the same answer.
///
/// Thresholds and the warn mark look at every request, whatever its class (amendment C44): an
/// agent cannot hold the warn mark back by naming its requests. The class may still count a
/// compaction for `compactsOften`, whose candidate stays inside the agent's range. The "newest" numbers shown to
/// the person (the percent used) come from the newest request whose class is nil or `main` and
/// that is not a side call.
public enum ContextAdvice {
    /// Reads above this are clamped. One request's sums stay under 9 x 2^40 and every product
    /// with a percent under 100 x 9 x 2^40, far inside Int64; sums over many requests saturate.
    static let maxValue: Int64 = 1 << 40

    struct Request {
        let event: Event
        let turn: Int
        let main: Bool
        let compactionClass: Bool
        let contextTokens: Int64?
        let fixedBytes: Int64?
        let toolResultsBytes: Int64?
        let totalBytes: Int64?
        let inputTokens: Int64
        let cacheReadTokens: Int64
        let cacheWriteTokens: Int64
    }

    /// The suggestions for a run. Empty when `auto.context` is `off`. `apply` is read as
    /// `suggest`: this function never acts, it only lists. `applyCandidate` picks what the
    /// daemon may apply.
    public static func suggestions(events: [Event], settings: ContextAdviceSettings)
        -> [ContextSuggestion]
    {
        guard settings.level != .off else { return [] }
        let requests = requests(of: events)
        var out: [ContextSuggestion] = []
        if let s = fixedOverhead(requests) { out.append(s) }
        if let s = compactsOften(requests, settings) { out.append(s) }
        if let s = neverNearLimit(requests, settings) { out.append(s) }
        if let s = toolOutputFills(requests) { out.append(s) }
        if let s = lowCacheReuse(requests) { out.append(s) }
        if let s = passedWarnMark(requests, settings) { out.append(s) }
        return out
    }

    /// Ruling B1 of `context-stage4-plan.md`: the suggestion the daemon may apply at the start
    /// of the next run, and its size. The first of the rules' suggestions whose action sets
    /// the context size to a number inside `settings.sizeRange`. Nil without a range (the
    /// agent has no size control) and when no suggestion sets a size. It reads the rules only,
    /// never a model's order (ruling B6).
    public static func applyCandidate(events: [Event], settings: ContextAdviceSettings)
        -> (suggestion: ContextSuggestion, tokens: Int)?
    {
        guard let range = settings.sizeRange else { return nil }
        for suggestion in suggestions(events: events, settings: settings) {
            if case .setContextSize(let tokens)? = suggestion.action, range.contains(tokens) {
                return (suggestion, tokens)
            }
        }
        return nil
    }

    /// The compactions of a run: the requests of class `compaction` or the drops of the
    /// context, whichever count is higher. Part of the outcome of a record.
    public static func compactionCount(events: [Event]) -> Int {
        compactionTurns(requests(of: events)).count
    }

    /// The highest `contextTokens` of any request of the run, or nil when none has it.
    public static func peakTokens(events: [Event]) -> Int64? {
        requests(of: events).compactMap(\.contextTokens).max()
    }

    // MARK: Rows

    private static func fixedOverhead(_ requests: [Request]) -> ContextSuggestion? {
        let sized = requests.filter { $0.totalBytes.map { $0 > 0 } == true }
        let newest = sized.suffix(ContextAdviceTable.fixedOverheadRequests)
        guard newest.count == ContextAdviceTable.fixedOverheadRequests else { return nil }
        var lowest: Int64 = 100
        for request in newest {
            guard let fixed = request.fixedBytes, let total = request.totalBytes,
                fixed * 100 > ContextAdviceTable.fixedOverheadPercent * total
            else { return nil }
            lowest = min(lowest, fixed * 100 / total)
        }
        return ContextSuggestion(
            id: .fixedOverhead,
            signals: [
                AdviceSignal(.fixedPercent, lowest),
                AdviceSignal(.requests, Int64(newest.count)),
            ])
    }

    private static func compactsOften(_ requests: [Request], _ settings: ContextAdviceSettings)
        -> ContextSuggestion?
    {
        let turns = compactionTurns(requests)
        guard turns.count >= ContextAdviceTable.compactions else { return nil }
        let need = ContextAdviceTable.compactions - 1
        var span: Int?
        for index in need..<turns.count {
            let width = turns[index] - turns[index - need]
            if width <= ContextAdviceTable.compactionTurnSpan { span = min(span ?? width, width) }
        }
        guard let span else { return nil }
        var signals = [
            AdviceSignal(.compactions, Int64(turns.count)), AdviceSignal(.turnSpan, Int64(span)),
        ]
        var action: ContextAdviceAction?
        if let compactAt = settings.compactAt, compactAt > 0 {
            signals.append(AdviceSignal(.compactAt, Int64(compactAt)))
            if let range = settings.sizeRange {
                let (doubled, overflow) = compactAt.multipliedReportingOverflow(
                    by: ContextAdviceTable.sizeStepFactor)
                let candidate = min(overflow ? range.upperBound : doubled, range.upperBound)
                if candidate > compactAt, range.contains(candidate) {
                    action = .setContextSize(candidate)
                }
            }
        }
        return ContextSuggestion(id: .compactsOften, signals: signals, action: action)
    }

    private static func neverNearLimit(_ requests: [Request], _ settings: ContextAdviceSettings)
        -> ContextSuggestion?
    {
        guard settings.runEnded, let compactAt = settings.compactAt, compactAt > 0,
            let peak = requests.compactMap(\.contextTokens).max()
        else { return nil }
        let mark = Int64(min(compactAt, Int(maxValue)))
        guard peak * 100 < ContextAdviceTable.neverNearPercent * mark else { return nil }
        return ContextSuggestion(
            id: .neverNearLimit,
            signals: [
                AdviceSignal(.peakTokens, peak), AdviceSignal(.compactAt, mark),
                AdviceSignal(.peakPercent, peak * 100 / mark),
            ])
    }

    private static func toolOutputFills(_ requests: [Request]) -> ContextSuggestion? {
        guard let newest = requests.last(where: { $0.totalBytes.map { $0 > 0 } == true }),
            let results = newest.toolResultsBytes, let total = newest.totalBytes,
            results * 100 > ContextAdviceTable.toolResultsPercent * total
        else { return nil }
        return ContextSuggestion(
            id: .toolOutputFills,
            signals: [AdviceSignal(.toolResultsPercent, results * 100 / total)],
            action: .compactNow)
    }

    private static func lowCacheReuse(_ requests: [Request]) -> ContextSuggestion? {
        guard requests.count >= ContextAdviceTable.cacheReadAfterRequests else { return nil }
        // Sums over many requests can pass Int64 (review M1): they saturate, and the percent is
        // taken in Double, so no input traps.
        var read: Int64 = 0
        var all: Int64 = 0
        for request in requests {
            read = saturatingSum(read, request.cacheReadTokens)
            all = saturatingSum(
                all, request.inputTokens, request.cacheReadTokens, request.cacheWriteTokens)
        }
        guard all > 0 else { return nil }
        let percent = Double(read) * 100 / Double(all)
        guard percent < Double(ContextAdviceTable.cacheReadPercent) else { return nil }
        return ContextSuggestion(
            id: .lowCacheReuse,
            signals: [
                AdviceSignal(.cacheReadPercent, Int64(percent.rounded(.down))),
                AdviceSignal(.requests, Int64(requests.count)),
            ])
    }

    private static func passedWarnMark(_ requests: [Request], _ settings: ContextAdviceSettings)
        -> ContextSuggestion?
    {
        // The mark is the compaction size; without it the window of the newest request.
        let window =
            settings.compactAt.map { Int64(min($0, Int(maxValue))) }
            ?? requests.last.flatMap { contextWindow($0.event) }
        guard let window, window > 0 else { return nil }
        // Review M2: whether the mark was passed rests on the token numbers of every request,
        // never on the request class, which is the agent's own word.
        let tokens = requests.compactMap(\.contextTokens)
        guard let highest = tokens[warnResetIndex(tokens)...].max(),
            highest * 100 >= Int64(settings.warnAt) * window
        else { return nil }
        let used = requests.last(where: \.main)?.contextTokens ?? highest
        return ContextSuggestion(
            id: .passedWarnMark,
            signals: [
                AdviceSignal(.usedTokens, used), AdviceSignal(.usedPercent, used * 100 / window),
                AdviceSignal(.markTokens, window), AdviceSignal(.warnAt, Int64(settings.warnAt)),
                AdviceSignal(.actAt, Int64(settings.actAt)),
            ],
            action: .compactNow)
    }

    // MARK: The act mark (amendment C47)

    /// Whether the act mark is passed: the rule of the warn mark with `actAt`. The highest
    /// `contextTokens` since the last compaction, of any request class, at or above `actAt`
    /// percent of the compaction size, or of the newest request's window when the size is
    /// unknown. Nil when it is not passed or cannot be told. It gives no suggestion: the daemon
    /// acts on it, at the end of a turn, once per crossing.
    ///
    /// The last compaction is the newest drop of the main conversation: a request that is
    /// main (class absent or `main`, not a side call) and whose context is under
    /// `compactionDropPercent` of the main request before it. Not the warn mark's reset
    /// (`warnResetIndex`): that one ignores a drop that grows back, so after a compaction whose
    /// context grows back to the mark it would still name the old crossing and the daemon would
    /// never act again. Not the `compaction` class either: a label alone never resets the
    /// mark. The highest tokens count every class (amendment C44), so a big request labelled
    /// `subagent` or `side` cannot hold the mark back, and a small one cannot reset it.
    public static func actMark(events: [Event], settings: ContextAdviceSettings)
        -> ContextActMark?
    {
        guard (1...100).contains(settings.actAt) else { return nil }
        let requests = requests(of: events)
        let window =
            settings.compactAt.map { Int64(min(max($0, 0), Int(maxValue))) }
            ?? requests.last.flatMap { contextWindow($0.event) }
        guard let window, window > 0 else { return nil }
        var reset: Int?
        var previous: Int64?
        for index in requests.indices where requests[index].main {
            guard let tokens = requests[index].contextTokens else { continue }
            // Each value is at most 2^40, so the products stay far inside Int64.
            if let previous, previous > 0,
                tokens * 100 < ContextAdviceTable.compactionDropPercent * previous
            {
                reset = index
            }
            previous = tokens
        }
        let since = requests[(reset ?? 0)...]
        guard let highest = since.compactMap(\.contextTokens).max() else { return nil }
        let (left, leftOver) = highest.multipliedReportingOverflow(by: 100)
        let (right, rightOver) = Int64(settings.actAt).multipliedReportingOverflow(by: window)
        guard !leftOver, !rightOver, left >= right else { return nil }
        return ContextActMark(
            highestTokens: highest, markTokens: window, actAt: settings.actAt,
            crossingStart: reset.map { Int64(requests[$0].event.id) } ?? 0)
    }

    // MARK: Reading

    static func requests(of events: [Event]) -> [Request] {
        var turn = 0
        var out: [Request] = []
        for event in events.sorted(by: { $0.id < $1.id }) {
            if event.kind == .user, !isSide(event) {
                turn += 1
                continue
            }
            guard event.kind == .context, case .object(let attrs)? = event.attrs else { continue }
            func int(_ key: String) -> Int64? {
                guard case .int(let v)? = attrs[key] else { return nil }
                return min(max(v, 0), maxValue)
            }
            let fixedKeys = [
                TraceKeys.systemPromptBytes, TraceKeys.toolDefsBytes, TraceKeys.mcpToolDefsBytes,
            ]
            let otherKeys = [
                TraceKeys.userTextBytes, TraceKeys.agentTextBytes, TraceKeys.toolCallsBytes,
                TraceKeys.toolResultsBytes, TraceKeys.remindersBytes,
            ]
            // The sizes come together or not at all (ruling H5); `otherBytes` may be absent.
            let fixedParts = fixedKeys.compactMap(int)
            let otherParts = otherKeys.compactMap(int)
            let sized = fixedParts.count == fixedKeys.count && otherParts.count == otherKeys.count
            let fixed: Int64? = sized ? fixedParts.reduce(0, +) : nil
            let total: Int64? =
                sized
                ? fixedParts.reduce(0, +) + otherParts.reduce(0, +)
                    + (int(TraceKeys.otherBytes) ?? 0) : nil
            let requestClass = event.requestClass
            out.append(
                Request(
                    event: event, turn: turn,
                    main: (requestClass == nil || requestClass == .main) && !isSide(event),
                    compactionClass: requestClass == .compaction,
                    contextTokens: int(TraceKeys.contextTokens), fixedBytes: fixed,
                    toolResultsBytes: sized ? int(TraceKeys.toolResultsBytes) : nil,
                    totalBytes: total, inputTokens: int(TraceKeys.inputTokens) ?? 0,
                    cacheReadTokens: int(TraceKeys.cacheReadTokens) ?? 0,
                    cacheWriteTokens: int(TraceKeys.cacheWriteTokens) ?? 0))
        }
        return out
    }

    /// The indices of the requests that mark a compaction: by class, or (when that finds
    /// fewer) by a drop of the context of a main request to under half of the main request
    /// before it.
    static func compactionIndices(_ requests: [Request]) -> [Int] {
        let byClass = requests.indices.filter { requests[$0].compactionClass }
        var byDrop: [Int] = []
        var previous: Int64?
        for index in requests.indices where requests[index].main {
            guard let tokens = requests[index].contextTokens else { continue }
            if let previous, previous > 0,
                tokens * 100 < ContextAdviceTable.compactionDropPercent * previous
            {
                byDrop.append(index)
            }
            previous = tokens
        }
        return byDrop.count > byClass.count ? byDrop : byClass
    }

    /// Where the warn mark starts again: after the newest real drop of the context, that is
    /// the newest index from which every later request, of any class, stays under
    /// `compactionDropPercent` of the request just before it. 0 when there is none. The class
    /// plays no part (review M2). A short dip that grows back does not reset the mark.
    static func warnResetIndex(_ tokens: [Int64]) -> Int {
        var suffixMax: Int64 = 0
        var index = tokens.count - 1
        while index >= 1 {
            suffixMax = max(suffixMax, tokens[index])
            // Each value is at most 2^40, so the products stay far inside Int64.
            if suffixMax * 100 < ContextAdviceTable.compactionDropPercent * tokens[index - 1] {
                return index
            }
            index -= 1
        }
        return 0
    }

    /// `values` added, clamped to `Int64.max` instead of trapping (review M1).
    static func saturatingSum(_ first: Int64, _ values: Int64...) -> Int64 {
        var sum = first
        for value in values {
            let (next, overflow) = sum.addingReportingOverflow(value)
            sum = overflow ? (value > 0 ? Int64.max : Int64.min) : next
        }
        return sum
    }

    static func compactionTurns(_ requests: [Request]) -> [Int] {
        compactionIndices(requests).map { requests[$0].turn }
    }

    private static func contextWindow(_ event: Event) -> Int64? {
        guard case .object(let attrs)? = event.attrs,
            case .int(let v)? = attrs[TraceKeys.contextWindow], v > 0
        else { return nil }
        return min(v, maxValue)
    }

    private static func isSide(_ event: Event) -> Bool {
        guard case .object(let attrs)? = event.attrs else { return false }
        switch attrs[TraceKeys.side] {
        case .int(let v)?: return v == 1
        case .string(let s)?: return s == "1"
        default: return false
        }
    }
}
