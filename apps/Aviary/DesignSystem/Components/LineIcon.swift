import AppKit
import SwiftUI

/// A line icon in a box of 16 pt. The symbols have different widths of their own, so each gets the
/// largest size that fits the box: a word 8 pt after the box then stands 8 pt after every icon.
/// All have one weight. The colour is the caller's.
public struct LineIcon: View {
    let symbol: String

    public init(_ symbol: String) { self.symbol = symbol }

    public var body: some View {
        Image(systemName: symbol)
            .font(.system(size: LineIconFit.size(symbol), weight: LineIconFit.weight))
            // One flat colour: some symbols fill a part with a paler one.
            .symbolRenderingMode(.monochrome)
            .frame(width: LineIconFit.box, height: LineIconFit.box)
    }
}

/// Finds the size of a symbol that fits the box, once for each symbol.
@MainActor enum LineIconFit {
    static let box = Tokens.SymbolSize.place
    static let weight = Font.Weight.medium
    // No icon is larger than the text beside it needs, and none is unreadable.
    static let largest = 15.0
    static let least = 10.0
    static let step = 0.5
    private static var sizes: [String: Double] = [:]

    static func size(_ symbol: String) -> Double {
        if let known = sizes[symbol] { return known }
        var size = largest
        while size > least, let drawn = drawnSize(symbol, at: size),
            max(drawn.width, drawn.height) > box
        {
            size -= step
        }
        sizes[symbol] = size
        return size
    }

    static func drawnSize(_ symbol: String, at size: Double) -> CGSize? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium))?.size
    }
}

#Preview("LineIcon · Dark") {
    PreviewPanel(scheme: .dark) { LineIconGallery() }
}

#Preview("LineIcon · Light") {
    PreviewPanel(scheme: .light) { LineIconGallery() }
}

private struct LineIconGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.s) {
            ForEach(Tokens.Icons.Thing.allCases, id: \.self) { thing in
                HStack(spacing: Tokens.Spacing.s) {
                    LineIcon(thing.symbol).foregroundStyle(Color.av.textTertiary)
                    Text(thing.rawValue).avTextStyle("body")
                }
            }
        }
    }
}
