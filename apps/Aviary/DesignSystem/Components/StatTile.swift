import SwiftUI

/// One number of a page's first row (ruling G4): a label, the number in the `metric` style and
/// an optional line under it. A tone colours a dot beside the label; the colour only repeats it.
public struct StatTileItem: Identifiable, Sendable {
    public var id: String { label }
    public let label: String
    public let value: String
    public let detail: String?
    public let tone: Color?

    public init(_ label: String, value: String, detail: String? = nil, tone: Color? = nil) {
        self.label = label
        self.value = value
        self.detail = detail
        self.tone = tone
    }

    /// What VoiceOver reads: "Running, 2" and the detail.
    public var spoken: String {
        ([label + ", " + value] + [detail].compactMap { $0 }).joined(separator: ". ")
    }
}

public struct StatTile: View {
    let item: StatTileItem

    public init(_ item: StatTileItem) { self.item = item }

    public var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.xs) {
            HStack(spacing: Tokens.Spacing.xs + ComponentMetrics.tightPadding) {
                if let tone = item.tone {
                    Circle().fill(tone)
                        .frame(
                            width: ComponentMetrics.pillDotSize,
                            height: ComponentMetrics.pillDotSize)
                }
                Text(item.label)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
            }
            Text(item.value)
                .avTextStyle("metric")
                .foregroundStyle(Color.av.textPrimary)
                .lineLimit(1)
            if let detail = item.detail {
                Text(detail)
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textTertiary)
                    .lineLimit(1)
            }
        }
        .padding(Tokens.Spacing.m)
        .frame(minWidth: PageLayout.tileMinWidth, maxWidth: .infinity, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgCard, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.card)
                .strokeBorder(Color.av.separator, lineWidth: PageLayout.cardBorder)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.spoken)
    }
}

/// The tiles of a page in as many columns as the width holds (ruling H4): one row in a wide
/// page, two or three rows of equal tiles in a narrow one.
public struct StatTileRow: View {
    let items: [StatTileItem]

    public init(_ items: [StatTileItem]) { self.items = items }

    public var body: some View {
        AdaptiveGrid(minWidth: PageLayout.tileMinWidth) {
            ForEach(items) { StatTile($0) }
        }
    }
}

#Preview("StatTileRow · Dark") {
    PreviewPanel(scheme: .dark) { StatTileGallery() }
}

#Preview("StatTileRow · Light") {
    PreviewPanel(scheme: .light) { StatTileGallery() }
}

private struct StatTileGallery: View {
    var body: some View {
        StatTileRow([
            StatTileItem("Running", value: "2", tone: Color.av.stateRunning),
            StatTileItem("On standby", value: "1", tone: Color.av.statePaused),
            StatTileItem("Changes to review", value: "12", detail: "in 1 run"),
            StatTileItem("Free disk", value: "57 GB"),
        ])
    }
}
