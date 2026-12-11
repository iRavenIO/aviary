import AppKit
import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import SwiftUI

/// The Context tab of a run: Now, Over time and Parts, top to bottom. It only shows. Everything
/// on it is a pure function of the run's events (`ContextSeries`).
struct RunContextTab: View {
    let events: [Event]
    /// False while the run's events are first read.
    let loaded: Bool
    /// The agent's context files, read when the person asks (ruling S9); nil with no daemon.
    var files: ContextFilesModel? = nil

    var body: some View {
        let series = ContextSeries(events: events)
        AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                if !loaded {
                    plain(ContextTabText.loading)
                } else if !series.hasEvents {
                    plain(ContextTabText.empty)
                } else {
                    nowPart(series)
                    overTimePart(series)
                    partsPart(series)
                }
            }
            .padding(.bottom, Tokens.Spacing.l)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Parts of the page

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content)
        -> some View
    {
        SectionCard(title) {
            VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func plain(_ text: String) -> some View {
        Text(text)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func caption(_ text: String, color: Color = Color.av.textTertiary) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Now (rulings X2, X3)

    private func nowPart(_ series: ContextSeries) -> some View {
        section(ContextTabText.now) {
            ContextNowMeter(series: series)
            if let source = ContextTabText.markSource(
                compactAt: series.compactAt, window: series.newestMain?.window)
            {
                caption(source, color: Color.av.textSecondary)
            } else {
                caption(ContextTabText.noFullMark, color: Color.av.textSecondary)
            }
            if let parts = series.parts {
                ContextOverheadLine(overhead: parts.overhead)
            } else {
                caption(ContextTabText.notMeasured)
            }
        }
    }

    // MARK: Over time (ruling X4)

    private func overTimePart(_ series: ContextSeries) -> some View {
        section(ContextTabText.overTime) {
            ContextSeriesChart(series: series)
                .frame(height: ContextSeriesChart.height)
            caption(ContextTabText.summary(series), color: Color.av.textSecondary)
            caption(ContextTabText.trend(series), color: Color.av.textSecondary)
            if !series.subagentPoints.isEmpty { caption(ContextTabText.subagentNote) }
            ContextChartLegend()
            Text(ContextTabText.overheadChart)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if series.overheadPoints.isEmpty {
                caption(ContextTabText.overheadChartEmpty)
            } else {
                ContextOverheadChart(series: series)
                    .frame(height: ContextOverheadChart.height)
            }
        }
    }

    // MARK: Parts (ruling X7, stage 1)

    private func partsPart(_ series: ContextSeries) -> some View {
        section(ContextTabText.parts) {
            if let parts = series.parts {
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    ForEach(parts.rows) { row in
                        partRow(row)
                        ForEach(row.servers) { server in serverRow(server) }
                    }
                }
                caption(ContextTabText.estimated)
            } else {
                caption(ContextTabText.notMeasuredLong, color: Color.av.textSecondary)
            }
            if let files { RunContextFiles(model: files) }
        }
    }

    private func partRow(_ row: ContextPartRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Circle()
                .fill(ContextSplitView.color(row.kind))
                .frame(width: Tokens.Spacing.s, height: Tokens.Spacing.s)
                .accessibilityHidden(true)
            Text(row.label)
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .layoutPriority(1)
            Spacer(minLength: Tokens.Spacing.s)
            if let tokens = row.aboutTokens {
                Text(verbatim: "about " + SessionText.tokens(tokens))
                    .avStyle("body")
                    .foregroundStyle(Color.av.textPrimary)
                    .fixedSize()
            }
            Text(verbatim: SessionText.bytes(row.bytes))
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .frame(minWidth: 72, alignment: .trailing)
                .fixedSize()
            Text(verbatim: SessionText.percent(row.share))
                .avStyle("body")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .frame(minWidth: Tokens.Spacing.xl + Tokens.Spacing.s, alignment: .trailing)
                .fixedSize()
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func serverRow(_ server: ContextServerRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
            Text(verbatim: server.name)
                .font(Font.av(Tokens.textStyle("mono")))
                .foregroundStyle(Color.av.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Tokens.Spacing.s)
            Text(verbatim: ContextTabText.server(server))
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .monospacedDigit()
                .fixedSize()
        }
        .padding(.leading, Tokens.Spacing.xl)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("MCP server \(server.name)")
        .accessibilityValue(ContextTabText.server(server))
    }

}

struct ContextNowMeter: View {
    let series: ContextSeries

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("Context in use")
                    .avStyle("bodyStrong")
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                if let fraction = series.fraction {
                    Text(verbatim: SessionText.percent(fraction))
                        .avStyle("bodyStrong")
                        .foregroundStyle(fill)
                }
            }
            if let segments {
                SegmentedMeterBar(segments: segments, limit: 1)
            } else {
                bar
            }
            Text(verbatim: detail)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
            if let legend { MeterLegend(segments: legend) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context in use")
        .accessibilityValue(spoken)
    }

    private var detail: String {
        guard let tokens = series.tokens else { return SessionText.notReported }
        guard let mark = series.fullMark else { return SessionText.tokens(tokens) }
        return ContextTabText.detail(tokens: tokens, of: mark)
    }

    /// The segments of the bar (Preen's segmented bar, design refresh plan section 3.4): each
    /// part of the newest request at its share of the context in use, so together they fill
    /// the bar as far as the plain bar did. Nil without parts or without a full mark.
    private var segments: [MeterSegment]? {
        guard let rows = series.parts?.rows, !rows.isEmpty, let fraction = series.fraction
        else { return nil }
        return rows.map { row in
            MeterSegment(
                id: row.label, name: row.label, value: row.share * fraction,
                tint: ContextSplitView.tint(row.kind), figure: figure(row))
        }
    }

    /// The legend: every part with its figure, then the free space when it is known.
    private var legend: [MeterSegment]? {
        guard let rows = series.parts?.rows, !rows.isEmpty else { return nil }
        var items = rows.map { row in
            MeterSegment(
                id: row.label, name: row.label, value: row.share,
                tint: ContextSplitView.tint(row.kind), figure: figure(row))
        }
        if let tokens = series.tokens, let mark = series.fullMark, mark > tokens {
            let free = ContextPart.Kind.free
            items.append(
                MeterSegment(
                    id: free.label, name: free.label, value: 0, tint: nil,
                    figure: SessionText.tokens(mark - tokens)))
        }
        return items
    }

    /// A part's figure: about its tokens when the request's tokens are known, else its share.
    private func figure(_ row: ContextPartRow) -> String {
        row.aboutTokens.map { "about " + SessionText.tokens($0) } ?? SessionText.percent(row.share)
    }

    private var spoken: String {
        var text = detail
        if let fraction = series.fraction { text += ", " + SessionText.percent(fraction) }
        return text
    }

    private var fill: Color { Color.av.accentChart }

    private var bar: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.av.bgRaised)
                if let fraction = series.fraction, fraction > 0 {
                    Capsule()
                        .fill(fill)
                        .frame(width: max(Tokens.Spacing.xs, width * fraction))
                }
            }
        }
        .frame(height: Tokens.Spacing.s)
    }
}

/// The fixed overhead (ruling X3): one number, with no sentence under it (owner's request,
/// 6 December 2026).
struct ContextOverheadLine: View {
    let overhead: ContextOverhead

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            // The number goes under its title when the two do not fit in one row, so a narrow
            // place (the session panel) never gets a row wider than itself.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Tokens.Spacing.s) {
                    overheadTitle
                    Spacer(minLength: Tokens.Spacing.s)
                    overheadValue.lineLimit(1)
                }
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    overheadTitle
                    overheadValue.fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var overheadTitle: some View {
        Text(ContextTabText.overheadTitle)
            .avStyle("body")
            .foregroundStyle(Color.av.textSecondary)
    }

    private var overheadValue: some View {
        Text(verbatim: value)
            .avStyle("body")
            .foregroundStyle(Color.av.textPrimary)
            .monospacedDigit()
    }

    private var value: String {
        var text = SessionText.percent(overhead.share) + ", " + SessionText.bytes(overhead.bytes)
        if let tokens = overhead.aboutTokens { text += ", about " + SessionText.tokens(tokens) }
        return text
    }
}

/// The context tokens per request over the run (ruling X4): the main line, the full mark as a
/// line, each compaction as a mark, and the subagent requests in a strip of
/// their own below.
struct ContextSeriesChart: View {
    let series: ContextSeries

    static let height: CGFloat = 180
    private static let stripHeight: CGFloat = 28

    var body: some View {
        Canvas { context, size in
            draw(in: &context, size: size)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context over time")
        .accessibilityValue(ContextTabText.chartLabel(series))
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let count = max(1, series.requests.count - 1)
        let mainHeight = max(1, size.height - Self.stripHeight - Tokens.Spacing.s)
        let top = Double(series.chartTop)
        func x(_ index: Int) -> Double { size.width * Double(index) / Double(count) }
        func y(_ tokens: Int64) -> Double { mainHeight * (1 - min(1, Double(tokens) / top)) }

        // Ground and the strip of the subagents.
        context.fill(
            Path(CGRect(x: 0, y: 0, width: size.width, height: mainHeight)),
            with: .color(Color.av.bgRaised.opacity(0.4)))
        let stripTop = mainHeight + Tokens.Spacing.s
        context.fill(
            Path(CGRect(x: 0, y: stripTop, width: size.width, height: Self.stripHeight)),
            with: .color(Color.av.bgRaised.opacity(0.4)))

        // The full mark.
        func line(_ tokens: Int64?, _ color: Color, dashed: Bool) {
            guard let tokens else { return }
            var path = Path()
            path.move(to: CGPoint(x: 0, y: y(tokens)))
            path.addLine(to: CGPoint(x: size.width, y: y(tokens)))
            context.stroke(
                path, with: .color(color),
                style: StrokeStyle(lineWidth: 1, dash: dashed ? [4, 3] : []))
        }
        line(series.fullMark, Color.av.textTertiary, dashed: false)

        // The compactions.
        for compaction in series.compactions {
            var path = Path()
            path.move(to: CGPoint(x: x(compaction.index), y: 0))
            path.addLine(to: CGPoint(x: x(compaction.index), y: mainHeight))
            context.stroke(path, with: .color(Color.av.textSecondary), lineWidth: 1)
        }

        // The main line.
        var main = Path()
        var started = false
        for request in series.mainPoints {
            guard let tokens = request.tokens else { continue }
            let point = CGPoint(x: x(request.index), y: y(tokens))
            if started { main.addLine(to: point) } else { main.move(to: point) }
            started = true
        }
        if series.mainPoints.count == 1, let only = series.mainPoints.first?.tokens {
            let p = CGPoint(x: x(series.mainPoints[0].index), y: y(only))
            main.addEllipse(in: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4))
        }
        context.stroke(main, with: .color(Color.av.accentChart), lineWidth: 1.5)

        // The subagents, apart: a bar per request, as tall as its share of the top.
        var subs = Path()
        for request in series.subagentPoints {
            guard let tokens = request.tokens else { continue }
            let h = max(1, Self.stripHeight * min(1, Double(tokens) / top))
            subs.addRect(
                CGRect(
                    x: x(request.index) - 1, y: stripTop + Self.stripHeight - h, width: 2, height: h
                ))
        }
        context.fill(subs, with: .color(Color.av.textSecondary))
    }
}

/// The key of the chart's lines.
struct ContextChartLegend: View {
    var body: some View {
        HStack(spacing: Tokens.Spacing.m) {
            entry("Main requests", Color.av.accentChart)
            entry("Full mark", Color.av.textTertiary)
            entry("Compaction or subagent", Color.av.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func entry(_ title: String, _ color: Color) -> some View {
        HStack(spacing: Tokens.Spacing.xs) {
            Rectangle().fill(color).frame(width: 10, height: 2).accessibilityHidden(true)
            Text(title)
                .avStyle("caption")
                .foregroundStyle(Color.av.textTertiary)
                .lineLimit(1)
        }
    }
}

/// The fixed overhead share of each main request (ruling X4): bars from 0 to 100%, on the same
/// x as the chart above.
struct ContextOverheadChart: View {
    let series: ContextSeries

    static let height: CGFloat = 48

    var body: some View {
        Canvas { context, size in
            let count = max(1, series.requests.count - 1)
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .color(Color.av.bgRaised.opacity(0.4)))
            var half = Path()
            half.move(to: CGPoint(x: 0, y: size.height / 2))
            half.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            context.stroke(
                half, with: .color(Color.av.textTertiary),
                style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
            var bars = Path()
            for point in series.overheadPoints {
                let x = size.width * Double(point.index) / Double(count)
                let h = max(1, size.height * min(1, max(0, point.share)))
                bars.addRect(CGRect(x: x - 1.5, y: size.height - h, width: 3, height: h))
            }
            context.fill(bars, with: .color(Color.av.accentChart))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ContextTabText.overheadChart)
        .accessibilityValue(ContextTabText.overheadChartLabel(series))
    }
}
