import AviaryKit
import Foundation

/// What `aviary context <run>` prints (plan `docs/plans/context-plan.md`, rulings X2, X3, X8
/// and X9), computed from a run's events alone. A pure value: no daemon, no clock, no file.
///
/// Kept small and in one place on purpose: a shared function will replace it later, so the
/// command reads only the properties below.
struct ContextReading: Sendable, Equatable {
    /// The default marks of `run.context.warnAt` and `run.context.actAt` (amendment C45).
    static let defaultWarnAt = 70
    static let defaultActAt = 90

    /// One part of the newest main request: its bytes, its share of all parts and its tokens
    /// estimated from that share (ruling X2: the split is measured in bytes).
    struct Part: Sendable, Equatable {
        var name: String
        var bytes: Int64
        /// Percent of the bytes of all parts, rounded to the nearest whole number.
        var percent: Int
        /// The share of the bytes times the request's input tokens, rounded down.
        var tokens: Int64
    }

    /// The parts and the names the CLI and its JSON use, in a fixed order, with their keys.
    static let partKeys: [(name: String, key: String)] = [
        ("systemPrompt", TraceKeys.systemPromptBytes),
        ("toolDefinitions", TraceKeys.toolDefsBytes),
        ("mcpToolDefinitions", TraceKeys.mcpToolDefsBytes),
        ("userText", TraceKeys.userTextBytes),
        ("agentText", TraceKeys.agentTextBytes),
        ("toolCalls", TraceKeys.toolCallsBytes),
        ("toolResults", TraceKeys.toolResultsBytes),
        ("reminders", TraceKeys.remindersBytes),
        ("other", TraceKeys.otherBytes),
    ]

    /// The parts of the fixed overhead (ruling X3): paid on every request.
    static let fixedParts: Set<String> = [
        "systemPrompt", "toolDefinitions", "mcpToolDefinitions", "reminders",
    ]

    /// The number of `context` events of any class.
    var requests = 0
    /// The number of them whose class is absent or `main`.
    var mainRequests = 0
    var model: String?
    /// The tokens in the context of the newest main request.
    var tokens: Int64?
    /// The window that request reported.
    var window: Int64?
    /// The run's compaction size from its first "Run started" event, when known.
    var compactAt: Int64?
    /// The run's context size setting from the same event (`auto` or a number, as text).
    var contextSize: String?
    var warnAt: Int
    var actAt: Int
    /// True when any request of any class reached the warn mark (ruling X8; the class is the
    /// agent's own word, so no request is left out).
    var passedWarn = false
    var passedAct = false
    /// Compactions seen: a request of class `compaction`, or a drop of more than half between
    /// two main requests with no compaction request between them.
    var compactions = 0
    /// Empty when the newest main request carried no valid split (older runs).
    var parts: [Part] = []
    var mcpServers: [MCPServerUse] = []

    /// The full mark: the compaction size when known, else the window.
    var fullMark: Int64? {
        if let compactAt, compactAt > 0 { return compactAt }
        if let window, window > 0 { return window }
        return nil
    }

    /// The tokens as a percent of the full mark, rounded down; nil without both.
    var percent: Int? {
        guard let tokens, let mark = fullMark else { return nil }
        return Self.percent(tokens, of: mark)
    }

    /// The fixed overhead: its bytes, percent and estimated tokens; nil without parts.
    var fixedOverhead: Part? {
        let fixed = parts.filter { Self.fixedParts.contains($0.name) }
        guard !fixed.isEmpty else { return nil }
        // The sums cannot overflow: `parts` is empty when the bytes of all parts do.
        let bytes = fixed.reduce(Int64(0)) { $0 + $1.bytes }
        let all = parts.reduce(Int64(0)) { $0 + $1.bytes }
        return Part(
            name: "fixedOverhead", bytes: bytes, percent: Self.roundedPercent(bytes, of: all),
            tokens: fixed.reduce(Int64(0)) { $0 + $1.tokens })
    }

    init(events: [Event], warnAt: Int = defaultWarnAt, actAt: Int = defaultActAt) {
        self.warnAt = warnAt
        self.actAt = actAt
        var newestMain: Event?
        var lastMainTokens: Int64?
        var compactionSinceMain = false
        var marked: [(tokens: Int64, window: Int64?)] = []
        for event in events.sorted(by: { $0.id < $1.id }) {
            if event.kind == .lifecycle, event.trust == .host, compactAt == nil,
                contextSize == nil
            {
                // Only the daemon's own event; the first one that names them.
                compactAt = Self.count(event, "compactAt")
                if case .object(let attrs)? = event.attrs,
                    case .string(let size)? = attrs["contextSize"]
                {
                    contextSize = size
                }
            }
            guard event.kind == .context else { continue }
            requests += 1
            let used = Self.count(event, TraceKeys.contextTokens)
            if let used { marked.append((used, Self.count(event, TraceKeys.contextWindow))) }
            switch event.requestClass {
            case nil, .main?:
                mainRequests += 1
                newestMain = event
                if let used {
                    // More than half: used * 2 < last, written so it cannot overflow.
                    if let last = lastMainTokens, !compactionSinceMain, used < last - used {
                        compactions += 1
                    }
                    lastMainTokens = used
                    compactionSinceMain = false
                }
            case .compaction?:
                compactions += 1
                compactionSinceMain = true
            default:
                break
            }
        }
        // Every class counts against the marks; the full mark is the run's compaction size,
        // else the request's own window.
        for (used, window) in marked {
            let run = compactAt.flatMap { $0 > 0 ? $0 : nil }
            guard let mark = run ?? window.flatMap({ $0 > 0 ? $0 : nil }),
                let share = Self.percent(used, of: mark)
            else { continue }
            if share >= warnAt { passedWarn = true }
            if share >= actAt { passedAct = true }
        }
        guard let newestMain else { return }
        model = Self.text(newestMain, TraceKeys.model)
        tokens = Self.count(newestMain, TraceKeys.contextTokens)
        window = Self.count(newestMain, TraceKeys.contextWindow)
        parts = Self.parts(newestMain)
        mcpServers = newestMain.mcpServers
    }

    /// `part` as a percent of `whole`, rounded down; nil when `whole` is not above zero.
    static func percent(_ part: Int64, of whole: Int64) -> Int? {
        guard whole > 0, part >= 0 else { return nil }
        // A quotient beyond Int64 would trap: such a share is shown as the largest number.
        if part / whole >= Int64.max / 100 { return Int.max }
        let (high, low) = part.multipliedFullWidth(by: 100)
        let (quotient, _) = whole.dividingFullWidth((high, low))
        return quotient > Int64(Int.max) ? Int.max : Int(quotient)
    }

    /// The nine sizes (the first eight in runs recorded before `otherBytes`), or none when any
    /// is missing or negative. Tokens are estimated from the request's input tokens: input,
    /// cache read and cache write (ruling X2).
    private static func parts(_ event: Event) -> [Part] {
        var sizes: [(String, Int64)] = []
        for (name, key) in partKeys {
            guard let bytes = count(event, key) else {
                if name == "other" { continue }
                return []
            }
            sizes.append((name, bytes))
        }
        var total: Int64 = 0
        for (_, bytes) in sizes {
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            if overflow { return [] }
            total = sum
        }
        guard total > 0 else { return [] }
        var input: Int64 = 0
        for key in [TraceKeys.inputTokens, TraceKeys.cacheReadTokens, TraceKeys.cacheWriteTokens] {
            let (sum, overflow) = input.addingReportingOverflow(count(event, key) ?? 0)
            input = overflow ? Int64.max : sum
        }
        return sizes.map { name, bytes in
            // bytes <= total, so the quotient is at most `input` and fits.
            let (share, _) = total.dividingFullWidth(input.multipliedFullWidth(by: bytes))
            return Part(
                name: name, bytes: bytes, percent: roundedPercent(bytes, of: total), tokens: share)
        }
    }

    /// `part` as a percent of `whole`, rounded to the nearest whole number (for display).
    static func roundedPercent(_ part: Int64, of whole: Int64) -> Int {
        guard whole > 0 else { return 0 }
        return Int((Double(part) * 100 / Double(whole)).rounded())
    }

    /// A whole number from 0 in `attrs[key]`, or nil.
    static func count(_ event: Event, _ key: String) -> Int64? {
        guard case .object(let attrs)? = event.attrs else { return nil }
        switch attrs[key] {
        case .int(let value)?: return value >= 0 ? value : nil
        case .double(let value)?:
            guard value >= 0, value < 9.0e18, value.rounded() == value else { return nil }
            return Int64(value)
        default: return nil
        }
    }

    private static func text(_ event: Event, _ key: String) -> String? {
        guard case .object(let attrs)? = event.attrs, case .string(let value)? = attrs[key] else {
            return nil
        }
        return value
    }
}
