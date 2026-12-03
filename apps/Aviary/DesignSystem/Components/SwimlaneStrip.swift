import SwiftUI

/// One clock label under the lanes.
public struct SwimlaneAxisLabel: Equatable, Sendable {
    public let fraction: Double
    public let text: String

    public init(fraction: Double, text: String) {
        self.fraction = fraction
        self.text = text
    }
}

/// How one mark of an extra lane is drawn: a symbol in a colour, instead of a bar.
public struct SwimlaneMarkStyle: Equatable {
    public let symbol: String
    public let color: Color

    public init(symbol: String, color: Color) {
        self.symbol = symbol
        self.color = color
    }
}

/// An extra lane under the three of the spec (Files, Memory): a name and its marks. A mark
/// whose id is in `markStyles` is drawn as its symbol; the others as a bar.
public struct SwimlaneLaneSpec: Equatable {
    public enum Style: Sendable { case files, memory }
    public let name: String
    public let style: Style
    public let items: [SwimlaneItem]
    public let markStyles: [Int: SwimlaneMarkStyle]

    public init(
        name: String, style: Style, items: [SwimlaneItem],
        markStyles: [Int: SwimlaneMarkStyle] = [:]
    ) {
        self.name = name
        self.style = style
        self.items = items
        self.markStyles = markStyles
    }
}

/// A thin line across the lanes with a small label, where a turn starts.
public struct SwimlaneVLine: Equatable, Sendable {
    public let x: Double
    public let label: String

    public init(x: Double, label: String) {
        self.x = x
        self.label = label
    }
}

/// Three lanes, Input, Model and Tools, with coloured segments over the run's duration; gaps
/// as amber bands across all lanes, alerts as red lines (4.6, 5.4). Marks are at least 4 pt
/// wide. The strip extends smoothly as the run grows; with Reduce Motion on it does not
/// animate (4.8). The x axis is in any unit the caller picks: seconds, turns or model calls.
/// With `onSelect` a click on a mark gives the id of its item.
public struct SwimlaneStrip: View {
    let items: [SwimlaneItem]
    let duration: TimeInterval
    let onSelect: ((Int) -> Void)?
    /// The selected span, in the same units as the items; drawn as a band over the lanes.
    let selection: ClosedRange<Double>?
    /// A drag across the lanes gives the span it covered, in the same units as the items.
    let onDragSelect: ((ClosedRange<Double>) -> Void)?
    /// Clock labels under the lanes, each at a part (0 to 1) of the axis.
    let axisLabels: [SwimlaneAxisLabel]
    let extraLanes: [SwimlaneLaneSpec]
    let turnLines: [SwimlaneVLine]
    /// Idle time left out of the axis: a dashed line and the length, at the place.
    let breaks: [SwimlaneVLine]
    /// Places to mark across all lanes, such as the events of one host.
    let highlights: [Double]

    private var laneCount: Int { 3 + extraLanes.count }
    private var laneArea: Double { SwimlaneMetrics.laneHeight * Double(laneCount) }
    private var hasTopRow: Bool { !turnLines.isEmpty || !breaks.isEmpty }
    @State private var dragging: ClosedRange<Double>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        items: [SwimlaneItem], duration: TimeInterval, onSelect: ((Int) -> Void)? = nil,
        selection: ClosedRange<Double>? = nil,
        onDragSelect: ((ClosedRange<Double>) -> Void)? = nil, axisLabels: [SwimlaneAxisLabel] = [],
        extraLanes: [SwimlaneLaneSpec] = [], turnLines: [SwimlaneVLine] = [],
        breaks: [SwimlaneVLine] = [], highlights: [Double] = []
    ) {
        self.axisLabels = axisLabels
        self.extraLanes = extraLanes
        self.turnLines = turnLines
        self.breaks = breaks
        self.highlights = highlights
        self.items = items
        self.duration = duration
        self.onSelect = onSelect
        self.selection = selection
        self.onDragSelect = onDragSelect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if hasTopRow { topRow }
            lanesRow
            if !axisLabels.isEmpty { axis }
        }
        .padding(Tokens.Spacing.s)
        .frame(
            height: 2 * Tokens.Spacing.s + laneArea
                + (axisLabels.isEmpty ? 0 : SwimlaneMetrics.axisHeight)
                + (hasTopRow ? SwimlaneMetrics.axisHeight : 0)
        )
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            SwimlaneLayout.spoken(items, duration: duration)
                + (axisLabels.isEmpty
                    ? ""
                    : ", from \(axisLabels.first?.text ?? "") to \(axisLabels.last?.text ?? "")")
        )
    }

    /// The clock under the lanes: the first label starts at the left edge, the last ends at the
    /// right edge, the others are centred on their place.
    private var axis: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Color.clear.frame(width: SwimlaneMetrics.labelWidth, height: 1)
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    ForEach(Array(axisLabels.enumerated()), id: \.offset) { index, label in
                        let x = proxy.size.width * min(1, max(0, label.fraction))
                        Text(verbatim: label.text)
                            .font(Font.av(Tokens.textStyle("mono")))
                            .foregroundStyle(Color.av.textTertiary)
                            .fixedSize()
                            .position(
                                x: x, y: SwimlaneMetrics.axisHeight / 2
                            )
                            .offset(x: Self.shift(index: index, count: axisLabels.count))
                    }
                }
            }
        }
        .frame(height: SwimlaneMetrics.axisHeight)
        .accessibilityHidden(true)
    }

    /// Moves the first and last label inwards by half a label, so they do not leave the card.
    private static func shift(index: Int, count: Int) -> Double {
        if index == 0 { return SwimlaneMetrics.labelHalfWidth }
        if index == count - 1 { return -SwimlaneMetrics.labelHalfWidth }
        return 0
    }

    /// The labels of the turn lines and the idle breaks, above the lanes.
    private var topRow: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Color.clear.frame(width: SwimlaneMetrics.labelWidth, height: 1)
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    ForEach(Array(turnLines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line.label)
                            .font(Font.av(Tokens.textStyle("caption")))
                            .foregroundStyle(Color.av.textTertiary)
                            .fixedSize()
                            .offset(x: place(line.x, proxy.size.width) + 2)
                    }
                    ForEach(Array(breaks.enumerated()), id: \.offset) { _, mark in
                        Text(verbatim: mark.label)
                            .font(Font.av(Tokens.textStyle("caption")).italic())
                            .foregroundStyle(Color.av.relaxed)
                            .frame(width: 90, alignment: .trailing)
                            // Left of the seam, so it does not sit on the next turn's label.
                            .offset(x: place(mark.x, proxy.size.width) - 92, y: 0)
                    }
                }
            }
        }
        .frame(height: SwimlaneMetrics.axisHeight)
        .accessibilityHidden(true)
    }

    private func place(_ x: Double, _ width: Double) -> Double {
        guard duration > 0 else { return 0 }
        return min(width, max(0, x / duration * width))
    }

    private var lanesRow: some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.s) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(TimelineLane.allCases, id: \.self) { lane in
                    Text(lane.rawValue)
                        .avTextStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                        .frame(height: SwimlaneMetrics.laneHeight, alignment: .leading)
                }
                ForEach(extraLanes, id: \.name) { lane in
                    Text(lane.name)
                        .avTextStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                        .frame(height: SwimlaneMetrics.laneHeight, alignment: .leading)
                }
            }
            .frame(width: SwimlaneMetrics.labelWidth, alignment: .leading)
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    lanes(width: proxy.size.width)
                    bands(width: proxy.size.width)
                    alerts(width: proxy.size.width)
                    marks(width: proxy.size.width)
                    selectionBand(width: proxy.size.width)
                }
                .contentShape(Rectangle())
                .gesture(
                    drag(width: proxy.size.width), including: onDragSelect == nil ? .subviews : .all
                )
                .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: duration)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: items)
            }
        }
        .frame(height: laneArea)
    }

    /// Turn lines, idle breaks and highlighted places, across all lanes.
    private func marks(width: Double) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(turnLines.enumerated()), id: \.offset) { _, line in
                Rectangle()
                    .fill(Color.av.textTertiary.opacity(0.6))
                    .frame(width: 1, height: laneArea)
                    .offset(x: place(line.x, width))
            }
            ForEach(Array(breaks.enumerated()), id: \.offset) { _, mark in
                Path { path in
                    path.move(to: CGPoint(x: place(mark.x, width), y: 0))
                    path.addLine(to: CGPoint(x: place(mark.x, width), y: laneArea))
                }
                .stroke(Color.av.relaxed, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            ForEach(Array(highlights.enumerated()), id: \.offset) { _, x in
                Rectangle()
                    .fill(Color.av.accent.opacity(0.85))
                    .frame(width: 1.5, height: laneArea)
                    .offset(x: place(x, width))
            }
        }
        .allowsHitTesting(false)
    }

    private func lanes(width: Double) -> some View {
        VStack(spacing: 0) {
            ForEach(TimelineLane.allCases, id: \.self) { lane in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.av.separator)
                        .frame(height: ComponentMetrics.iconButtonBorder)
                    ForEach(SwimlaneLayout.items(in: lane, of: items)) { item in
                        let frame = SwimlaneLayout.frame(
                            start: item.start, end: item.end, duration: duration, width: width)
                        RoundedRectangle(cornerRadius: Tokens.Radius.statusSquare)
                            .fill(colour(item))
                            .frame(width: frame.width, height: SwimlaneMetrics.segmentHeight)
                            .offset(x: frame.x)
                        if onSelect != nil {
                            // A wider target than the mark, so a thin mark can be hit.
                            let hit = max(frame.width, SwimlaneMetrics.hitWidth)
                            Color.clear
                                .frame(width: hit, height: SwimlaneMetrics.laneHeight)
                                .contentShape(Rectangle())
                                .offset(x: max(0, frame.x - (hit - frame.width) / 2))
                                .onTapGesture { onSelect?(item.id) }
                        }
                    }
                }
                .frame(height: SwimlaneMetrics.laneHeight)
            }
            ForEach(extraLanes, id: \.name) { lane in
                laneRow(lane, width: width)
            }
        }
    }

    private func laneRow(_ lane: SwimlaneLaneSpec, width: Double) -> some View {
        ZStack(alignment: .leading) {
            Rectangle().fill(Color.av.separator)
                .frame(height: ComponentMetrics.iconButtonBorder)
            ForEach(lane.items) { item in
                let frame = SwimlaneLayout.frame(
                    start: item.start, end: item.end, duration: duration, width: width)
                if let glyph = lane.markStyles[item.id] {
                    Image(systemName: glyph.symbol)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(glyph.color)
                        .frame(width: 12, height: SwimlaneMetrics.segmentHeight)
                        .offset(x: max(0, frame.x + frame.width / 2 - 6))
                } else {
                    RoundedRectangle(cornerRadius: Tokens.Radius.statusSquare)
                        .fill(lane.style == .memory ? Color.av.relaxed : Color.av.accent)
                        .frame(width: frame.width, height: SwimlaneMetrics.segmentHeight)
                        .offset(x: frame.x)
                }
                if onSelect != nil {
                    let hit = max(frame.width, SwimlaneMetrics.hitWidth)
                    Color.clear
                        .frame(width: hit, height: SwimlaneMetrics.laneHeight)
                        .contentShape(Rectangle())
                        .offset(x: max(0, frame.x - (hit - frame.width) / 2))
                        .onTapGesture { onSelect?(item.id) }
                }
            }
        }
        .frame(height: SwimlaneMetrics.laneHeight)
    }

    /// The part of the lanes the person selected, or is selecting.
    private func selectionBand(width: Double) -> some View {
        ZStack(alignment: .topLeading) {
            if let range = dragging ?? selection, duration > 0, width > 0 {
                let frame = SwimlaneLayout.frame(
                    start: range.lowerBound, end: range.upperBound, duration: duration,
                    width: width)
                Rectangle()
                    .fill(Color.av.accent.opacity(0.18))
                    .overlay(Rectangle().stroke(Color.av.accent, lineWidth: 1))
                    .frame(width: frame.width, height: laneArea)
                    .offset(x: frame.x)
                    .allowsHitTesting(false)
            }
        }
    }

    private func drag(width: Double) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                guard width > 0, duration > 0 else { return }
                dragging = span(value.startLocation.x, value.location.x, width: width)
            }
            .onEnded { value in
                defer { dragging = nil }
                guard width > 0, duration > 0 else { return }
                onDragSelect?(span(value.startLocation.x, value.location.x, width: width))
            }
    }

    private func span(_ a: Double, _ b: Double, width: Double) -> ClosedRange<Double> {
        func unit(_ x: Double) -> Double { min(max(x, 0), width) / width * duration }
        return min(unit(a), unit(b))...max(unit(a), unit(b))
    }

    private func bands(width: Double) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(SwimlaneLayout.bands(of: items)) { item in
                let frame = SwimlaneLayout.frame(
                    start: item.start, end: item.end, duration: duration, width: width)
                Rectangle()
                    .fill(
                        (Color.av.lane(item.type) ?? Color.av.relaxed).opacity(
                            SwimlaneMetrics.bandOpacity)
                    )
                    .frame(width: frame.width, height: laneArea)
                    .offset(x: frame.x)
            }
        }
    }

    private func alerts(width: Double) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(SwimlaneLayout.alerts(of: items)) { item in
                let frame = SwimlaneLayout.frame(
                    start: item.start, end: item.start, duration: duration, width: width)
                Rectangle()
                    .fill(Color.av.lane(item.type) ?? Color.av.laneToolFailed)
                    .frame(width: frame.width, height: laneArea)
                    .offset(x: frame.x)
            }
        }
    }

    private func colour(_ item: SwimlaneItem) -> Color {
        if item.failed && item.type.word == "TOOL" { return Color.av.laneToolFailed }
        return Color.av.lane(item.type) ?? Color.av.laneToolFailed
    }
}

private enum SwimlaneMetrics {
    // Spec 5.4: the swimlane card is 72 pt tall.
    static let cardHeight = 72.0
    // Spec is silent: three lanes share the height left after the card padding, and a
    // segment is a little shorter than its lane.
    static let laneHeight = (cardHeight - 2 * Tokens.Spacing.s) / 3
    static let segmentHeight = 10.0
    /// The room for the clock labels under the lanes.
    static let axisHeight = 16.0
    /// The width of the column with the lane names, so the clock lines up with the lanes.
    static let labelWidth = 44.0
    /// Half the width of an `HH:mm:ss` label in the mono caption, for the first and last one.
    static let labelHalfWidth = 26.0
    /// The narrowest click target of a mark.
    static let hitWidth = 12.0
    // Spec is silent on the strength of the amber band; the tint used elsewhere is 14%, a
    // band over marks needs more to be seen.
    static let bandOpacity = 0.35
}

extension SwimlaneItem {
    /// A run of 10 minutes with all kinds of marks, for previews and tests.
    public static var fixtures: [SwimlaneItem] {
        let t = SwimlaneItem.type(named:)
        return [
            SwimlaneItem(id: 1, type: t("SYSTEM"), start: 0),
            SwimlaneItem(id: 2, type: t("USER"), start: 2),
            SwimlaneItem(id: 3, type: t("CONTEXT"), start: 4),
            SwimlaneItem(id: 4, type: t("ASSISTANT"), start: 8, end: 60),
            SwimlaneItem(id: 5, type: t("TOOL"), start: 60, end: 140),
            SwimlaneItem(id: 6, type: t("ASSISTANT"), start: 150, end: 260),
            SwimlaneItem(id: 7, type: t("TOOL"), start: 260, end: 330, failed: true),
            SwimlaneItem(id: 8, type: t("GAP"), start: 340, end: 400),
            SwimlaneItem(id: 9, type: t("BLOCKED"), start: 420),
            SwimlaneItem(id: 10, type: t("ASSISTANT"), start: 430, end: 590),
            SwimlaneItem(id: 11, type: t("APPLY"), start: 598),
        ]
    }
}

#Preview("SwimlaneStrip · Dark") {
    PreviewPanel(scheme: .dark) {
        SwimlaneStrip(items: SwimlaneItem.fixtures, duration: 600).frame(width: 640)
    }
}

#Preview("SwimlaneStrip · Light") {
    PreviewPanel(scheme: .light) {
        SwimlaneStrip(items: SwimlaneItem.fixtures, duration: 600).frame(width: 640)
    }
}
