import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The token use of a run:
/// one bar for the whole session split into fresh input, cache read, cache write and output, the
/// share of the input that came from the cache, then a second bar split by turn where there are
/// several, with each turn's tokens and its cost at API list prices (two bars, not one bar per turn). Both have the largest first.
struct TokenUseBar: View {
    let session: TokenSplit
    let turns: [TurnTokens]
    /// The run's cost at API list prices; nil when no call had a price.
    var cost: Double? = nil
    /// True when some call's model had no price, so `cost` leaves it out.
    var costMissing = false

    /// The largest turns shown; the others stay in the session's sums.
    static let shownTurns = 12

    /// The parts that have tokens, the largest first, each with the colour of its place.
    static func segments(_ split: TokenSplit) -> [MeterSegment] {
        MeterParts.strongestFirst(
            MeterParts.ranked(
                [
                    ("cacheRead", "Cache read", split.cacheRead),
                    ("cacheWrite", "Cache write", split.cacheWrite),
                    ("input", "Input", split.input),
                    ("output", "Output", split.output),
                ].filter { $0.2 > 0 }.map {
                    MeterSegment(
                        id: $0.0, name: $0.1, value: Double($0.2), part: .rest,
                        figure: SessionText.compact($0.2))
                }))
    }

    /// "85% from cache"; nil when the split had no input.
    static func cacheText(_ split: TokenSplit) -> String? {
        split.cacheHit.map { SessionText.percent($0) + " from cache" }
    }

    /// "Turn 3 · 12.4K · 85% from cache".
    static func turnText(_ turn: TurnTokens) -> String {
        (["Turn \(turn.turn)", SessionText.compact(turn.split.total)]
            + [cacheText(turn.split)].compactMap { $0 }).joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("Session")
                    .font(Font.av(Tokens.textStyle("bodyStrong")))
                    .lineLimit(1)
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                Text(verbatim: SessionText.compact(session.total))
                    .font(Font.av(Tokens.textStyle("bodyStrong")))
                    .foregroundStyle(Color.av.textPrimary)
                    .monospacedDigit()
            }
            SegmentedMeterBar(
                segments: Self.segments(session), limit: Double(max(1, session.total)),
                keepsOrder: true)
            if let cache = Self.cacheText(session) {
                Text(verbatim: cache)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textSecondary)
            }
            legend
            costRow
            if turns.count > 1 { turnList }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Token use")
        .accessibilityValue(spoken)
    }

    private var legend: some View {
        VStack(spacing: Tokens.Spacing.xs) {
            ForEach(Self.segments(session)) { segment in
                ContextPartLine(
                    part: segment.part, name: segment.name,
                    figures: [ContextFigure(text: segment.figure, strong: true)])
            }
        }
    }

    /// One segment per turn that has tokens, the largest first: the first three have a colour each.
    static func turnSegments(_ turns: [TurnTokens]) -> [MeterSegment] {
        let segments = MeterParts.ranked(
            turns.filter { $0.split.total > 0 }.map { turn in
                MeterSegment(
                    id: "turn\(turn.turn)", name: "Turn \(turn.turn)",
                    value: Double(turn.split.total), part: .rest,
                    figure: SessionText.compact(turn.split.total))
            })
        return MeterParts.strongestFirst(segments)
    }

    /// "about $1.23": the cost is worked out from list prices, so it is told as an estimate.
    static func costValue(_ cost: Double) -> String {
        cost > 0 && cost < 0.01 ? SessionText.cost(cost) : "about " + SessionText.cost(cost)
    }

    static let costNote = "Estimated from list prices."
    static let costMissingNote = "Estimated from list prices. Some calls had no price."

    /// The cost for VoiceOver; nil with no price.
    static func costText(_ cost: Double?, missing: Bool) -> String? {
        guard let cost else { return nil }
        return costValue(cost) + " at API prices" + (missing ? ", some calls had no price" : "")
    }

    /// The cost of the run and how it was worked out; nothing when no call had a price.
    @ViewBuilder private var costRow: some View {
        if let cost {
            VStack(alignment: .leading, spacing: 0) {
                PanelValueRow(key: "At API prices", value: Self.costValue(cost))
                note(costMissing ? Self.costMissingNote : Self.costNote)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Font.av(Tokens.textStyle("caption")))
            .foregroundStyle(Color.av.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The second bar: the session's tokens split by turn, then one line per turn, the largest
    /// first.
    private var turnList: some View {
        let all = Self.turnSegments(turns)
        let total = Double(max(1, turns.map(\.split.total).reduce(0, +)))
        let byID = Dictionary(turns.map { ("turn\($0.turn)", $0) }) { first, _ in first }
        let shown = Array(all.prefix(Self.shownTurns))
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("By turn")
                .font(Font.av(Tokens.textStyle("bodyStrong")))
                .foregroundStyle(Color.av.textPrimary)
                .padding(.top, Tokens.Spacing.s)
            SegmentedMeterBar(segments: all, limit: total)
            VStack(spacing: Tokens.Spacing.xs) {
                ForEach(shown) { segment in
                    ContextPartLine(
                        part: segment.part, name: segment.name,
                        figures: [ContextFigure(text: segment.figure, strong: true)]
                            + (cost == nil
                                ? []
                                : [
                                    ContextFigure(
                                        text: byID[segment.id]?.cost.map(SessionText.cost) ?? "",
                                        width: Self.costWidth)
                                ]))
                }
            }
            if all.count > shown.count {
                note("The largest \(shown.count) of \(all.count) turns.")
            }
        }
    }

    static let costWidth = 48.0

    private var spoken: String {
        let parts = Self.segments(session).map { "\($0.name) \($0.figure)" }
        let cache = [Self.cacheText(session)].compactMap { $0 }
        let newest = turns.last.map { [Self.turnText($0)] } ?? []
        let money = [Self.costText(cost, missing: costMissing)].compactMap { $0 }
        return ([SessionText.compact(session.total) + " tokens"] + parts + cache + money + newest)
            .joined(separator: ", ")
    }
}
