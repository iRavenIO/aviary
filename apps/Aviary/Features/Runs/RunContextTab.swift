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
    /// The agent's context files, read when the person asks; nil with no daemon.
    var files: ContextFilesModel? = nil
    /// True for a run that ended without ever starting.
    var neverStarted = false
    var runActive = true
    /// A request picked on the chart from the start (render tests); nil lets the pointer pick.
    var selectedRequest: Int? = nil
    /// The run's tool choice; nil with no daemon, and the section is left out.
    var tools: RunToolsModel? = nil
    /// What Sift left out and the suggestion about tool results; nil with no daemon.
    var sift: ContextSiftModel? = nil
    /// Subagent rows open from the start (render tests).
    var openSubagents: Set<Int> = []

    static let emptyTitle = "No context measured"

    var body: some View {
        let series = ContextSeries(events: events)
        // The empty view stands in the middle of the tab, so it is not in the scroll view.
        ZStack(alignment: .topLeading) {
            if loaded, !series.hasEvents {
                TabEmptyState(
                    symbol: "gauge.with.dots.needle.0percent",
                    title: Self.emptyTitle,
                    line: neverStarted ? ContextTabText.neverStarted : ContextTabText.empty)
            } else {
                measured(series)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: events.count) { await sift?.refresh() }
    }

    private func measured(_ series: ContextSeries) -> some View {
        AvScroll {
            VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
                if !loaded {
                    LoadingStateView(sentence: ContextTabText.loading, shape: .text(lines: 5))
                        .pageCard()
                } else {
                    nowPart(series)
                    overTimePart(series)
                    partsPart(series)
                    if let tools {
                        section(RunToolsText.title) {
                            ContextToolsView(model: tools, events: events)
                        }
                    }
                }
            }
            .padding(.bottom, Tokens.Spacing.l)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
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

    private func caption(_ text: String) -> some View {
        Text(verbatim: text)
            .avStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Now

    private func nowPart(_ series: ContextSeries) -> some View {
        section(ContextTabText.now) {
            ContextNowMeter(series: series)
            if let source = ContextTabText.markSource(
                compactAt: series.compactAt, window: series.newestMain?.window)
            {
                caption(source)
            } else {
                caption(ContextTabText.noFullMark)
            }
            if let parts = series.parts {
                ContextOverheadLine(overhead: parts.overhead)
            } else {
                caption(ContextTabText.notMeasured)
            }
        }
    }

    // MARK: Over time

    private func overTimePart(_ series: ContextSeries) -> some View {
        let calls = SubagentLinks.calls(events: events, runActive: runActive)
        let timeline = ContextTimeline(series: series, subagentNames: SubagentLinks.names(calls))
        return VStack(alignment: .leading, spacing: Tokens.Spacing.l) {
            section(ContextTabText.overTime) {
                caption(ContextTabText.overview(series))
                if timeline.points.isEmpty {
                    caption(ContextTimelineText.noMain)
                } else {
                    ContextOverTime(timeline: timeline, selected: selectedRequest)
                }
            }
            if !calls.isEmpty {
                section(ContextTimelineText.subagentsTitle) {
                    ContextSubagentsView(
                        calls: calls, events: events, initiallyOpen: openSubagents)
                }
            }
            if !timeline.turns.isEmpty {
                section(ContextTimelineText.turnsTitle) {
                    ContextTurnsList(rows: timeline.turns)
                }
            }
        }
    }

    // MARK: Parts

    private func partsPart(_ series: ContextSeries) -> some View {
        section(ContextTabText.parts) {
            if let parts = series.parts {
                ContextPartsList(parts: parts, sift: sift?.sift?.text)
                caption(ContextTabText.estimated)
                if let sift, toolShare(parts) > ContextSiftModel.share {
                    ContextSiftSuggestion(model: sift)
                }
            } else {
                caption(ContextTabText.notMeasuredLong)
                if let line = sift?.sift?.text { ContextSiftNote(line: line) }
            }
            if let files { RunContextFiles(model: files) }
        }
    }

    private func toolShare(_ parts: ContextParts) -> Double {
        parts.rows.first { $0.kind == .toolResults }?.share ?? 0
    }
}

/// The context of the newest request against its full mark: the shared meter, with a part for
/// each kind when the request carried its sizes.
struct ContextNowMeter: View {
    let series: ContextSeries

    var body: some View {
        if let rows = series.parts?.rows, !rows.isEmpty {
            ContextMeter(
                segments: segments(rows), limit: 1, detail: detail, percent: percent,
                emptyLabel: SessionText.notReported, otherText: other)
        } else {
            ContextMeter(
                fraction: series.fraction, detail: detail, percent: percent,
                emptyLabel: SessionText.notReported)
        }
    }

    private var percent: String? { series.fraction.map(SessionText.percent) }

    private var detail: String? {
        guard let tokens = series.tokens else { return nil }
        guard let mark = series.fullMark else { return SessionText.tokens(tokens) }
        return ContextTabText.detail(tokens: tokens, of: mark)
    }

    /// Each part at its share of the context in use, so together they fill the bar as far as the
    /// plain bar would, then the free space when it is known. Without a full mark the bar stays
    /// empty and the names keep their numbers.
    private func segments(_ rows: [ContextPartRow]) -> [MeterSegment] {
        var items = rows.map { row in
            MeterSegment(
                id: row.label, name: row.label, value: row.share * (series.fraction ?? 0),
                part: .rest, figure: figure(row))
        }
        if let tokens = series.tokens, let mark = series.fullMark, mark > tokens {
            let free = ContextPart.Kind.free
            items.append(
                MeterSegment(
                    id: free.label, name: free.label, value: 0, part: nil,
                    figure: Self.figure(
                        tokens: mark - tokens, share: Double(mark - tokens) / Double(mark))))
        }
        return items
    }

    /// A part's figure: about its tokens and its share of the window. Its share of the request when
    /// the request's tokens are not known.
    private func figure(_ row: ContextPartRow) -> String {
        guard let tokens = row.aboutTokens, let fraction = series.fraction else {
            return row.aboutTokens.map { SessionText.tokens($0) }
                ?? SessionText.percent(row.share)
        }
        return Self.figure(tokens: tokens, share: row.share * fraction)
    }

    /// "163.1K, 41%", the one form of every figure of the legend.
    private static func figure(tokens: Int64, share: Double) -> String {
        "\(SessionText.compact(tokens)), \(SessionText.percent(share))"
    }

    /// The small parts as one, in the form of the others.
    private func other(_ small: [MeterSegment]) -> String {
        let ids = Set(small.map(\.id))
        let rows = (series.parts?.rows ?? []).filter { ids.contains($0.label) }
        let share = rows.reduce(0) { $0 + $1.share }
        guard let fraction = series.fraction, !rows.contains(where: { $0.aboutTokens == nil })
        else { return SessionText.percent(share) }
        return Self.figure(
            tokens: rows.reduce(0) { $0 + ($1.aboutTokens ?? 0) }, share: share * fraction)
    }
}

/// The fixed overhead: one number, with no sentence under it.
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
                VStack(alignment: .leading, spacing: 0) {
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
