import SwiftUI

/// One part of a segmented meter: a name, a value in the unit of the meter's limit, its
/// category tint (nil for the free space, drawn as the bar's ground) and the figure the legend
/// shows for it.
public struct MeterSegment: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let value: Double
    public let tint: CategoryTint?
    public let figure: String

    public init(id: String, name: String, value: Double, tint: CategoryTint?, figure: String) {
        self.id = id
        self.name = name
        self.value = value
        self.tint = tint
        self.figure = figure
    }
}

/// The share arithmetic of a segmented meter, pure so it can be tested.
public enum MeterShares {
    /// The part of the bar each value takes, 0 to 1, in order. A negative, infinite or missing
    /// value takes none. A limit of zero or less (or not finite) draws nothing. When the values
    /// sum over the limit they are scaled down together, so the bar is full and never more.
    public static func fractions(_ values: [Double], limit: Double) -> [Double] {
        guard limit.isFinite, limit > 0 else { return values.map { _ in 0 } }
        let clean = values.map { $0.isFinite && $0 > 0 ? $0 : 0 }
        let total = clean.reduce(0, +)
        let scale = total > limit ? limit / total : 1
        return clean.map { $0 * scale / limit }
    }
}

/// Preen's segmented bar (its Memory page): one coloured part per segment with a 2 pt gap, on a
/// capsule ground, and thin marks at fractions of the bar (for example the warn and act marks).
public struct SegmentedMeterBar: View {
    public static let height = 14.0
    static let gap = 2.0

    let segments: [MeterSegment]
    let limit: Double
    let marks: [Double]

    public init(segments: [MeterSegment], limit: Double, marks: [Double] = []) {
        self.segments = segments
        self.limit = limit
        self.marks = marks
    }

    public var body: some View {
        let drawn = segments.filter { $0.tint != nil }
        let shares = MeterShares.fractions(drawn.map(\.value), limit: limit)
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(Array(drawn.enumerated()), id: \.element.id) { index, segment in
                        let w = width * shares[index]
                        if w > 0 {
                            Rectangle()
                                .fill(segment.tint.map { Color.av.tint($0) } ?? Color.clear)
                                .frame(width: max(1, w - Self.gap))
                                .padding(.trailing, w > Self.gap + 1 ? Self.gap : 0)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: width, alignment: .leading)
                .clipShape(Capsule())
                ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                    Rectangle()
                        .fill(Color.av.textTertiary)
                        .frame(width: 1)
                        .offset(x: width * min(1, max(0, mark)))
                }
            }
            .background(Capsule().fill(Color.av.bgRaised))
        }
        .frame(height: Self.height)
        .accessibilityHidden(true)
    }
}

/// The legend of a segmented meter: a dot, the name and the figure of each segment, in a grid.
public struct MeterLegend: View {
    let segments: [MeterSegment]

    public init(segments: [MeterSegment]) { self.segments = segments }

    public var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)],
            alignment: .leading, spacing: Tokens.Spacing.s
        ) {
            ForEach(segments) { segment in
                HStack(spacing: Tokens.Spacing.s) {
                    // The free space has no tint: a hollow dot, like the bar's ground.
                    Circle()
                        .fill(segment.tint.map { Color.av.tint($0) } ?? Color.av.bgRaised)
                        .overlay {
                            if segment.tint == nil {
                                Circle().strokeBorder(Color.av.textTertiary, lineWidth: 1)
                            }
                        }
                        .frame(width: 10, height: 10)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: segment.name)
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.textSecondary)
                            .lineLimit(1)
                        Text(verbatim: segment.figure)
                            .font(Font.av(Tokens.textStyle("bodyStrong")))
                            .foregroundStyle(Color.av.textPrimary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// A thin bar for the use of a model's window, with the tokens used of the window's size and
/// the percent. When the agent reported nothing it shows an empty, labelled bar. The segmented
/// form draws Preen's segmented bar with a legend of its parts below it.
public struct ContextMeter: View {
    /// From 0 to 1; nil when not reported.
    let fraction: Double?
    /// For example "12.4K of 200K tokens"; nil when not reported.
    let detail: String?
    /// For example "6%"; nil when not reported.
    let percent: String?
    let emptyLabel: String
    /// The parts of the segmented form; nil for the plain bar.
    let segments: [MeterSegment]?
    let limit: Double

    public init(
        fraction: Double?, detail: String?, percent: String?, emptyLabel: String = "Not reported"
    ) {
        self.fraction = fraction
        self.detail = detail
        self.percent = percent
        self.emptyLabel = emptyLabel
        self.segments = nil
        self.limit = 1
    }

    /// The segmented form: one part per segment against `limit`, and a legend.
    public init(
        segments: [MeterSegment], limit: Double, detail: String?, percent: String?,
        emptyLabel: String = "Not reported"
    ) {
        let shares = MeterShares.fractions(
            segments.filter { $0.tint != nil }.map(\.value), limit: limit)
        self.fraction = percent == nil ? nil : shares.reduce(0, +)
        self.detail = detail
        self.percent = percent
        self.emptyLabel = emptyLabel
        self.segments = segments
        self.limit = limit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text("Context window")
                    .font(Font.av(Tokens.textStyle("bodyStrong")))
                    .foregroundStyle(Color.av.textPrimary)
                Spacer(minLength: Tokens.Spacing.s)
                if let percent {
                    Text(percent)
                        .font(Font.av(Tokens.textStyle("bodyStrong")))
                        .foregroundStyle(Color.av.textPrimary)
                }
            }
            if let segments {
                SegmentedMeterBar(segments: segments, limit: limit)
            } else {
                bar
            }
            Text(detail ?? emptyLabel)
                .font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textSecondary)
            if let segments, !segments.isEmpty { MeterLegend(segments: segments) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context window")
        .accessibilityValue(spoken)
    }

    private var spoken: String {
        guard let detail, let percent else { return emptyLabel }
        let parts = (segments ?? []).map { "\($0.name) \($0.figure)" }
        return ([detail, percent] + parts).joined(separator: ", ")
    }

    private var bar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.av.bgRaised)
                if let fraction, fraction > 0 {
                    Capsule()
                        .fill(Color.av.accentChart)
                        .frame(width: max(Tokens.Spacing.xs, proxy.size.width * fraction))
                }
            }
        }
        .frame(height: Tokens.Spacing.s)
    }
}

#Preview("ContextMeter · Dark") {
    PreviewPanel(scheme: .dark) {
        ContextMeter(fraction: 0.06, detail: "12.4K of 200K tokens", percent: "6%")
    }
}

#Preview("ContextMeter · Segmented") {
    PreviewPanel(scheme: .dark) {
        ContextMeter(
            segments: [
                MeterSegment(
                    id: "s", name: "System prompt", value: 20, tint: .violet, figure: "20K"),
                MeterSegment(id: "t", name: "Tool results", value: 40, tint: .teal, figure: "40K"),
                MeterSegment(id: "f", name: "Free", value: 140, tint: nil, figure: "140K"),
            ], limit: 200, detail: "60K of 200K tokens", percent: "30%")
    }
}

#Preview("ContextMeter · Light") {
    PreviewPanel(scheme: .light) {
        ContextMeter(fraction: nil, detail: nil, percent: nil)
    }
}
