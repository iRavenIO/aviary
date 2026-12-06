import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The token use of a run (owner's request, 6 December 2026, `docs/plans/model-usage-plan.md`):
/// one bar for the whole session split into fresh input, cache read, cache write and output, the
/// share of the input that came from the cache, then a second bar split by turn, one colour per
/// turn, with each turn's tokens and its cost at API list prices (owner's test, 6 December 2026:
/// two bars, not one bar per turn).
struct TokenUseBar: View {
    let session: TokenSplit
    let turns: [TurnTokens]
    /// The run's cost at API list prices; nil when no call had a price.
    var cost: Double? = nil
    /// True when some call's model had no price, so `cost` leaves it out.
    var costMissing = false

    /// The newest turns shown; older ones stay in the session's sums.
    static let shownTurns = 12

    /// The four parts in a fixed order, each with its colour.
    static func segments(_ split: TokenSplit) -> [MeterSegment] {
        [
            ("input", "Input", split.input, CategoryTint.blue),
            ("cacheRead", "Cache read", split.cacheRead, .teal),
            ("cacheWrite", "Cache write", split.cacheWrite, .amber),
            ("output", "Output", split.output, .violet),
        ].map {
            MeterSegment(
                id: $0.0, name: $0.1, value: Double($0.2), tint: $0.3,
                figure: SessionText.compact($0.2))
        }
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
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                Text(verbatim: SessionText.compact(session.total))
                    .font(Font.av(Tokens.textStyle("bodyStrong")))
                    .foregroundStyle(Color.av.textPrimary)
                    .monospacedDigit()
            }
            SegmentedMeterBar(
                segments: Self.segments(session), limit: Double(max(1, session.total)))
            if let cache = Self.cacheText(session) {
                Text(verbatim: cache)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textSecondary)
            }
            legend
            if !turns.isEmpty { turnList }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Token use")
        .accessibilityValue(spoken)
    }

    private var legend: some View {
        VStack(spacing: Tokens.Spacing.xs) {
            ForEach(Self.segments(session)) { segment in
                HStack(spacing: Tokens.Spacing.s) {
                    Circle()
                        .fill(segment.tint.map { Color.av.tint($0) } ?? Color.clear)
                        .frame(width: 8, height: 8)
                    Text(verbatim: segment.name)
                        .font(Font.av(Tokens.textStyle("caption")))
                        .foregroundStyle(Color.av.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: Tokens.Spacing.s)
                    Text(verbatim: segment.figure)
                        .font(Font.av(Tokens.textStyle("caption")))
                        .foregroundStyle(Color.av.textPrimary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
    }

    /// The colours of the turns, in turn order; they repeat after the last.
    static let turnTints: [CategoryTint] = [
        .teal, .violet, .amber, .sky, .pink, .indigo, .orange, .cyan,
    ]

    static func turnTint(_ index: Int) -> CategoryTint { turnTints[index % turnTints.count] }

    /// One segment per turn, in turn order, each in its turn's colour.
    static func turnSegments(_ turns: [TurnTokens]) -> [MeterSegment] {
        turns.enumerated().map { index, turn in
            MeterSegment(
                id: "turn\(turn.turn)", name: "Turn \(turn.turn)",
                value: Double(turn.split.total), tint: turnTint(index),
                figure: SessionText.compact(turn.split.total))
        }
    }

    /// "$1.23 at API prices", with a note when some calls had no price; nil with no price.
    static func costText(_ cost: Double?, missing: Bool) -> String? {
        guard let cost else { return nil }
        return SessionText.cost(cost) + " at API prices" + (missing ? ", some calls unpriced" : "")
    }

    /// The second bar: the session's tokens split by turn, then one line per turn, newest first.
    private var turnList: some View {
        let all = Self.turnSegments(turns)
        let total = Double(max(1, turns.map(\.split.total).reduce(0, +)))
        let shown = Array(turns.enumerated().suffix(Self.shownTurns).reversed())
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("By turn")
                    .font(Font.av(Tokens.textStyle("bodyStrong")))
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                if let cost {
                    Text(verbatim: SessionText.cost(cost))
                        .font(Font.av(Tokens.textStyle("bodyStrong")))
                        .foregroundStyle(Color.av.textPrimary)
                        .monospacedDigit()
                }
            }
            .padding(.top, Tokens.Spacing.s)
            SegmentedMeterBar(segments: all, limit: total)
            if let note = Self.costText(cost, missing: costMissing) {
                Text(verbatim: note)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textSecondary)
            }
            VStack(spacing: Tokens.Spacing.xs) {
                ForEach(shown, id: \.element.id) { index, turn in
                    HStack(spacing: Tokens.Spacing.s) {
                        Circle()
                            .fill(Color.av.tint(Self.turnTint(index)))
                            .frame(width: 8, height: 8)
                        Text(verbatim: "Turn \(turn.turn)")
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.textSecondary)
                            .lineLimit(1)
                        Spacer(minLength: Tokens.Spacing.s)
                        Text(verbatim: SessionText.compact(turn.split.total))
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.textPrimary)
                            .monospacedDigit()
                            .lineLimit(1)
                        Text(verbatim: turn.cost.map(SessionText.cost) ?? "")
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.textSecondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .frame(minWidth: 48, alignment: .trailing)
                    }
                }
            }
        }
    }

    private var spoken: String {
        let parts = Self.segments(session).map { "\($0.name) \($0.figure)" }
        let cache = [Self.cacheText(session)].compactMap { $0 }
        let newest = turns.last.map { [Self.turnText($0)] } ?? []
        let money = [Self.costText(cost, missing: costMissing)].compactMap { $0 }
        return ([SessionText.compact(session.total) + " tokens"] + parts + cache + money + newest)
            .joined(separator: ", ")
    }
}
