import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The token use of a run (owner's request, 6 December 2026, `docs/plans/model-usage-plan.md`):
/// one bar for the whole session split into fresh input, cache read, cache write and output, the
/// share of the input that came from the cache, then one thin bar per turn, newest first.
struct TokenUseBar: View {
    let session: TokenSplit
    let turns: [TurnTokens]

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

    /// One thin bar per turn, against the largest shown turn, so the bars compare.
    private var turnList: some View {
        let shown = Array(turns.suffix(Self.shownTurns).reversed())
        let largest = Double(max(1, shown.map(\.split.total).max() ?? 1))
        return VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            Text("By turn")
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textTertiary)
                .padding(.top, Tokens.Spacing.xs)
            ForEach(shown) { turn in
                VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
                    Text(verbatim: Self.turnText(turn))
                        .font(Font.av(Tokens.textStyle("caption")))
                        .foregroundStyle(Color.av.textSecondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.tail)
                    SegmentedMeterBar(segments: Self.segments(turn.split), limit: largest)
                }
            }
        }
    }

    private var spoken: String {
        let parts = Self.segments(session).map { "\($0.name) \($0.figure)" }
        let cache = [Self.cacheText(session)].compactMap { $0 }
        let newest = turns.last.map { [Self.turnText($0)] } ?? []
        return ([SessionText.compact(session.total) + " tokens"] + parts + cache + newest)
            .joined(separator: ", ")
    }
}
