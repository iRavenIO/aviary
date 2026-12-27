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

/// How one mark of an extra lane is drawn: a symbol instead of a bar. The name says what it is,
/// such as "Read"; it is the help of the mark and is read by VoiceOver.
public struct SwimlaneMarkStyle: Equatable, Sendable {
    public let symbol: String
    public let name: String

    public init(symbol: String, name: String) {
        self.symbol = symbol
        self.name = name
    }
}

/// Marks that stand so close that they would lie on each other, drawn as one mark with a number.
struct SwimlaneCluster: Equatable {
    var ids: [Int]
    /// The middle of the mark that is drawn: of the first one.
    let middle: Double

    /// Puts each mark to the one before it when their middles are nearer than the drawn mark
    /// needs. The marks that are left never touch.
    static func of(_ marks: [(id: Int, middle: Double)]) -> [SwimlaneCluster] {
        var out: [SwimlaneCluster] = []
        for mark in marks.sorted(by: { ($0.middle, $0.id) < ($1.middle, $1.id) }) {
            if let last = out.last, mark.middle - last.middle < room(count: last.ids.count + 1) {
                out[out.count - 1].ids.append(mark.id)
            } else {
                out.append(SwimlaneCluster(ids: [mark.id], middle: mark.middle))
            }
        }
        return out
    }

    /// The width of a mark: 16 pt, and more for a number of three figures.
    static func width(count: Int) -> Double {
        let mark = SwimlaneMetrics.markWidth
        return max(mark, Double("\(count)".count) * SwimlaneMetrics.figureWidth + mark / 2)
    }

    /// From the middle of a mark to the middle of the next one.
    static func room(count: Int) -> Double { (width(count: count) + SwimlaneMetrics.markWidth) / 2 }

    /// "3 marks: 2 Read, 1 Write"; one mark has just its name.
    static func words(_ names: [String]) -> String {
        guard names.count > 1 else { return names.first ?? "" }
        return "\(names.count) marks: " + counted(names)
    }

    /// "2 Read, 1 Write", in the order in which they first come.
    static func counted(_ names: [String]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for name in names {
            if counts[name] == nil { order.append(name) }
            counts[name, default: 0] += 1
        }
        return order.map { "\(counts[$0] ?? 0) \($0)" }.joined(separator: ", ")
    }
}

/// An extra lane under the three main ones (Files, Memory): a name and its marks. A mark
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

    /// "Files: 2 Read, 1 Write" or "Memory: 3 marks"; nil when the lane is empty.
    var spoken: String? {
        guard !items.isEmpty else { return nil }
        let names = items.compactMap { markStyles[$0.id]?.name }
        guard !names.isEmpty else {
            return "\(name): \(items.count) \(items.count == 1 ? "mark" : "marks")"
        }
        return "\(name): " + SwimlaneCluster.counted(names)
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

/// Three lanes, Input, Model and Tools, with bars over the run's duration, all in `data1` and red for
/// what failed: the kind of an event stands in its badge and not here; gaps as amber
/// bands across all lanes, alerts as red lines, each with an icon. Marks are
/// at least 4 pt wide. A drag or the arrow keys select a part of the time. The strip extends
/// smoothly as the run grows; with Reduce Motion on it does not animate. The x axis
/// is in any unit the caller picks: seconds, turns or model calls. With `onSelect` a click
/// on a mark gives the id of its item.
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
    /// False where the caller draws the card, with a head over the lanes.
    let framed: Bool
    /// A click on a mark that stands for several gives the span they fill. The caller answers
    /// false when it cannot show it larger; the click then opens the first of them.
    let onOpenCluster: ((ClosedRange<Double>) -> Bool)?

    private var laneCount: Int { 3 + extraLanes.count }
    private var laneArea: Double { SwimlaneMetrics.laneHeight * Double(laneCount) }
    private var hasTopRow: Bool { !turnLines.isEmpty || !breaks.isEmpty }
    @State private var dragging: ClosedRange<Double>?
    /// The selection the arrow keys made last. The caller may round it to its events, so the next
    /// key goes on from here and not from the rounded one.
    @State private var keyed: ClosedRange<Double>?
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        items: [SwimlaneItem], duration: TimeInterval, onSelect: ((Int) -> Void)? = nil,
        selection: ClosedRange<Double>? = nil,
        onDragSelect: ((ClosedRange<Double>) -> Void)? = nil, axisLabels: [SwimlaneAxisLabel] = [],
        extraLanes: [SwimlaneLaneSpec] = [], turnLines: [SwimlaneVLine] = [],
        breaks: [SwimlaneVLine] = [], highlights: [Double] = [], framed: Bool = true,
        onOpenCluster: ((ClosedRange<Double>) -> Bool)? = nil
    ) {
        self.framed = framed
        self.onOpenCluster = onOpenCluster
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
        .frame(
            height: laneArea
                + (axisLabels.isEmpty ? 0 : SwimlaneMetrics.axisHeight)
                + (hasTopRow ? SwimlaneMetrics.axisHeight : 0)
        )
        .modifier(SwimlaneCard(framed: framed))
        .logFocusRing(focused, radius: framed ? Tokens.Radius.card : Tokens.Radius.laneMark)
        .focusable(onDragSelect != nil)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            step(forward: press.key == .rightArrow, extend: press.modifiers.contains(.shift))
                ? .handled : .ignored
        }
        .onChange(of: selection) { if selection == nil { keyed = nil } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            SwimlaneLayout.spoken(items, duration: duration)
                + (axisLabels.isEmpty
                    ? ""
                    : ", from \(axisLabels.first?.text ?? "") to \(axisLabels.last?.text ?? "")")
                + extraLanes.compactMap(\.spoken).map { ". " + $0 }.joined()
        )
        .modifier(
            SwimlaneSpokenSelection(
                value: onDragSelect == nil
                    ? nil : SwimlaneSelection.spoken(selection, duration: duration),
                onStep: { _ = step(forward: $0, extend: false) }))
    }

    /// One press of an arrow key; false when there is nothing to select.
    private func step(forward: Bool, extend: Bool) -> Bool {
        guard let onDragSelect else { return false }
        // A selection made since by a drag or a menu counts, not the one of the keys.
        var base = selection
        if let keyed, let selection,
            abs(keyed.lowerBound - selection.lowerBound) <= duration / SwimlaneSelection.steps,
            abs(keyed.upperBound - selection.upperBound) <= duration / SwimlaneSelection.steps
        {
            base = keyed
        }
        guard
            let next = SwimlaneSelection.moved(
                base, forward: forward, extend: extend, duration: duration)
        else { return false }
        keyed = next
        onDragSelect(next)
        return true
    }

    /// The clock under the lanes: the first label starts at the left edge, the last ends at the
    /// right edge, the others are centred on their place.
    private var axis: some View {
        HStack(spacing: Tokens.Spacing.s) {
            Color.clear.frame(width: SwimlaneMetrics.labelWidth, height: 1)
            GeometryReader { proxy in
                let places = axisLabels.enumerated().map { index, label in
                    proxy.size.width * min(1, max(0, label.fraction))
                        + Self.shift(index: index, count: axisLabels.count)
                }
                let shown = SwimlaneSelection.shownLabels(
                    at: places, room: SwimlaneMetrics.axisLabelWidth, keepsLast: true,
                    endRoom: SwimlaneMetrics.axisEndRoom)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(axisLabels.enumerated()), id: \.offset) { index, label in
                        if shown.contains(index) {
                            Text(verbatim: label.text)
                                .font(Font.av(Tokens.textStyle("mono")))
                                .foregroundStyle(Color.av.textSecondary)
                                .fixedSize()
                                .position(x: places[index], y: SwimlaneMetrics.axisHeight / 2)
                        }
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
                let width = proxy.size.width
                let places = turnLines.map { place($0.x, width) }
                let shown = SwimlaneSelection.shownLabels(
                    at: places, room: SwimlaneMetrics.turnLabelWidth, end: width)
                let taken = shown.map { places[$0] }
                ZStack(alignment: .topLeading) {
                    ForEach(Array(turnLines.enumerated()), id: \.offset) { index, line in
                        if shown.contains(index) {
                            Text(verbatim: line.label)
                                .font(Font.av(Tokens.textStyle("caption")))
                                .foregroundStyle(Color.av.textSecondary)
                                .fixedSize()
                                .offset(x: places[index] + 2)
                        }
                    }
                    ForEach(Array(breaks.enumerated()), id: \.offset) { _, mark in
                        let seam = place(mark.x, width)
                        // Left of the seam, and only where no turn's label stands.
                        let free = !taken.contains {
                            $0 < seam - 2
                                && $0 + SwimlaneMetrics.turnLabelWidth
                                    > seam - SwimlaneMetrics.breakLabelWidth
                        }
                        if free && seam >= SwimlaneMetrics.breakLabelWidth {
                            Text(verbatim: mark.label)
                                .font(Font.av(Tokens.textStyle("caption")))
                                .foregroundStyle(Color.av.relaxed)
                                .lineLimit(1)
                                .frame(width: SwimlaneMetrics.breakLabelWidth, alignment: .trailing)
                                .offset(x: seam - SwimlaneMetrics.breakLabelWidth - 2)
                        }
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
                    laneName(lane.rawValue)
                }
                ForEach(extraLanes, id: \.name) { lane in laneName(lane.name) }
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
                .animation(
                    reduceMotion ? nil : .easeOut(duration: Tokens.Motion.move), value: duration
                )
                .animation(
                    reduceMotion ? nil : .easeOut(duration: Tokens.Motion.move), value: items)
            }
        }
        .frame(height: laneArea)
    }

    private func laneName(_ name: String) -> some View {
        Text(name)
            .avTextStyle("caption")
            .foregroundStyle(Color.av.textSecondary)
            .lineLimit(1)
            .frame(height: SwimlaneMetrics.laneHeight, alignment: .leading)
    }

    private var track: some View {
        RoundedRectangle(cornerRadius: Tokens.Radius.laneMark)
            .fill(Color.av.bgWindow)
            .frame(height: SwimlaneMetrics.trackHeight)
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
                    .fill(Color.av.data(.first))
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
                    track
                    ForEach(SwimlaneLayout.items(in: lane, of: items)) { item in
                        let frame = SwimlaneLayout.frame(
                            start: item.start, end: item.end, duration: duration, width: width)
                        RoundedRectangle(cornerRadius: Tokens.Radius.laneMark)
                            .fill(colour(item))
                            .frame(width: frame.width, height: Self.height(item))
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
            track
            ForEach(lane.items) { item in
                let frame = SwimlaneLayout.frame(
                    start: item.start, end: item.end, duration: duration, width: width)
                if lane.markStyles[item.id] == nil {
                    RoundedRectangle(cornerRadius: Tokens.Radius.laneMark)
                        .fill(colour(item))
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
            ForEach(clusters(lane, width: width), id: \.ids) { cluster in
                mark(cluster, of: lane)
                    .offset(
                        x: min(
                            max(
                                0,
                                cluster.middle - SwimlaneCluster.width(count: cluster.ids.count) / 2
                            ),
                            max(0, width - SwimlaneCluster.width(count: cluster.ids.count))))
            }
        }
        .frame(height: SwimlaneMetrics.laneHeight)
    }

    private func clusters(_ lane: SwimlaneLaneSpec, width: Double) -> [SwimlaneCluster] {
        let half = SwimlaneMetrics.markWidth / 2
        return SwimlaneCluster.of(
            lane.items.filter { lane.markStyles[$0.id] != nil }.map { item in
                let frame = SwimlaneLayout.frame(
                    start: item.start, end: item.end, duration: duration, width: width)
                // Where it is drawn: a mark at the edge stands inside it.
                let middle = min(max(half, frame.x + frame.width / 2), max(half, width - half))
                return (id: item.id, middle: middle)
            })
    }

    /// The span of the marks that one number stands for.
    static func span(_ cluster: SwimlaneCluster, of items: [SwimlaneItem]) -> ClosedRange<Double>? {
        let inside = items.filter { cluster.ids.contains($0.id) }
        guard inside.count > 1, let low = inside.map(\.start).min(),
            let high = inside.map(\.end).max(), high > low
        else { return nil }
        return low...high
    }

    /// Opens the one mark, or the part of the time that the number stands for.
    private func open(_ cluster: SwimlaneCluster, of lane: SwimlaneLaneSpec) {
        if let span = Self.span(cluster, of: lane.items), onOpenCluster?(span) == true { return }
        if let first = cluster.ids.first { onSelect?(first) }
    }

    /// One mark of an extra lane: its symbol, or the number of marks that stand here. A click opens
    /// it.
    private func mark(_ cluster: SwimlaneCluster, of lane: SwimlaneLaneSpec) -> some View {
        let styles = cluster.ids.compactMap { lane.markStyles[$0] }
        return Group {
            if styles.count > 1 {
                Text(verbatim: "\(styles.count)")
                    .font(Font.av(Tokens.textStyle("badge")).monospacedDigit())
            } else if let style = styles.first {
                Image(systemName: style.symbol).font(.av(symbol: Tokens.SymbolSize.regular))
            }
        }
        .foregroundStyle(Color.av.textSecondary)
        .frame(
            width: SwimlaneCluster.width(count: styles.count), height: SwimlaneMetrics.trackHeight
        )
        .background {
            if styles.count > 1 { Capsule().fill(Color.av.quietHover) }
        }
        .contentShape(Rectangle())
        .help(SwimlaneCluster.words(styles.map(\.name)))
        .onTapGesture { open(cluster, of: lane) }
    }

    /// The part of the lanes the person selected, or is selecting.
    private func selectionBand(width: Double) -> some View {
        ZStack(alignment: .topLeading) {
            if let range = dragging ?? selection, duration > 0, width > 0 {
                let frame = SwimlaneLayout.frame(
                    start: range.lowerBound, end: range.upperBound, duration: duration,
                    width: width)
                let shape = RoundedRectangle(cornerRadius: Tokens.Radius.laneMark)
                Group {
                    Rectangle()
                        .fill(Color.av.bgCard.opacity(SwimlaneMetrics.outsideOpacity))
                        .frame(width: frame.x, height: laneArea)
                    Rectangle()
                        .fill(Color.av.bgCard.opacity(SwimlaneMetrics.outsideOpacity))
                        .frame(
                            width: max(0, width - frame.x - frame.width), height: laneArea
                        )
                        .offset(x: frame.x + frame.width)
                    shape
                        .fill(Color.av.data(.first).opacity(SwimlaneMetrics.selectionFill))
                        .overlay(
                            shape.strokeBorder(
                                Color.av.data(.first), lineWidth: SwimlaneMetrics.selectionLine)
                        )
                        .frame(width: frame.width, height: laneArea)
                        .offset(x: frame.x)
                }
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
                        Color.av.mark(of: item.type).opacity(SwimlaneMetrics.bandOpacity)
                    )
                    .overlay(alignment: .top) {
                        if frame.width >= Tokens.Spacing.l {
                            spanIcon("eye.slash", Color.av.textPrimary)
                        }
                    }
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
                    .fill(Color.av.mark(of: item.type))
                    .frame(width: frame.width, height: laneArea)
                    .offset(x: frame.x)
                spanIcon(Tokens.Icons.State.warning.symbol, Color.av.mark(of: item.type))
                    .background(Color.av.bgCard)
                    .offset(
                        x: min(
                            max(0, frame.x + (frame.width - Tokens.Spacing.l) / 2),
                            max(0, width - Tokens.Spacing.l)))
            }
        }
    }

    /// The icon at the top of what spans all lanes, so its colour is not alone.
    private func spanIcon(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol)
            .font(.av(symbol: Tokens.SymbolSize.small))
            .foregroundStyle(color)
            .frame(width: Tokens.Spacing.l, height: Tokens.Spacing.l)
    }

    /// A failed call and a blocked request fill the track; the others leave its edges free.
    static func height(_ item: SwimlaneItem) -> Double {
        item.failed || item.type.isAlarm
            ? SwimlaneMetrics.trackHeight : SwimlaneMetrics.segmentHeight
    }

    private func colour(_ item: SwimlaneItem) -> Color {
        item.failed || item.type.isAlarm ? Color.av.degraded : Color.av.data(.first)
    }
}

/// The card of the lanes, where they stand alone.
private struct SwimlaneCard: ViewModifier {
    let framed: Bool

    func body(content: Content) -> some View {
        if framed {
            let shape = RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
            content
                .padding(SwimlaneMetrics.padding)
                .background(Color.av.bgCard, in: shape)
                .overlay(shape.strokeBorder(Color.av.separator, lineWidth: 1))
        } else {
            content
        }
    }
}

/// Lets VoiceOver read the selection and move it, where the lanes take one.
private struct SwimlaneSpokenSelection: ViewModifier {
    let value: String?
    let onStep: (Bool) -> Void

    func body(content: Content) -> some View {
        if let value {
            content
                .accessibilityValue(value)
                .accessibilityHint("Adjust to select a part of the time and to move it")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: onStep(true)
                    case .decrement: onStep(false)
                    @unknown default: break
                    }
                }
        } else {
            content
        }
    }
}

enum SwimlaneMetrics {
    /// The room around the lanes in their card.
    static let padding = Tokens.Spacing.m
    /// One lane: a track in the colour of the ground with the marks on it. A mark that failed or was blocked is as
    /// tall as the track, the others are lower, so the colour is not alone.
    static let laneHeight = trackHeight + Tokens.Spacing.xs
    static let trackHeight = Tokens.Spacing.l
    static let segmentHeight = Tokens.Spacing.m
    /// The room for the clock labels under the lanes.
    static let axisHeight = Tokens.Spacing.l
    /// The column with the lane names: "Memory", "Browser" and "Advisor" with room to spare, so
    /// the clock lines up with the lanes.
    static let labelWidth = Tokens.Spacing.huge + Tokens.Spacing.s
    /// Half the width of an `HH:mm:ss` label in the code font, for the first and last one.
    static let labelHalfWidth = 29.0
    /// The narrowest click target of a mark.
    static let hitWidth = 12.0
    /// The room a label over or under the lanes needs before the next one starts.
    static let turnLabelWidth = 48.0
    static let axisLabelWidth = 66.0
    /// One and a half labels: the first and the last stand alone at their ends.
    static let axisEndRoom = 3 * labelHalfWidth
    static let breakLabelWidth = 100.0
    /// The band of a gap is a quiet tint: its icon says what it is.
    static let bandOpacity = 0.12
    /// A mark of an extra lane, and one figure of the number that stands for several.
    static let markWidth = Tokens.SymbolSize.place
    static let figureWidth = 7.0
    static let selectionLine = 2.0
    static let selectionFill = 0.12
    /// How far the lanes outside the selection step back.
    static let outsideOpacity = 0.55
}

/// The selection of a part of the lanes with the arrow keys, pure so it can be tested. The left
/// and right arrows move the selection; with Shift they move its end.
enum SwimlaneSelection {
    /// The axis has this many steps.
    static let steps = 20.0

    static func moved(
        _ selection: ClosedRange<Double>?, forward: Bool, extend: Bool, duration: Double
    ) -> ClosedRange<Double>? {
        guard duration.isFinite, duration > 0 else { return nil }
        let step = duration / steps
        guard let selection else {
            // The first press selects two steps at the end the arrow comes from.
            return forward ? 0...(2 * step) : (duration - 2 * step)...duration
        }
        let low = min(max(selection.lowerBound, 0), duration)
        let high = min(max(selection.upperBound, low), duration)
        let by = forward ? step : -step
        if extend {
            let end = min(duration, max(low + step, high + by))
            return min(low, end)...end
        }
        let width = high - low
        let start = min(max(low + by, 0), duration - width)
        return start...(start + width)
    }

    /// "Selected: 20 to 40 percent of the time shown".
    static func spoken(_ selection: ClosedRange<Double>?, duration: Double) -> String {
        guard let selection, duration > 0 else { return "Nothing selected" }
        func percent(_ x: Double) -> Int { Int((min(max(x / duration, 0), 1) * 100).rounded()) }
        return "Selected: \(percent(selection.lowerBound)) to \(percent(selection.upperBound)) "
            + "percent of the time shown"
    }

    /// The indexes of the labels that are drawn: each needs `room` points before the next, and with
    /// `keepsLast` the last one is kept and the one before it goes. A label right of its line has
    /// no place where the room ends before `end`. A label between the first and the last is left
    /// out nearer than `endRoom` to either.
    static func shownLabels(
        at places: [Double], room: Double, keepsLast: Bool = false, end: Double = .infinity,
        endRoom: Double = 0
    ) -> Set<Int> {
        var out: [Int] = []
        let first = places.first ?? 0
        let last = places.last ?? 0
        for (index, x) in places.enumerated() where x + room <= end {
            if index > 0, index < places.count - 1, min(x - first, last - x) < endRoom { continue }
            if let last = out.last, x - places[last] < room {
                if keepsLast && index == places.count - 1 && out.count > 1 {
                    out.removeLast()
                } else {
                    continue
                }
            }
            out.append(index)
        }
        return Set(out)
    }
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
