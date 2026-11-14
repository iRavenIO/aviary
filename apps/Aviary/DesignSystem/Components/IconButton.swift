import SwiftUI

/// 32 pt square, bgRaised, 1 pt separator border, SF Symbol 14 pt (4.6). The label is
/// required: it is the VoiceOver label and the help tooltip.
public struct IconButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    public init(symbol: String, label: String, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: ComponentMetrics.iconButtonSymbolSize))
                .foregroundStyle(Color.av.textPrimary)
                .frame(
                    width: ComponentMetrics.iconButtonSize,
                    height: ComponentMetrics.iconButtonSize
                )
                .background(
                    Color.av.bgRaised,
                    in: RoundedRectangle(cornerRadius: Tokens.Radius.iconButton)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Tokens.Radius.iconButton)
                        .strokeBorder(
                            Color.av.separator, lineWidth: ComponentMetrics.iconButtonBorder)
                )
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

#Preview("IconButton · Dark") {
    PreviewPanel(scheme: .dark) { IconButtonGallery() }
}

#Preview("IconButton · Light") {
    PreviewPanel(scheme: .light) { IconButtonGallery() }
}

private struct IconButtonGallery: View {
    var body: some View {
        HStack(spacing: Tokens.Spacing.s) {
            ForEach(Tokens.Icons.runHeader, id: \.item) { icon in
                IconButton(symbol: icon.symbol, label: icon.item) {}
            }
        }
    }
}
