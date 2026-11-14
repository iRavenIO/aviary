import SwiftUI

/// The numbers of the Network coverage line (5.8).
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

/// Each number filters the table (4.6, 5.8).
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

/// One line over the Network table: connections, inspected, metadata only, blocked, dropped
/// packets, each a filter (4.6).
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

    public var body: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            ForEach(Array(CoverageFilter.allCases.enumerated()), id: \.element) {
                index, filter in
                if index > 0 {
                    Text("·").foregroundStyle(Color.av.textTertiary)
                }
                let isSelected = filter == selected
                let text = CoverageText.segment(filter, counts)
                Button {
                    onSelect(filter)
                } label: {
                    Text(text)
                        .font(Font.av(Tokens.textStyle("body")))
                        .foregroundStyle(
                            isSelected ? Color.av.textPrimary : Color.av.textSecondary
                        )
                        .padding(.horizontal, Tokens.Spacing.s)
                        .padding(.vertical, Tokens.Spacing.xs)
                        .background(
                            isSelected ? Color.av.accentSelected : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(text)
                .accessibilityHint("Filters the table")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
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
