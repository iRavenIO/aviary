import SwiftUI

/// The numbers of the Network coverage line.
public struct CoverageCounts: Sendable, Hashable {
    public var connections: Int
    public var inspected: Int
    public var metadataOnly: Int
    public var blocked: Int
    public var droppedIPv6Packets: Int

    public init(
        connections: Int, inspected: Int, metadataOnly: Int, blocked: Int,
        droppedIPv6Packets: Int
    ) {
        self.connections = connections
        self.inspected = inspected
        self.metadataOnly = metadataOnly
        self.blocked = blocked
        self.droppedIPv6Packets = droppedIPv6Packets
    }
}

/// Each number filters the table.
public enum CoverageFilter: String, Sendable, CaseIterable, Identifiable {
    case connections, inspected, metadataOnly, blocked, dropped

    public var id: String { rawValue }
}

public enum CoverageText {
    /// "214 connections", "198 inspected", "14 metadata only", "2 blocked",
    /// "3 IPv6 packets dropped".
    public static func segment(_ filter: CoverageFilter, _ counts: CoverageCounts) -> String {
        switch filter {
        case .connections:
            "\(counts.connections) \(counts.connections == 1 ? "connection" : "connections")"
        case .inspected: "\(counts.inspected) inspected"
        case .metadataOnly: "\(counts.metadataOnly) metadata only"
        case .blocked: "\(counts.blocked) blocked"
        case .dropped:
            "\(counts.droppedIPv6Packets) IPv6 \(counts.droppedIPv6Packets == 1 ? "packet" : "packets") dropped"
        }
    }

    /// The whole line, segments joined by " · ".
    public static func line(_ counts: CoverageCounts) -> String {
        CoverageFilter.allCases.map { segment($0, counts) }.joined(separator: " · ")
    }
}

/// The chips over the Network table: connections, inspected, metadata only and blocked, each a
/// filter. A number of zero has no chip, except the first and the one that is chosen. The
/// dropped packets have no row to filter, so their number is a quiet word behind the chips. All go
/// on in a second line when the width ends.
public struct CoverageStrip: View {
    let counts: CoverageCounts
    let selected: CoverageFilter?
    let onSelect: (CoverageFilter) -> Void

    public init(
        counts: CoverageCounts, selected: CoverageFilter? = nil,
        onSelect: @escaping (CoverageFilter) -> Void = { _ in }
    ) {
        self.counts = counts
        self.selected = selected
        self.onSelect = onSelect
    }

    /// The filters with something behind them.
    static func shown(_ counts: CoverageCounts, selected: CoverageFilter?) -> [CoverageFilter] {
        let numbers: [(CoverageFilter, Int)] = [
            (.connections, 1), (.inspected, counts.inspected),
            (.metadataOnly, counts.metadataOnly), (.blocked, counts.blocked),
        ]
        return numbers.filter { $0.1 > 0 || $0.0 == selected }.map(\.0)
    }

    public var body: some View {
        WrapLayout(spacing: Tokens.Spacing.s) {
            ForEach(Self.shown(counts, selected: selected)) { filter in
                let isSelected = filter == selected
                let text = CoverageText.segment(filter, counts)
                Button {
                    onSelect(filter)
                } label: {
                    HStack(spacing: Tokens.Spacing.xs) {
                        if filter == .blocked, counts.blocked > 0 {
                            Image(systemName: StatusPill.blockedSymbol)
                                .foregroundStyle(Color.av.degraded)
                        }
                        Text(text).lineLimit(1)
                    }
                }
                .buttonStyle(.chip(selected: isSelected))
                .accessibilityLabel(text)
                .accessibilityHint("Filters the table")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            }
            if counts.droppedIPv6Packets > 0 {
                Text(CoverageText.segment(.dropped, counts))
                    .avTextStyle("caption")
                    .foregroundStyle(Color.av.textSecondary)
                    .lineLimit(1)
                    .frame(minHeight: PillButtonMetrics.chipHeight)
            }
        }
    }
}

#Preview("CoverageStrip · Dark") {
    PreviewPanel(scheme: .dark) { CoverageStripGallery() }
}

#Preview("CoverageStrip · Light") {
    PreviewPanel(scheme: .light) { CoverageStripGallery() }
}

private struct CoverageStripGallery: View {
    @State private var selected: CoverageFilter? = .metadataOnly

    var body: some View {
        CoverageStrip(
            counts: CoverageCounts(
                connections: 214, inspected: 198, metadataOnly: 14, blocked: 2,
                droppedIPv6Packets: 3),
            selected: selected, onSelect: { selected = $0 })
    }
}
