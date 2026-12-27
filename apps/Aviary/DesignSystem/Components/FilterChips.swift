import SwiftUI

/// The filters over a list, one of which holds: All, Active, Failed. The chosen one stands on
/// `chosen` in semibold; the others are quiet. Filters that do not fit go on in the next line. The
/// left and right arrow keys choose too.
public struct FilterChips<ID: Hashable & Sendable>: View {
    let options: [(id: ID, title: String)]
    @Binding var selection: ID
    @FocusState private var focus: ID?

    public init(options: [(id: ID, title: String)], selection: Binding<ID>) {
        self.options = options
        self._selection = selection
    }

    public var body: some View {
        WrappingRow {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                Button(option.title) {
                    selection = option.id
                }
                .buttonStyle(.chip(selected: option.id == selection))
                .focused($focus, equals: option.id)
                .accessibilityLabel(option.title)
                .accessibilityValue(
                    SideBySideChoice.spokenPlace(
                        kind: "filter", index: index, count: options.count))
            }
        }
        .onKeyPress(keys: SideBySideChoice.keys) { press in
            let current = options.firstIndex { $0.id == selection }
            guard
                let next = SideBySideChoice.place(
                    after: press.key, from: current, count: options.count)
            else { return .ignored }
            selection = options[next].id
            focus = options[next].id
            return .handled
        }
        .accessibilityElement(children: .contain)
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
