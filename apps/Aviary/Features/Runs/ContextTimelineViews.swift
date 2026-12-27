import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Charts
import SwiftUI

/// Colours and axes shared by the two charts, so their plot areas line up.
enum ContextTimelineStyle {
    /// The width of the y axis labels. Both charts use it, so the x axes match.
    static let axisLabelWidth: CGFloat = 44

    /// The line of the whole request, over the bands.
    static let totalWidth = 2.0
    /// The gap between two bands, drawn in the colour of the card.
    static let gapWidth = 1.0
    /// A run with more requests than this has no room for gaps, and its chart stays quick.
    static let gapLimit = 200
    static let totalLabel = "Whole request"

    /// The x ticks: the first request of each turn ("Turn 3"), or every few requests when the
    /// run names no turns. At most about eight, so the labels never touch.
    static func ticks(_ timeline: ContextTimeline) -> [(x: Double, label: String)] {
        let all: [(x: Double, label: String)]
        if timeline.turnStarts.isEmpty {
            all = timeline.points.map { (Double($0.ordinal), "Request \($0.ordinal + 1)") }
        } else {
            all = timeline.turnStarts.map {
                (Double($0.ordinal), ContextTimelineText.turn($0.turn))
            }
        }
        let step = max(1, Int((Double(all.count) / 8).rounded(.up)))
        return all.enumerated().filter { $0.offset % step == 0 }.map(\.element)
    }

    /// The x range: half a step either side, so a bar at the edge is whole.
    static func xDomain(_ timeline: ContextTimeline) -> ClosedRange<Double> {
        -0.5...(Double(max(1, timeline.points.count)) - 0.5)
    }

    static func yLabel(_ value: Double) -> String { SessionText.compact(Int64(max(0, value))) }
}

/// The bands the stacked chart draws, from the bottom up: the three parts with the most tokens over
/// the whole run, the other parts as one, and the requests whose parts are not known.
struct ContextChartBands {
    struct Band: Identifiable, Equatable {
        let label: String
        /// Nil for requests without parts, drawn in the quiet ground of what is chosen.
        let part: DataPart?
        var id: String { label }
        var color: Color { part.map { Color.av.data($0) } ?? Color.av.chosen }
    }

    struct Row: Identifiable, Equatable {
        let id: String
        let x: Double
        let label: String
        let tokens: Double
    }

    let bands: [Band]
    let rows: [Row]

    init(_ timeline: ContextTimeline) {
        let sums = Dictionary(timeline.bandRows.map { ($0.band, $0.tokens) }, uniquingKeysWith: +)
        let parts = timeline.bands.filter { $0 != .unsplit }
        let bySize = parts.enumerated().sorted {
            (sums[$0.element] ?? 0, $1.offset) > (sums[$1.element] ?? 0, $0.offset)
        }.map(\.element)
        // Four parts need no "Other".
        let alone = bySize.count > 4 ? 3 : bySize.count
        var labels: [ContextBand: String] = [:]
        var bands: [Band] = []
        for (place, band) in bySize.enumerated() {
            labels[band] = place < alone ? band.label : MeterParts.otherName
            if place < alone { bands.append(Band(label: band.label, part: .at(place))) }
        }
        if bySize.count > alone { bands.append(Band(label: MeterParts.otherName, part: .rest)) }
        if timeline.bands.contains(.unsplit) {
            labels[.unsplit] = ContextBand.unsplit.label
            bands.append(Band(label: ContextBand.unsplit.label, part: nil))
        }
        var tokens: [Double: [String: Double]] = [:]
        for row in timeline.bandRows {
            tokens[row.x, default: [:]][labels[row.band] ?? "", default: 0] += row.tokens
        }
        self.bands = bands
        rows = timeline.points.flatMap { point in
            let x = Double(point.ordinal)
            return bands.map {
                Row(
                    id: "\(point.ordinal)-\($0.label)", x: x, label: $0.label,
                    tokens: tokens[x]?[$0.label] ?? 0)
            }
        }
    }
}

/// The two charts of the requests over one x axis, and the request that is picked on them.
struct ContextOverTime: View {
    let timeline: ContextTimeline
    /// The picked request. No chart's body reads it, so a pointer move redraws the rule and the
    /// numbers only, not the marks.
    /// Held in `@State`, so a new event of a live run does not clear it. The ordinal
    /// names a request: new requests are appended, so earlier ordinals keep their request.
    @State private var selection: ContextSelection

    init(timeline: ContextTimeline, selected: Int? = nil) {
        self.timeline = timeline
        _selection = State(initialValue: ContextSelection(ordinal: selected))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            ContextTimelineChart(timeline: timeline, selection: selection)
            ContextCacheChart(timeline: timeline, selection: selection)
        }
        .padding(.top, Tokens.Spacing.s)
    }
}

/// The stacked area chart of the main requests: one band per part, earlier turns
/// drawn as a line across the stack, the full mark dashed, a marker at each compaction. Moving
/// over it picks a request; its numbers show in the head and in the key, the newest one's when none
/// is picked, so nothing moves and no place is kept empty.
struct ContextTimelineChart: View {
    let timeline: ContextTimeline
    let selection: ContextSelection

    static let height: CGFloat = 240

    var body: some View {
        let drawn = ContextChartBands(timeline)
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ContextRequestHead(timeline: timeline, selection: selection)
            chart(drawn)
                .frame(height: Self.height)
            ContextTimelineLegend(
                drawn: drawn, timeline: timeline, hasEarlier: hasEarlier, selection: selection)
        }
    }

    private var hasEarlier: Bool { timeline.points.contains { $0.earlier != nil } }

    private func chart(_ drawn: ContextChartBands) -> some View {
        let ticks = ContextTimelineStyle.ticks(timeline)
        return Chart {
            ForEach(drawn.rows) { row in
                if timeline.points.count == 1 {
                    BarMark(x: .value("Request", row.x), y: .value("Tokens", row.tokens))
                        .foregroundStyle(by: .value("Part", row.label))
                } else {
                    AreaMark(
                        x: .value("Request", row.x), y: .value("Tokens", row.tokens),
                        series: .value("Part", row.label)
                    )
                    .foregroundStyle(by: .value("Part", row.label))
                }
            }
            if timeline.points.count > 1 {
                ForEach(gapRows(drawn)) { row in
                    LineMark(
                        x: .value("Request", row.x), y: .value("Edge", row.tokens),
                        series: .value("Line", "gap-\(row.label)")
                    )
                    .foregroundStyle(Color.av.bgCard)
                    .lineStyle(StrokeStyle(lineWidth: ContextTimelineStyle.gapWidth))
                }
                ForEach(timeline.points) { point in
                    LineMark(
                        x: .value("Request", Double(point.ordinal)),
                        y: .value("Total", Double(point.tokens)),
                        series: .value("Line", "total")
                    )
                    .foregroundStyle(Color.av.textPrimary)
                    .lineStyle(StrokeStyle(lineWidth: ContextTimelineStyle.totalWidth))
                }
            }
            // The earlier part (choice of the builder): a line across the stack
            // rather than a darker band, because the bands already carry the part colours.
            // Everything under the line was in the context before this turn.
            ForEach(timeline.points.filter { $0.earlier != nil }) { point in
                LineMark(
                    x: .value("Request", Double(point.ordinal)),
                    y: .value("Earlier", Double(point.earlier ?? 0)),
                    series: .value("Line", "earlier")
                )
                .foregroundStyle(Color.av.textPrimary)
                .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
            }
            if let mark = timeline.fullMark {
                RuleMark(y: .value("Full mark", Double(mark)))
                    .foregroundStyle(Color.av.textSecondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .annotation(position: .bottom, alignment: .leading, spacing: Tokens.Spacing.xs)
                {
                    Text(verbatim: markLabel(mark))
                        .avStyle("caption")
                        .foregroundStyle(Color.av.textSecondary)
                }
            }
            ForEach(Array(timeline.compactionMarks.enumerated()), id: \.offset) { _, x in
                RuleMark(x: .value("Compacted", x))
                    .foregroundStyle(Color.av.textSecondary)
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, alignment: .leading, spacing: Tokens.Spacing.xs) {
                        Text(ContextTimelineText.compacted)
                            .avStyle("caption")
                            .foregroundStyle(Color.av.textSecondary)
                    }
            }
        }
        .chartForegroundStyleScale(
            domain: drawn.bands.map(\.label), range: drawn.bands.map(\.color)
        )
        .chartLegend(.hidden)
        .chartXScale(domain: ContextTimelineStyle.xDomain(timeline))
        .chartYScale(domain: 0...Double(timeline.top))
        .chartXAxis {
            AxisMarks(values: ticks.map(\.x)) { value in
                AxisGridLine().foregroundStyle(Color.av.separator)
                AxisTick().foregroundStyle(Color.av.separator)
                AxisValueLabel(collisionResolution: .greedy(minimumSpacing: Tokens.Spacing.xs)) {
                    if let x = value.as(Double.self),
                        let label = ticks.first(where: { $0.x == x })?.label
                    {
                        ContextAxisText(text: label).fixedSize()
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine().foregroundStyle(Color.av.separator)
                AxisValueLabel {
                    ContextAxisText(text: ContextTimelineStyle.yLabel(value.as(Double.self) ?? 0))
                        .frame(width: ContextTimelineStyle.axisLabelWidth, alignment: .trailing)
                }
            }
        }
        .chartOverlay { proxy in
            ContextHoverLayer(proxy: proxy, timeline: timeline, selection: selection)
        }
        .padding(.top, Tokens.Spacing.m)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context over time")
        .modifier(ContextChartKeys(timeline: timeline, selection: selection))
    }

    private struct BandEdge: Identifiable {
        let id: String
        let x: Double
        let label: String
        let tokens: Double
    }

    /// The top edge of every band but the last, for the gap over it.
    private func gapRows(_ drawn: ContextChartBands) -> [BandEdge] {
        guard timeline.points.count <= ContextTimelineStyle.gapLimit else { return [] }
        var out: [BandEdge] = []
        var x = -1.0
        var sum = 0.0
        for row in drawn.rows {
            if row.x != x {
                x = row.x
                sum = 0
            }
            sum += row.tokens
            if row.label != drawn.bands.last?.label {
                out.append(
                    BandEdge(id: "gap-" + row.id, x: row.x, label: row.label, tokens: sum))
            }
        }
        return out
    }

    private func markLabel(_ mark: Int64) -> String {
        ContextTimelineText.markLabel(compactAt: timeline.compactAt, mark: mark)
    }

    static func spoken(_ timeline: ContextTimeline) -> String {
        guard let last = timeline.points.last else { return "No main requests." }
        return "\(timeline.points.count) main requests, newest "
            + SessionText.tokens(last.tokens)
    }
}

/// The key of the stacked chart: each band, the whole request and the earlier-turns line, each with
/// its tokens in the picked request.
struct ContextTimelineLegend: View {
    let drawn: ContextChartBands
    let timeline: ContextTimeline
    let hasEarlier: Bool
    let selection: ContextSelection

    static let column = 168.0

    var body: some View {
        let point = selection.point(of: timeline)
        ContextColumns(least: Self.column) {
            ForEach(drawn.bands) { band in
                ContextKeyLine(name: band.label, value: value(band, at: point)) {
                    ContextPartDot(part: band.part)
                }
            }
            ContextKeyLine(
                name: ContextTimelineStyle.totalLabel, value: point.map(\.tokens)
            ) {
                LineSwatch(
                    color: Color.av.textPrimary,
                    style: StrokeStyle(lineWidth: ContextTimelineStyle.totalWidth))
            }
            if hasEarlier {
                ContextKeyLine(
                    name: ContextTimelineText.earlier, value: point.flatMap(\.earlier)
                ) {
                    LineSwatch(
                        color: Color.av.textPrimary,
                        style: StrokeStyle(lineWidth: 1.5, dash: [4, 2]))
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func value(_ band: ContextChartBands.Band, at point: ContextTimelinePoint?) -> Int64? {
        guard let x = point.map({ Double($0.ordinal) }) else { return nil }
        let tokens = drawn.rows.first { $0.x == x && $0.label == band.label }?.tokens ?? 0
        return tokens > 0 ? Int64(tokens) : nil
    }
}

/// One entry of the key of a chart: its mark, its name and its tokens in the picked request.
struct ContextKeyLine<Mark: View>: View {
    let name: String
    let value: Int64?
    @ViewBuilder let mark: Mark

    static var markWidth: Double { Tokens.Spacing.l }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.xs) {
            mark
                .frame(width: Self.markWidth, alignment: .leading)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
            Text(verbatim: name)
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let value {
                Text(verbatim: SessionText.compact(value))
                    .foregroundStyle(Color.av.textPrimary)
                    .monospacedDigit()
                    .fixedSize()
            }
        }
        .avStyle("caption")
    }
}

/// The words at an axis.
private struct ContextAxisText: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .monospacedDigit()
            .lineLimit(1)
    }
}

/// A short piece of a line of the chart, for its key.
private struct LineSwatch: View {
    let color: Color
    let style: StrokeStyle

    static let width = 14.0
    static let height = 2.0

    var body: some View {
        Path { path in
            path.move(to: CGPoint(x: 0, y: Self.height / 2))
            path.addLine(to: CGPoint(x: Self.width, y: Self.height / 2))
        }
        .stroke(color, style: style)
        .frame(width: Self.width, height: Self.height)
        .accessibilityHidden(true)
    }
}

/// Picks a request without a pointer: the arrow keys, Home and End while the chart has the
/// keyboard, and the adjustable control of VoiceOver. It alone reads the picked request, so the
/// chart is not drawn again.
private struct ContextChartKeys: ViewModifier {
    let timeline: ContextTimeline
    let selection: ContextSelection
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .cardFocusRing(focused, radius: Tokens.Radius.row)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end]) { press in
                switch press.key {
                case .leftArrow: move(by: -1)
                case .rightArrow: move(by: 1)
                case .home: selection.ordinal = timeline.points.isEmpty ? nil : 0
                default: selection.move(to: timeline.points.count - 1, count: timeline.points.count)
                }
                return .handled
            }
            .accessibilityValue(spoken)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: move(by: 1)
                case .decrement: move(by: -1)
                @unknown default: break
                }
            }
    }

    private func move(by step: Int) {
        selection.move(by: step, count: timeline.points.count)
    }

    private var spoken: String {
        guard let ordinal = selection.ordinal, timeline.points.indices.contains(ordinal) else {
            return ContextTimelineChart.spoken(timeline)
        }
        return ContextRequestHead.spoken(timeline.points[ordinal])
    }
}

/// The head of the chart: which request the numbers belong to, the picked one or the newest, and its
/// tokens. Always two lines, so the chart does not move while the pointer does.
struct ContextRequestHead: View {
    let timeline: ContextTimeline
    let selection: ContextSelection

    /// The keys do what the pointer does.
    static let hint = ContextTimelineText.hint + " The arrow keys pick one too."

    /// What VoiceOver reads for the picked request.
    static func spoken(_ point: ContextTimelinePoint) -> String {
        ([title(point), sizes(point), cache(point)]
            + point.bands.filter { $0.tokens > 0 }.map(band)).joined(separator: ". ")
    }

    var body: some View {
        let point = selection.point(of: timeline)
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                Text(verbatim: point.map(Self.title) ?? "")
                Spacer(minLength: Tokens.Spacing.s)
                Text(verbatim: point.map { SessionText.tokens($0.tokens) } ?? "")
                    .monospacedDigit()
            }
            .avStyle("bodyStrong")
            .foregroundStyle(Color.av.textPrimary)
            .lineLimit(1)
            Text(verbatim: selection.ordinal == nil ? Self.hint : point.map(Self.added) ?? "")
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    /// The share of a part is an estimate; tokens that were not split are the sum itself.
    private static func band(_ value: ContextBandValue) -> String {
        "\(value.band.label) " + (value.band == .unsplit ? "" : "about ")
            + SessionText.compact(value.tokens)
    }

    static func title(_ point: ContextTimelinePoint) -> String {
        let request = "Request \(point.ordinal + 1)"
        guard let turn = point.turn else { return request }
        return ContextTimelineText.turn(turn) + ", " + request.lowercased()
            + (point.afterCompaction ? ", after a compaction" : "")
    }

    /// What the turn of the request added; the numbers of the parts stand in the key.
    private static func added(_ point: ContextTimelinePoint) -> String {
        guard let added = point.added else { return "The first request of the run's context." }
        return "\(ContextTimelineText.added): \(SessionText.tokens(max(0, added)))"
    }

    private static func sizes(_ point: ContextTimelinePoint) -> String {
        var text = "Total " + SessionText.tokens(point.tokens)
        if let earlier = point.earlier, let added = point.added {
            text += ". \(ContextTimelineText.earlier) \(SessionText.compact(earlier))."
            text += " \(ContextTimelineText.added) \(SessionText.compact(max(0, added)))."
        }
        return text
    }

    private static func cache(_ point: ContextTimelinePoint) -> String {
        "\(ContextTimelineText.cacheRead) \(ContextTimelineText.value(point.cacheRead)), "
            + "\(ContextTimelineText.cacheWrite) \(ContextTimelineText.value(point.cacheWrite)), "
            + "\(ContextTimelineText.plainInput) \(ContextTimelineText.value(point.input))"
    }
}

/// Cache per request, under the chart on the same x: read, write and plain input.
struct ContextCacheChart: View {
    let timeline: ContextTimeline
    let selection: ContextSelection

    static let height: CGFloat = 90

    private struct Bar: Identifiable {
        let id: String
        let x: Double
        let kind: String
        let tokens: Double
    }

    private struct Kind {
        let name: String
        let part: DataPart
        let value: (ContextTimelinePoint) -> Int64?
    }

    /// The kinds that have tokens, the largest over the whole run first, each with the colour of its
    /// place.
    private var kinds: [Kind] {
        let all: [(String, (ContextTimelinePoint) -> Int64?)] = [
            (ContextTimelineText.cacheRead, { $0.cacheRead }),
            (ContextTimelineText.cacheWrite, { $0.cacheWrite }),
            (ContextTimelineText.plainInput, { $0.input }),
        ]
        let sums = all.map { kind in timeline.points.reduce(Int64(0)) { $0 + (kind.1($1) ?? 0) } }
        return all.indices.filter { sums[$0] > 0 }
            .sorted { (sums[$0], $1) > (sums[$1], $0) }
            .enumerated().map { Kind(name: all[$1].0, part: .at($0), value: all[$1].1) }
    }

    private func bars(_ kinds: [Kind]) -> [Bar] {
        timeline.points.flatMap { point in
            kinds.map { kind in
                Bar(
                    id: "\(point.ordinal)-\(kind.name)", x: Double(point.ordinal),
                    kind: kind.name, tokens: Double(kind.value(point) ?? 0))
            }
        }
    }

    /// True when at least one request reported any of the three.
    var hasUsage: Bool {
        timeline.points.contains { $0.cacheRead != nil || $0.cacheWrite != nil || $0.input != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            Text(ContextTimelineText.cacheTitle)
                .avStyle("bodyStrong")
                .foregroundStyle(Color.av.textPrimary)
                .accessibilityAddTraits(.isHeader)
            if hasUsage {
                let kinds = self.kinds
                chart(kinds).frame(height: Self.height)
                CacheKey(
                    entries: kinds.map { ($0.name, $0.part, $0.value) }, timeline: timeline,
                    selection: selection)
            } else {
                Text("The agent reported no cache or input counts for these requests.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The key, the only part that reads the picked request.
    private struct CacheKey: View {
        let entries: [(name: String, part: DataPart, value: (ContextTimelinePoint) -> Int64?)]
        let timeline: ContextTimeline
        let selection: ContextSelection

        var body: some View {
            let point = selection.point(of: timeline)
            ContextColumns(least: ContextTimelineLegend.column) {
                ForEach(entries, id: \.name) { entry in
                    ContextKeyLine(name: entry.name, value: point.flatMap(entry.value)) {
                        ContextPartDot(part: entry.part)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func chart(_ kinds: [Kind]) -> some View {
        let ticks = ContextTimelineStyle.ticks(timeline)
        let top =
            timeline.points.map {
                ($0.cacheRead ?? 0) + ($0.cacheWrite ?? 0) + ($0.input ?? 0)
            }.max() ?? 1
        return Chart(bars(kinds)) { bar in
            BarMark(x: .value("Request", bar.x), y: .value("Tokens", bar.tokens))
                .foregroundStyle(by: .value("Kind", bar.kind))
        }
        .chartForegroundStyleScale(
            domain: kinds.map(\.name), range: kinds.map { Color.av.data($0.part) }
        )
        .chartLegend(.hidden)
        .chartXScale(domain: ContextTimelineStyle.xDomain(timeline))
        .chartYScale(domain: 0...Double(max(1, top)))
        .chartXAxis {
            AxisMarks(values: ticks.map(\.x)) { _ in
                AxisGridLine().foregroundStyle(Color.av.separator)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 2)) { value in
                AxisGridLine().foregroundStyle(Color.av.separator)
                AxisValueLabel {
                    ContextAxisText(text: ContextTimelineStyle.yLabel(value.as(Double.self) ?? 0))
                        .frame(width: ContextTimelineStyle.axisLabelWidth, alignment: .trailing)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ContextTimelineText.cacheTitle)
    }
}

/// The turns, newest first: the main agent's line, a compaction, then the subagent requests. Several
/// of one turn are one line that opens. A column that no line has a number for is left out.
struct ContextTurnsList: View {
    let rows: [ContextTurnRow]
    @State private var opened: Set<Int>

    /// A long run shows its newest turns only.
    static let limit = 100

    private static let column: CGFloat = 76
    private static let leastColumn: CGFloat = 48
    /// The least width of a name beside its numbers; with less it stands above them.
    private static let leastName: CGFloat = 96

    init(rows: [ContextTurnRow], opened: Set<Int> = []) {
        self.rows = rows
        _opened = State(initialValue: opened)
    }

    private struct Column {
        let title: String
        let value: (ContextTurnLine) -> String
    }

    private static let columns: [Column] = [
        Column(title: "Tokens") { ContextTimelineText.value($0.tokens) },
        Column(title: "Cache read") { ContextTimelineText.value($0.cacheRead) },
        Column(title: "Cache write") { ContextTimelineText.value($0.cacheWrite) },
        Column(title: "Earlier") { ContextTimelineText.share($0.earlierShare) },
    ]

    private func shownColumns(_ rows: ArraySlice<ContextTurnRow>) -> [Column] {
        Self.columns.filter { column in
            rows.contains { row in
                row.lines.contains { column.value($0) != ContextTimelineText.noValue }
            }
        }
    }

    var body: some View {
        let shown = rows.prefix(Self.limit)
        let columns = shownColumns(shown)
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            header(columns)
            ForEach(shown) { row in
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(verbatim: ContextTimelineText.title(row))
                        .avStyle("bodyStrong")
                        .foregroundStyle(Color.av.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    lines(of: row, columns)
                }
                if row.id != shown.last?.id { Divider().overlay(Color.av.separator) }
            }
            if rows.count > Self.limit {
                Text(verbatim: "\(rows.count - Self.limit) older turns are not shown.")
                    .avStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
            }
        }
    }

    @ViewBuilder private func lines(of row: ContextTurnRow, _ columns: [Column]) -> some View {
        let subagents = row.lines.filter { $0.kind == .subagent }
        if subagents.count > 1 {
            ForEach(row.lines.filter { $0.kind != .subagent }) { lineView($0, columns) }
            let isOpen = opened.contains(row.id)
            Button {
                if isOpen { opened.remove(row.id) } else { opened.insert(row.id) }
            } label: {
                HStack(spacing: Tokens.Spacing.xs) {
                    Text(verbatim: "\(subagents.count) subagent requests")
                        .avStyle("body")
                        .foregroundStyle(Color.av.textPrimary)
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.av(symbol: Tokens.SymbolSize.small))
                        .foregroundStyle(Color.av.textTertiary)
                        .accessibilityHidden(true)
                    Spacer(minLength: 0)
                }
                .padding(.leading, Tokens.Spacing.l)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Open" : "Closed")
            if isOpen {
                ForEach(subagents) {
                    lineView($0, columns).padding(.leading, Tokens.Spacing.l)
                }
            }
        } else {
            ForEach(row.lines) { lineView($0, columns) }
        }
    }

    private func header(_ columns: [Column]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .lastTextBaseline, spacing: Tokens.Spacing.s) {
                // It takes the place of the names, so the titles stand over their numbers.
                Color.clear.frame(idealWidth: Self.leastName, maxWidth: .infinity, maxHeight: 0)
                titles(columns)
            }
            HStack(alignment: .lastTextBaseline, spacing: Tokens.Spacing.s) { titles(columns) }
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .accessibilityHidden(true)
    }

    private func titles(_ columns: [Column]) -> some View {
        ForEach(columns, id: \.title) { column in
            Text(verbatim: column.title)
                .avStyle("section")
                .foregroundStyle(Color.av.textSecondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(
                    minWidth: Self.leastColumn, idealWidth: Self.leastColumn,
                    maxWidth: Self.column, alignment: .trailing)
        }
    }

    /// The name, then the numbers under their titles. A long name goes on in the next line; where
    /// there is no room for it beside the numbers it stands above them.
    private func lineView(_ line: ContextTurnLine, _ columns: [Column]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                name(line)
                numbers(line, columns)
            }
            VStack(alignment: .leading, spacing: 0) {
                name(line)
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                    numbers(line, columns)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ContextTimelineText.spoken(line))
    }

    private func name(_ line: ContextTurnLine) -> some View {
        Text(verbatim: ContextTimelineText.title(line))
            .avStyle("body")
            .foregroundStyle(
                line.kind == .compaction ? Color.av.textSecondary : Color.av.textPrimary
            )
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, line.kind == .main ? 0 : Tokens.Spacing.l)
            .frame(idealWidth: Self.leastName, maxWidth: .infinity, alignment: .leading)
    }

    private func numbers(_ line: ContextTurnLine, _ columns: [Column]) -> some View {
        ForEach(columns, id: \.title) { column in
            Text(
                verbatim: line.kind == .compaction && column.title != Self.columns[0].title
                    ? "" : column.value(line)
            )
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .monospacedDigit()
            .lineLimit(1)
            .frame(
                minWidth: Self.leastColumn, idealWidth: Self.leastColumn,
                maxWidth: Self.column, alignment: .trailing)
        }
    }
}

/// The picked request of the chart (an ordinal), kept outside the chart's own state.
@MainActor @Observable
final class ContextSelection {
    var ordinal: Int?
    init(ordinal: Int?) { self.ordinal = ordinal }

    /// The picked request, or the newest one when none is picked.
    func point(of timeline: ContextTimeline) -> ContextTimelinePoint? {
        guard let ordinal, timeline.points.indices.contains(ordinal) else {
            return timeline.points.last
        }
        return timeline.points[ordinal]
    }

    /// One step from the picked request, or the newest one when none is picked.
    func move(by step: Int, count: Int) {
        move(to: ordinal.map { $0 + step } ?? count - 1, count: count)
    }

    func move(to place: Int, count: Int) {
        guard count > 0 else { return }
        ordinal = min(count - 1, max(0, place))
    }
}

/// Reads the pointer over the plot and draws the rule of the picked request.
private struct ContextHoverLayer: View {
    let proxy: ChartProxy
    let timeline: ContextTimeline
    let selection: ContextSelection

    var body: some View {
        GeometryReader { geometry in
            let frame = proxy.plotFrame.map { geometry[$0] } ?? .zero
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard
                                let x = proxy.value(atX: location.x - frame.minX, as: Double.self),
                                !timeline.points.isEmpty
                            else { return }
                            let last = timeline.points.count - 1
                            let ordinal = min(last, max(0, Int(x.rounded())))
                            if selection.ordinal != ordinal { selection.ordinal = ordinal }
                        case .ended:
                            selection.ordinal = nil
                        }
                    }
                if let ordinal = selection.ordinal, let x = proxy.position(forX: Double(ordinal)) {
                    Rectangle()
                        .fill(Color.av.textPrimary)
                        .frame(width: 1, height: frame.height)
                        .offset(x: frame.minX + x, y: frame.minY)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}
