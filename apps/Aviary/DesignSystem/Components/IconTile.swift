import SwiftUI

/// The sizes an icon tile reads (Preen's `CategoryTile` and `TileSide`).
enum IconTileMetrics {
    // Spec is silent: Preen's corner is 28% of the side and the symbol half the side.
    static let cornerFactor = 0.28
    static let symbolFactor = 0.5
    // Spec is silent: Preen's soft light over the top half and its faint inner edge.
    static let highlightOpacity = 0.24
    static let edgeOpacity = 0.18
    static let thinEdgeMaxSide = 24.0
    static let shadowOpacity = 0.35

    static func cornerRadius(side: Double) -> Double { side * cornerFactor }
    static func symbolSize(side: Double) -> Double { side * symbolFactor }
    static func edgeWidth(side: Double) -> Double { side <= thinEdgeMaxSide ? 0.5 : 1 }
    /// Only the large tile casts a soft shadow of its tint, as Preen's tiles from 32 pt.
    static func hasShadow(_ size: IconTile.Size) -> Bool { size == .large }
}

/// A rounded square filled with a category tint and a white symbol on it, as Preen's category
/// tiles. Decorative: the text next to it says what it means.
public struct IconTile: View {
    /// The side of the tile.
    public enum Size: String, Sendable, CaseIterable {
        /// 20 pt, for sidebar rows.
        case small
        /// 28 pt, for rows and cards.
        case regular
        /// 44 pt, for empty views.
        case large

        public var side: Double {
            switch self {
            case .small: 20
            case .regular: 28
            case .large: 44
            }
        }
    }

    let symbol: String
    let tint: CategoryTint
    let size: Size

    public init(symbol: String, tint: CategoryTint, size: Size = .regular) {
        self.symbol = symbol
        self.tint = tint
        self.size = size
    }

    public var body: some View {
        let side = size.side
        let shape = RoundedRectangle(
            cornerRadius: IconTileMetrics.cornerRadius(side: side), style: .continuous)
        // No colour literal (spec 4.1): the light parts take the dark appearance's text
        // colour, which is near white. A tint is the same in both appearances.
        let light = Color.av.textPrimary
        ZStack {
            shape.fill(Color.av.tint(tint))
            shape.fill(
                LinearGradient(
                    colors: [light.opacity(IconTileMetrics.highlightOpacity), .clear],
                    startPoint: .top, endPoint: .center))
            shape.strokeBorder(
                light.opacity(IconTileMetrics.edgeOpacity),
                lineWidth: IconTileMetrics.edgeWidth(side: side))
            Image(systemName: symbol)
                .font(.system(size: IconTileMetrics.symbolSize(side: side), weight: .semibold))
                .foregroundStyle(light)
        }
        .environment(\.colorScheme, .dark)
        .frame(width: side, height: side)
        .shadow(
            color: IconTileMetrics.hasShadow(size)
                ? Color.av.tint(tint).opacity(IconTileMetrics.shadowOpacity) : Color.clear,
            radius: side * 0.12, y: side * 0.04
        )
        .accessibilityHidden(true)
    }
}

#Preview("IconTile · Dark") {
    PreviewPanel(scheme: .dark) { IconTileGallery() }
}

#Preview("IconTile · Light") {
    PreviewPanel(scheme: .light) { IconTileGallery() }
}

private struct IconTileGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            ForEach(IconTile.Size.allCases, id: \.self) { size in
                HStack(spacing: Tokens.Spacing.s) {
                    ForEach(CategoryTint.allCases, id: \.self) { tint in
                        IconTile(symbol: "shippingbox", tint: tint, size: size)
                    }
                }
            }
        }
    }
}
