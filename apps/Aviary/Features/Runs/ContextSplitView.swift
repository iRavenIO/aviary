import AviaryAppCore
import AviaryDesignSystem
import SwiftUI

/// The split of the context window by kind: a segmented bar, then the three largest
/// parts with their estimated tokens and percent of the window, the others as "Other", which a
/// click opens, and the free space.
struct ContextSplitView: View {
    let rows: [ContextShare]
    let free: ContextShare?
    /// The share of the window in use, such as "24%"; nil when the agent did not report it.
    var inUse: String? = nil
    /// The numbers behind it, such as "48K of 200K tokens".
    var detail: String? = nil
    /// The column of the tokens, for "163.1K".
    static let tokensWidth = 48.0
    @State private var isOpen = false

    var body: some View {
        let places = ContextPartPlaces(rows.map { ($0.label, $0.fraction) })
        let parts = Self.parts(rows)
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            bar(places)
            if let inUse { PanelValueRow(key: "In use", value: inUse, detail: detail) }
            VStack(spacing: Tokens.Spacing.xs) {
                ForEach(parts.large) { row in line(row, places[row.label]) }
                if !parts.small.isEmpty {
                    other(parts.small)
                    if isOpen {
                        ForEach(parts.small) { row in
                            line(row, .rest).padding(.leading, Tokens.Spacing.l)
                        }
                    }
                }
                if let free { line(free, nil) }
            }
            Text(ContextTabText.estimated)
                .avStyle("caption")
                .foregroundStyle(Color.av.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Context by kind")
    }

    /// The parts with a colour of their own, the largest first, and the small ones that share the
    /// fourth. One small part needs no group.
    static func parts(_ rows: [ContextShare]) -> (large: [ContextShare], small: [ContextShare]) {
        let sorted = rows.enumerated()
            .sorted { ($0.element.fraction, $1.offset) > ($1.element.fraction, $0.offset) }
            .map(\.element)
        let own = DataPart.allCases.count - 1
        guard sorted.count > own + 1 else { return (sorted, []) }
        return (Array(sorted.prefix(own)), Array(sorted.dropFirst(own)))
    }

    /// The segmented bar: the three largest kinds, then the rest as one part.
    private func bar(_ places: ContextPartPlaces) -> some View {
        SegmentedMeterBar(
            segments: rows.map {
                MeterSegment(
                    id: $0.label, name: $0.label, value: $0.fraction, part: places[$0.label],
                    figure: SessionText.percent($0.fraction))
            }, limit: 1)
    }

    private func other(_ small: [ContextShare]) -> some View {
        Button {
            isOpen.toggle()
        } label: {
            ContextPartLine(
                part: .rest, name: MeterParts.otherName,
                figures: figures(
                    tokens: small.reduce(0) { $0 + $1.tokens },
                    fraction: small.reduce(0) { $0 + $1.fraction }),
                isOpen: isOpen
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isOpen ? "Hide the small parts" : "Show the small parts")
        .accessibilityValue(isOpen ? "Open" : "Closed")
    }

    private func line(_ row: ContextShare, _ part: DataPart?) -> some View {
        ContextPartLine(
            part: part, name: row.label,
            figures: figures(tokens: row.tokens, fraction: row.fraction))
    }

    private func figures(tokens: Int64, fraction: Double) -> [ContextFigure] {
        [
            ContextFigure(
                text: SessionText.compact(tokens), width: Self.tokensWidth, strong: true),
            ContextFigure(
                text: SessionText.percent(fraction), width: ContextPartsList.shareWidth),
        ]
    }
}

/// The colour of each part by its size: the three largest have one each, the rest shares the
/// fourth. A bar, its list and the chart of one request read it from here.
struct ContextPartPlaces {
    private let places: [String: DataPart]

    init(_ sizes: [(name: String, size: Double)]) {
        let ranked = MeterParts.ranked(
            sizes.map {
                MeterSegment(id: $0.name, name: $0.name, value: $0.size, part: .rest, figure: "")
            })
        places = Dictionary(ranked.map { ($0.id, $0.part ?? .rest) }) { first, _ in first }
    }

    subscript(_ name: String) -> DataPart { places[name] ?? .rest }
}
