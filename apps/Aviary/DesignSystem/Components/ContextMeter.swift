import SwiftUI

/// One part of a segmented meter: a name, a value in the unit of the meter's limit, its colour
/// (nil for the free space, drawn as the bar's track) and the figure the legend shows for it.
public struct MeterSegment: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let value: Double
    public let part: DataPart?
    public let figure: String

    public init(id: String, name: String, value: Double, part: DataPart?, figure: String) {
        self.id = id
        self.name = name
        self.value = value
        self.part = part
        self.figure = figure
    }
}

/// A meter with more parts than a chart has colours: the three largest
/// have one each and the rest shares the fourth.
public enum MeterParts {
    public static let otherName = "Other"

    /// The same segments in the same order, each with its colour by size. The free space keeps
    /// none.
    public static func ranked(_ segments: [MeterSegment]) -> [MeterSegment] {
        let bySize = segments.indices.filter { segments[$0].part != nil }
            .sorted { (segments[$0].value, $1) > (segments[$1].value, $0) }
        var places: [Int: DataPart] = [:]
        for (place, index) in bySize.enumerated() { places[index] = .at(place) }
        return segments.enumerated().map { index, segment in
            MeterSegment(
                id: segment.id, name: segment.name, value: segment.value, part: places[index],
                figure: segment.figure)
        }
    }

    /// The rows of a legend: the strongest first, the free space at the end.
    public static func strongestFirst(_ segments: [MeterSegment]) -> [MeterSegment] {
        segments.enumerated().sorted { a, b in
            if (a.element.part == nil) != (b.element.part == nil) { return b.element.part == nil }
            guard a.element.part != nil, a.element.value != b.element.value else {
                return a.offset < b.offset
            }
            return a.element.value > b.element.value
        }.map(\.element)
    }

    /// What the bar draws of `ranked` segments: the largest first, then the rest as one.
    static func grouped(_ segments: [MeterSegment]) -> [MeterSegment] {
        let large = segments.filter { $0.part != nil && $0.part != .rest }
            .sorted { ($0.part?.rawValue ?? 0) < ($1.part?.rawValue ?? 0) }
        let rest = segments.filter { $0.part == .rest }
        guard rest.count > 1 else { return large + rest }
        return large + [
            MeterSegment(
                id: otherName, name: otherName, value: rest.reduce(0) { $0 + max(0, $1.value) },
                part: .rest, figure: "")
        ]
    }
}

extension AviaryColors {
    /// A usage bar: `data1`, and `relaxed` or `degraded` only near its limit.
    public func usage(_ fraction: Double) -> Color { named(UsageBar.token(fraction)) }
}

enum UsageBar {
    // Where a bar is near its limit.
    static let warnAt = 0.8
    static let badAt = 0.9

    static func token(_ fraction: Double) -> String {
        if fraction >= badAt { return "degraded" }
        return fraction >= warnAt ? "relaxed" : DataPart.first.token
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

    /// "12%", and "under 1%" for a part that is there and has less: "0%" would say it is not.
    public static func percent(_ fraction: Double) -> String {
        guard fraction.isFinite, fraction > 0 else { return "0%" }
        if fraction < 0.01 { return "under 1%" }
        return "\(Int((min(1, fraction) * 100).rounded()))%"
    }
}

/// The colour of the track of every meter: the line at 60 percent.
struct MeterTrack: ShapeStyle {
    static let strength = 0.6
    func resolve(in environment: EnvironmentValues) -> Color {
        Color.av.separator.opacity(Self.strength)
    }
}

/// The track of every meter, fully round, without a line around it.
private struct MeterFrame: ViewModifier {
    func body(content: Content) -> some View {
        content.background(MeterTrack()).clipShape(Capsule())
    }
}

/// A segmented bar: one coloured part per segment with a 2 pt gap between them, on the track of
/// a meter. Parts that fill the limit fill the track to its round end. Marks stand at fractions of the bar (for example the warn and act marks). The names and
/// numbers stand in the legend.
public struct SegmentedMeterBar: View {
    public static let height = Tokens.Spacing.s
    static let gap = 2.0
    static let markWidth = 2.0

    let segments: [MeterSegment]
    let limit: Double
    let marks: [Double]

    /// - Parameter keepsOrder: true for parts that follow each other, such as turns; otherwise the
    ///   largest part stands first and the rest is one part at the end.
    public init(
        segments: [MeterSegment], limit: Double, marks: [Double] = [], keepsOrder: Bool = false
    ) {
        self.segments = keepsOrder ? segments : MeterParts.grouped(segments)
        self.limit = limit
        self.marks = marks
    }

    public var body: some View {
        let drawn = segments.filter { $0.part != nil }
        let shares = MeterShares.fractions(drawn.map(\.value), limit: limit)
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(Array(drawn.enumerated()), id: \.element.id) { index, segment in
                        let w = width * shares[index]
                        if w > 0 {
                            // The gap stands between two parts, never before the end of the track.
                            let gap = shares[(index + 1)...].contains { $0 > 0 }
                            Rectangle()
                                .fill(segment.part.map { Color.av.data($0) } ?? Color.clear)
                                .frame(width: gap ? max(1, w - Self.gap) : w)
                                .padding(.trailing, gap && w > Self.gap + 1 ? Self.gap : 0)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: width, alignment: .leading)
                ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                    // The line in the ground's colour keeps the mark visible on any part.
                    Rectangle()
                        .fill(Color.av.textPrimary)
                        .frame(width: Self.markWidth)
                        .padding(.horizontal, 1)
                        .background(Color.av.bgCard)
                        .offset(x: width * min(1, max(0, mark)) - Self.markWidth)
                }
            }
        }
        .frame(height: Self.height)
        .modifier(MeterFrame())
        .accessibilityHidden(true)
    }
}

/// The dot before a name in a legend: the colour of the part in the bar, and an empty ring for the
/// free space, which is the bar's track.
public struct MeterDot: View {
    let part: DataPart?

    public init(_ part: DataPart?) { self.part = part }

    public var body: some View {
        Group {
            if let part {
                Circle().fill(Color.av.data(part))
            } else {
                Circle().strokeBorder(Color.av.fieldBorder, lineWidth: 1)
            }
        }
        .frame(width: Tokens.Spacing.s, height: Tokens.Spacing.s)
        .accessibilityHidden(true)
    }
}

/// The legend of a segmented meter: a dot, the name and the figure of each segment, in a grid, the
/// strongest first. The three largest have a colour each; the others stand under "Other", which a
/// click opens.
public struct MeterLegend: View {
    let large: [MeterSegment]
    let rest: [MeterSegment]
    let free: [MeterSegment]
    let limit: Double?
    let otherText: (([MeterSegment]) -> String)?
    @State private var isOpen = false

    /// `segments` are `MeterParts.ranked`. With the bar's limit "Other" shows its share of it, or
    /// what `otherText` makes of its parts, so that it has the unit of the rows beside it.
    public init(
        segments: [MeterSegment], limit: Double? = nil,
        otherText: (([MeterSegment]) -> String)? = nil
    ) {
        self.otherText = otherText
        let sorted = MeterParts.strongestFirst(segments)
        let small = sorted.filter { $0.part == .rest }
        // One small part needs no group: it stands for itself.
        let grouped = small.count > 1
        self.large = sorted.filter { $0.part != nil && (!grouped || $0.part != .rest) }
        self.rest = grouped ? small : []
        self.free = sorted.filter { $0.part == nil }
        self.limit = limit
    }

    /// The share of the small parts together, or how many they are when that is not known.
    var otherFigure: String {
        if let otherText { return otherText(rest) }
        let sum = rest.reduce(0) { $0 + max(0, $1.value) }
        guard let limit, limit > 0, sum > 0 else { return "\(rest.count) parts" }
        return MeterShares.percent(sum / limit)
    }

    public var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)],
            alignment: .leading, spacing: Tokens.Spacing.s
        ) {
            ForEach(large) { row($0) }
            if !rest.isEmpty {
                other
                if isOpen { ForEach(rest) { row($0) } }
            }
            ForEach(free) { row($0) }
        }
    }

    private var other: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: Tokens.Spacing.xs) {
                row(
                    MeterSegment(
                        id: MeterParts.otherName, name: MeterParts.otherName, value: 0,
                        part: .rest, figure: otherFigure))
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(Font.av(symbol: Tokens.SymbolSize.small))
                    .foregroundStyle(Color.av.textTertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isOpen ? "Hide the small parts" : "Show the small parts")
    }

    private func row(_ segment: MeterSegment) -> some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.s) {
            MeterDot(segment.part).padding(.top, Tokens.Spacing.xs)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: segment.name)
                    .font(Font.av(Tokens.textStyle("caption")))
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(2)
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

/// A bar for the use of a model's window, with the percent in words beside its name and the tokens
/// used of the window's size under it. When the agent reported nothing it shows an empty bar that
/// says so. The segmented form draws the segmented bar with a legend of its parts below it.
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
    var otherText: (([MeterSegment]) -> String)?

    public init(
        fraction: Double?, detail: String?, percent: String?, emptyLabel: String = "Not known"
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
        emptyLabel: String = "Not known", otherText: (([MeterSegment]) -> String)? = nil
    ) {
        self.otherText = otherText
        let shares = MeterShares.fractions(
            segments.filter { $0.part != nil }.map(\.value), limit: limit)
        self.fraction = percent == nil ? nil : shares.reduce(0, +)
        self.detail = detail
        self.percent = percent
        self.emptyLabel = emptyLabel
        self.segments = MeterParts.strongestFirst(MeterParts.ranked(segments))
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
                    Text(verbatim: "\(percent) in use")
                        .font(Font.av(Tokens.textStyle("body")).monospacedDigit())
                        .foregroundStyle(Color.av.textPrimary)
                        .fixedSize()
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
            if let segments, !segments.isEmpty {
                MeterLegend(segments: segments, limit: limit, otherText: otherText)
            }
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
            if let fraction, fraction > 0 {
                Rectangle()
                    .fill(Color.av.usage(fraction))
                    .frame(
                        width: max(Tokens.Spacing.xs, proxy.size.width * min(1, fraction)))
            }
        }
        .frame(height: SegmentedMeterBar.height)
        .modifier(MeterFrame())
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
                    id: "s", name: "System prompt", value: 20, part: .rest, figure: "20K"),
                MeterSegment(id: "t", name: "Tool results", value: 40, part: .rest, figure: "40K"),
                MeterSegment(id: "f", name: "Free", value: 140, part: nil, figure: "140K"),
            ], limit: 200, detail: "60K of 200K tokens", percent: "30%")
    }
}

#Preview("ContextMeter · Light") {
    PreviewPanel(scheme: .light) {
        ContextMeter(fraction: nil, detail: nil, percent: nil)
    }
}
