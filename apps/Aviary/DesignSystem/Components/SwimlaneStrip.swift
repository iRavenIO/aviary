import SwiftUI

/// Three lanes, Input, Model and Tools, with coloured segments over the run's duration; gaps
/// as amber bands across all lanes, alerts as red lines (4.6, 5.4). Marks are at least 4 pt
/// wide. The strip extends smoothly as the run grows; with Reduce Motion on it does not
/// animate (4.8). The x axis is in any unit the caller picks: seconds, turns or model calls.
/// With `onSelect` a click on a mark gives the id of its item.
public struct SwimlaneStrip: View {
    let items: [SwimlaneItem]
    let duration: TimeInterval
    let onSelect: ((Int) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        items: [SwimlaneItem], duration: TimeInterval, onSelect: ((Int) -> Void)? = nil
    ) {
        self.items = items
        self.duration = duration
        self.onSelect = onSelect
    }

    public var body: some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.s) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(TimelineLane.allCases, id: \.self) { lane in
                    Text(lane.rawValue)
                        .avTextStyle("caption")
                        .foregroundStyle(Color.av.textTertiary)
                        .frame(height: SwimlaneMetrics.laneHeight, alignment: .leading)
                }
            }
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    lanes(width: proxy.size.width)
                    bands(width: proxy.size.width)
                    alerts(width: proxy.size.width)
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: duration)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: items)
            }
        }
        .padding(Tokens.Spacing.s)
        .frame(height: SwimlaneMetrics.cardHeight)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SwimlaneLayout.spoken(items, duration: duration))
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
        }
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
                    .frame(width: frame.width, height: SwimlaneMetrics.laneHeight * 3)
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
                    .frame(width: frame.width, height: SwimlaneMetrics.laneHeight * 3)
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
