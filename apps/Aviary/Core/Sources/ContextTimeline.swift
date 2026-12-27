import AviaryKit
import Foundation

/// One band of the stacked chart: a part of the request, or the whole request when its parts
/// were not measured.
public enum ContextBand: Hashable, Sendable {
    case part(ContextPart.Kind)
    /// The request's tokens when no split is known.
    case unsplit

    public var label: String {
        switch self {
        case .part(let kind): kind.label
        case .unsplit: ContextTimelineText.unsplit
        }
    }

    /// The stacking order: the parts in the order of the Parts list, the unsplit band last.
    static func order(_ band: ContextBand) -> Int {
        switch band {
        case .part(let kind): ContextPart.Kind.requestParts.firstIndex(of: kind) ?? 100
        case .unsplit: 101
        }
    }
}

public struct ContextBandValue: Sendable, Equatable {
    public let band: ContextBand
    public let tokens: Int64
}

/// One main request of the chart.
public struct ContextTimelinePoint: Sendable, Equatable, Identifiable {
    /// The event's id.
    public let id: Int
    /// The place among the main requests with tokens, from 0: the chart's x.
    public let ordinal: Int
    public let turn: Int?
    public let tokens: Int64
    /// Tokens the last request of the previous turn already had, capped at `tokens`; after a
    /// compaction, the compacted context. Nil when the series names no turns.
    public let earlier: Int64?
    /// The bands, in stacking order; they add up to `tokens`.
    public let bands: [ContextBandValue]
    public let input: Int64?
    public let cacheRead: Int64?
    public let cacheWrite: Int64?
    /// True for the first main request after a compaction.
    public let afterCompaction: Bool

    /// The tokens this turn added; nil when `earlier` is.
    public var added: Int64? { earlier.map { tokens - $0 } }

    public func tokens(of band: ContextBand) -> Int64 {
        bands.first { $0.band == band }?.tokens ?? 0
    }
}

public struct ContextTurnLine: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable { case main, subagent, compaction }

    public let id: String
    public let kind: Kind
    /// How many model calls the line stands for (the main line sums the turn's calls).
    public let requests: Int
    /// The context size: for the main line, the turn's last request.
    public let tokens: Int64?
    /// Sums over the line's requests; nil when none reported it.
    public let cacheRead: Int64?
    public let cacheWrite: Int64?
    /// From 0 to 1; nil for a subagent (own context), a compaction, or without turns.
    public let earlierShare: Double?
    /// The subagent call this request was linked to; nil for other lines or no link.
    public var name: String? = nil
}

/// A turn of the list. `turn` is nil when the run names no turns: one row holds everything.
public struct ContextTurnRow: Sendable, Equatable, Identifiable {
    /// The place of the group in the run, from 0. A turn number can come back (a subagent
    /// request may name an older turn), so the turn is not an id.
    public let id: Int
    public let turn: Int?
    public let lines: [ContextTurnLine]
}

/// One band of one request, for the stacked chart; built once with the timeline.
public struct ContextBandRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let x: Double
    public let band: ContextBand
    public let label: String
    public let tokens: Double
}

/// The over-time view of the Context tab as a pure function of a `ContextSeries`:
/// stacked bands, earlier turns against this turn, cache per request and the turns list.
public struct ContextTimeline: Sendable, Equatable {
    public let points: [ContextTimelinePoint]
    /// Every point at every band, in stacking order, for the chart.
    public let bandRows: [ContextBandRow]
    /// The bands any point uses, in stacking order.
    public let bands: [ContextBand]
    /// Where each compaction sits on the chart's x: between two points, at `ordinal - 0.5`.
    public let compactionMarks: [Double]
    /// The first point of each turn: (ordinal, turn).
    public let turnStarts: [(ordinal: Int, turn: Int)]
    /// Newest turn first.
    public let turns: [ContextTurnRow]
    /// The top of the y axis: the largest request or the full mark.
    public let top: Int64
    public let fullMark: Int64?
    /// Where the agent compacts, when the run says; the full mark's source.
    public let compactAt: Int64?

    public static func == (a: ContextTimeline, b: ContextTimeline) -> Bool {
        a.points == b.points && a.bands == b.bands && a.compactionMarks == b.compactionMarks
            && a.turns == b.turns && a.top == b.top && a.fullMark == b.fullMark
            && a.turnStarts.map(\.ordinal) == b.turnStarts.map(\.ordinal)
            && a.turnStarts.map(\.turn) == b.turnStarts.map(\.turn)
    }

    /// `subagentNames` names a subagent request by its event id (`SubagentLinks.names`).
    public init(series: ContextSeries, subagentNames: [Int: String] = [:]) {
        let requests = series.requests
        // The turn of each request: its own, else the turn of the request before it.
        var effective: [Int?] = []
        var current: Int?
        for request in requests {
            if let turn = request.turn { current = turn }
            effective.append(request.turn ?? current)
        }

        // The compactions by place; a main request at or after one is "after a compaction".
        let compactionIndexes = series.compactions.map(\.index).sorted()
        var nextCompaction = 0
        // Stays true across main requests that carry no tokens, until a point is drawn.
        var pending = false

        var points: [ContextTimelinePoint] = []
        var starts: [(ordinal: Int, turn: Int)] = []
        var previousTurnEnd: Int64 = 0
        var turnTotal: Int64 = 0
        var lastTurn: Int?
        var pointOfRequest: [Int: Int] = [:]
        var indexOfPoint: [Int: Int] = [:]
        for request in requests where request.lane == .main {
            while nextCompaction < compactionIndexes.count,
                compactionIndexes[nextCompaction] <= request.index
            {
                nextCompaction += 1
                pending = true
            }
            // A request with no tokens draws nothing; the compaction waits for the next one.
            guard let tokens = request.tokens else { continue }
            let after = pending
            pending = false
            let turn = effective[request.index]
            if let turn, turn != lastTurn {
                if lastTurn != nil { previousTurnEnd = turnTotal }
                starts.append((points.count, turn))
                lastTurn = turn
            }
            var earlier: Int64?
            if turn != nil {
                if after {
                    // The first request after a compaction is the compacted
                    // context; it becomes the base the rest of its turn is measured from.
                    earlier = tokens
                    previousTurnEnd = tokens
                } else {
                    earlier = min(tokens, previousTurnEnd)
                }
            }
            turnTotal = tokens
            pointOfRequest[request.id] = points.count
            indexOfPoint[points.count] = request.index
            points.append(
                ContextTimelinePoint(
                    id: request.id, ordinal: points.count, turn: turn, tokens: tokens,
                    earlier: earlier, bands: Self.bands(of: request, tokens: tokens),
                    input: request.input, cacheRead: request.cacheRead,
                    cacheWrite: request.cacheWrite, afterCompaction: after))
        }
        self.points = points
        self.turnStarts = starts
        var used = Set<ContextBand>()
        for point in points { for value in point.bands { used.insert(value.band) } }
        let ordered = used.sorted { ContextBand.order($0) < ContextBand.order($1) }
        bands = ordered
        bandRows = points.flatMap { point in
            ordered.map { band in
                ContextBandRow(
                    id: "\(point.ordinal)-\(band.label)", x: Double(point.ordinal), band: band,
                    label: band.label, tokens: Double(point.tokens(of: band)))
            }
        }

        var marks: [Double] = []
        for compaction in series.compactions {
            let next = points.first { (indexOfPoint[$0.ordinal] ?? 0) >= compaction.index }
            let x = next.map { Double($0.ordinal) - 0.5 } ?? Double(points.count) - 0.5
            marks.append(max(0, min(x, Double(max(0, points.count - 1)))))
        }
        compactionMarks = marks

        fullMark = series.fullMark
        compactAt = series.compactAt
        top = max(Int64(1), series.fullMark ?? 1, points.map(\.tokens).max() ?? 1)

        turns = Self.turnRows(
            series: series, effective: effective, points: points, pointOfRequest: pointOfRequest,
            names: subagentNames)
    }

    /// The bands of one request: its parts' estimated tokens, or one unsplit band.
    private static func bands(of request: ContextRequest, tokens: Int64) -> [ContextBandValue] {
        if let rows = request.parts?.rows, !rows.isEmpty,
            rows.allSatisfy({ $0.aboutTokens != nil })
        {
            var values = rows.map {
                ContextBandValue(band: .part($0.kind), tokens: $0.aboutTokens ?? 0)
            }
            .sorted { ContextBand.order($0.band) < ContextBand.order($1.band) }
            let sum = values.reduce(Int64(0)) { $0 + $1.tokens }
            // The parts cover the request less the newest answer; the rest is that answer.
            if sum > 0, sum <= tokens {
                if sum < tokens {
                    values.append(ContextBandValue(band: .part(.answer), tokens: tokens - sum))
                }
                return values
            }
        }
        return [ContextBandValue(band: .unsplit, tokens: tokens)]
    }

    // MARK: Turns list

    private static func turnRows(
        series: ContextSeries, effective: [Int?], points: [ContextTimelinePoint],
        pointOfRequest: [Int: Int], names: [Int: String]
    ) -> [ContextTurnRow] {
        struct Group {
            var turn: Int?
            var mainRequests = 0
            var lastPoint: ContextTimelinePoint?
            var cacheRead: Int64?
            var cacheWrite: Int64?
            var compactions: [ContextTurnLine] = []
            var subagents: [ContextTurnLine] = []
        }
        func add(_ a: Int64?, _ b: Int64?) -> Int64? {
            guard let b else { return a }
            return SessionUse.clampedAdd(a ?? 0, b)
        }
        var groups: [Group] = []
        func slot(_ turn: Int?) -> Int {
            if let last = groups.indices.last, groups[last].turn == turn { return last }
            groups.append(Group(turn: turn))
            return groups.count - 1
        }
        let compactionAt = Dictionary(
            series.compactions.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        for request in series.requests {
            let g = slot(effective[request.index])
            switch request.lane {
            case .main:
                groups[g].mainRequests += 1
                groups[g].cacheRead = add(groups[g].cacheRead, request.cacheRead)
                groups[g].cacheWrite = add(groups[g].cacheWrite, request.cacheWrite)
                if let p = pointOfRequest[request.id] { groups[g].lastPoint = points[p] }
            case .subagent:
                groups[g].subagents.append(
                    ContextTurnLine(
                        id: "sub-\(request.id)", kind: .subagent, requests: 1,
                        tokens: request.tokens, cacheRead: request.cacheRead,
                        cacheWrite: request.cacheWrite, earlierShare: nil,
                        name: names[request.id]))
            case .other: break
            }
            if let compaction = compactionAt[request.index] {
                groups[g].compactions.append(
                    ContextTurnLine(
                        id: "compact-\(compaction.id)", kind: .compaction, requests: 1,
                        tokens: request.tokens, cacheRead: nil, cacheWrite: nil,
                        earlierShare: nil))
            }
        }
        return groups.enumerated().reversed().map { index, g in
            var lines: [ContextTurnLine] = []
            if g.mainRequests > 0 {
                let share: Double? = g.lastPoint.flatMap { p in
                    guard let earlier = p.earlier, p.tokens > 0 else { return nil }
                    return min(1, max(0, Double(earlier) / Double(p.tokens)))
                }
                lines.append(
                    ContextTurnLine(
                        id: "main-\(g.turn ?? 0)", kind: .main, requests: g.mainRequests,
                        tokens: g.lastPoint?.tokens, cacheRead: g.cacheRead,
                        cacheWrite: g.cacheWrite, earlierShare: share))
            }
            lines += g.compactions
            lines += g.subagents
            return ContextTurnRow(id: index, turn: g.turn, lines: lines)
        }
        .filter { !$0.lines.isEmpty }
    }
}

/// The words of the over-time view.
public enum ContextTimelineText {
    public static let unsplit = "Not split"
    public static let earlier = "From earlier turns"
    public static let added = "Added this turn"
    public static let compacted = "Compacted"
    public static let cacheTitle = "Cache per request"
    public static let cacheRead = "Cache read"
    public static let cacheWrite = "Cache write"
    public static let plainInput = "Plain input"
    public static let turnsTitle = "Turns"
    public static let subagentsTitle = "Subagents"
    public static let mainAgent = "Main agent"
    public static let subagent = "Subagent"
    public static let noMain = "No main request carries a size yet."
    public static let hint = "Move over the chart to see one request."
    public static let noValue = "–"

    public static func turn(_ n: Int) -> String { "Turn \(n)" }

    /// "Compacts at 400K" for the agent's own mark, "Window 1M" for the window.
    public static func markLabel(compactAt: Int64?, mark: Int64) -> String {
        if compactAt != nil { return "Compacts at " + SessionText.compact(mark) }
        return "Window " + SessionText.compact(mark)
    }

    public static func value(_ tokens: Int64?) -> String {
        tokens.map(SessionText.compact) ?? noValue
    }

    public static func share(_ share: Double?) -> String {
        share.map(SessionText.percent) ?? noValue
    }

    /// The row title: "Turn 3", or "Requests" when the run names no turns.
    public static func title(_ row: ContextTurnRow) -> String {
        row.turn.map(turn) ?? "Requests"
    }

    public static func title(_ line: ContextTurnLine) -> String {
        switch line.kind {
        case .main:
            line.requests == 1 ? mainAgent : "\(mainAgent), \(line.requests) requests"
        case .subagent: line.name ?? subagent
        case .compaction: compacted
        }
    }

    /// The spoken line of one turn line.
    public static func spoken(_ line: ContextTurnLine) -> String {
        "\(title(line)): \(value(line.tokens)) tokens, cache read \(value(line.cacheRead)), "
            + "cache write \(value(line.cacheWrite)), from earlier turns \(share(line.earlierShare))"
    }
}
