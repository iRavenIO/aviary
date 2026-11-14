import SwiftUI

/// Like the tab bar, smaller: used for All / Active / Completed / Failed (4.6).
public struct FilterChips<ID: Hashable & Sendable>: View {
    let options: [(id: ID, title: String)]
    @Binding var selection: ID

    public init(options: [(id: ID, title: String)], selection: Binding<ID>) {
        self.options = options
        self._selection = selection
    }

    public var body: some View {
        HStack(spacing: Tokens.Spacing.xs) {
            ForEach(options, id: \.id) { option in
                let selected = option.id == selection
                Button {
                    selection = option.id
                } label: {
                    Text(option.title)
                        .font(Font.av(Tokens.textStyle("caption")))
                        .foregroundStyle(
                            selected ? Color.av.textPrimary : Color.av.textSecondary
                        )
                        .padding(.horizontal, Tokens.Spacing.s)
                        .padding(.vertical, Tokens.Spacing.xs)
                        .background(
                            selected ? Color.av.accentSelected : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(Tokens.Spacing.xs)
        .background(Color.av.bgCard, in: Capsule())
    }
}

#Preview("FilterChips · Dark") {
    PreviewPanel(scheme: .dark) { FilterChipsGallery() }
}

#Preview("FilterChips · Light") {
    PreviewPanel(scheme: .light) { FilterChipsGallery() }
}

private struct FilterChipsGallery: View {
    @State private var selection = "All"

    var body: some View {
        FilterChips(
            options: ["All", "Active", "Completed", "Failed"].map { (id: $0, title: $0) },
            selection: $selection)
    }
}
