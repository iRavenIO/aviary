import AviaryKit
import Foundation

/// The use of one agent session, computed from a run's events as `docs/trace-contract.md`
/// section 3 says. It knows no agent. Every agent number is nil when no event reported it; the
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

        for event in events {
            switch event.kind {
            case .user: if !Self.isSide(event) { userCount += 1 }
            case .tool:
                if !EventRows.isToolResult(event) { toolCount += 1 }
            case .context:
                if !Self.isSide(event), newestContext.map({ event.id >= $0.id }) ?? true {
                    newestContext = event
                }
                // Every model call counts, side calls and subagents included (ruling G1).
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
                // Spec is silent: a call that names no model is left out of the per-model lines.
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
        }
        turns = userCount > 0 ? userCount : nil
        toolCalls = toolCount > 0 ? toolCount : nil
        inputTokens = input
        outputTokens = output
        cacheReadTokens = cacheRead
        cacheWriteTokens = cacheWrite
        cachedTokens = Self.add(cacheRead, cacheWrite)
        totalTokens = total
        modelTokens = perModel.map { ModelTokens(model: $0.key, total: $0.value) }
            .sorted { $0.total != $1.total ? $0.total > $1.total : $0.model < $1.model }
        costUsd = cost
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

    private static func clampedAdd(_ a: Int64, _ b: Int64) -> Int64 {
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
    public static let notReported = "Not reported"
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

    /// Decimal units: "512 B", "1.2 MB".
    public static func bytes(_ value: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var scaled = Double(max(0, value))
        var index = 0
        while scaled >= 1000 && index < units.count - 1 {
            scaled /= 1000
            index += 1
        }
        if index == 0 { return "\(Int(scaled)) B" }
        return String(format: "%.1f", scaled) + " " + units[index]
    }

    /// "42s", "3m 12s", "1h 05m".
    public static func duration(_ seconds: TimeInterval) -> String {
        let total = seconds.isFinite ? max(0, Int(min(seconds, 1e9))) : 0
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        let minutes = (total % 3600) / 60
        return "\(total / 3600)h " + (minutes < 10 ? "0" : "") + "\(minutes)m"
    }

    public static func cost(_ usd: Double) -> String {
        if usd > 0 && usd < 0.01 { return "under $0.01" }
        return String(format: "$%.2f", usd)
    }

    public static func percent(_ fraction: Double) -> String {
        "\(Int((min(1, max(0, fraction)) * 100).rounded()))%"
    }
}

/// A line of the session panel: a key and the text of its value.
public struct SessionLine: Sendable, Equatable {
    public let key: String
    public let value: String
}

extension SessionUse {
    /// The lines of the Agent group; a number nobody reported reads "Not reported", except the
    /// cost, whose row is hidden. With no agent number at all there are no lines: the panel
    /// shows one sentence instead (`SessionText.laterVersion`).
    public var agentLines: [SessionLine] {
        guard hasAgentNumbers else { return [] }
        func line(_ key: String, _ value: String?) -> SessionLine {
            SessionLine(key: key, value: value ?? SessionText.notReported)
        }
        var lines = [
            line("Model", model),
            line("Turns", turns.map { String($0) }),
            line("Tool calls", toolCalls.map { String($0) }),
        ]
        if let costUsd { lines.append(line("Cost", SessionText.cost(costUsd))) }
        return lines
    }

    /// The lines of the Tokens group (ruling G1): sums over every model call of the run. A number
    /// no event carried reads "Not reported", never 0. No cost is computed here.
    public var tokenLines: [SessionLine] {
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

    /// One line per model with its total, only when the run used more than one model.
    public var modelTokenLines: [SessionLine] {
        guard modelTokens.count > 1 else { return [] }
        return modelTokens.map { SessionLine(key: $0.model, value: SessionText.compact($0.total)) }
    }

    /// The lines of the Host group. `duration` is the run's duration as text, when known.
    public func hostLines(duration: String?) -> [SessionLine] {
        [
            SessionLine(key: "Requests", value: String(requests)),
            SessionLine(key: "Blocked", value: String(blocked)),
            SessionLine(key: "Sent", value: SessionText.bytes(bytesSent)),
            SessionLine(key: "Received", value: SessionText.bytes(bytesReceived)),
            SessionLine(key: "Duration", value: duration ?? SessionText.notReported),
        ]
    }
}
