import AviaryKit
import SwiftUI
import Testing

@testable import AviaryDesignSystem

/// The buttons of the design in every state, light and dark, to `.build/render/`. Looks are judged
/// by a person.
@MainActor @Suite struct DesignControlsButtonRenderTests {
    static let states: [(name: String, state: ShownControlState)] = [
        ("Rest", .init()),
        ("Hover", .init(hovered: true)),
        ("Pressed", .init(hovered: true, pressed: true)),
        ("Focused", .init(focused: true)),
        ("Contrast", .init(increasedContrast: true)),
    ]

    /// One row for each state, then disabled, working, and working with Reduce Motion.
    static func rows<V: View>(@ViewBuilder _ controls: @escaping (_ busy: Bool) -> V) -> some View {
        VStack(alignment: .leading, spacing: Tokens.Spacing.m) {
            ForEach(states, id: \.name) { entry in
                row(entry.name) { controls(false).environment(\.shownControlState, entry.state) }
            }
            row("Disabled") { controls(false).disabled(true) }
            row("Working") { controls(true) }
            row("Reduce Motion") {
                controls(true).environment(\.shownControlState, .init(reduceMotion: true))
            }
        }
        .padding(Tokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
    }

    static func row<V: View>(_ name: String, @ViewBuilder _ content: () -> V) -> some View {
        HStack(spacing: Tokens.Spacing.s) {
            Text(name).font(Font.av(Tokens.textStyle("caption")))
                .foregroundStyle(Color.av.textSecondary)
                .frame(width: 96, alignment: .leading)
            content()
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func pillButtons(scheme: ColorScheme) throws {
        let view = Self.rows { busy in
            Button("Allow once") {}.buttonStyle(.primaryPill(busy: busy))
            Button("Later") {}.buttonStyle(.secondaryPill(busy: busy))
            Button("Show all") {}.buttonStyle(.quietPill(busy: busy))
            Button("Discard…") {}.buttonStyle(.destructivePill(busy: busy))
            Button("Active") {}.buttonStyle(.chip(selected: false, busy: busy))
            Button("All") {}.buttonStyle(.chip(selected: true, busy: busy))
        }
        try ShellRenderTests.render(
            view, name: "design-controls-buttons", scheme: scheme, width: 660, height: 420)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func iconAndToggleButtons(scheme: ColorScheme) throws {
        let view = Self.rows { busy in
            IconButton(symbol: "plus", label: "New Run", kind: .primary, busy: busy) {}
            IconButton(symbol: "arrow.up.arrow.down", label: "Sort", busy: busy) {}
            IconButton(symbol: "xmark", label: "Close", kind: .quiet, busy: busy) {}
            IconButton(symbol: "sidebar.right", label: "Panel", selected: true, busy: busy) {}
            Toggle("Console", isOn: .constant(true)).toggleStyle(.aviaryButton)
            Toggle("Phone size", isOn: .constant(false)).toggleStyle(.aviaryButton)
            Toggle("On", isOn: .constant(true)).toggleStyle(.aviary)
            Toggle("Off", isOn: .constant(false)).toggleStyle(.aviary)
        }
        try ShellRenderTests.render(
            view, name: "design-controls-icons", scheme: scheme, width: 740, height: 420)
    }

    /// A button that works keeps the width it had.
    @Test func workingKeepsTheWidth() throws {
        func size<V: View>(_ view: V) -> CGSize? { ImageRenderer(content: view).nsImage?.size }
        for kind in PillButtonKind.allCases {
            let rest = Button("Build the image") {}
                .buttonStyle(AviaryPillButtonStyle(kind: kind, busy: false))
            let busy = Button("Build the image") {}
                .buttonStyle(AviaryPillButtonStyle(kind: kind, busy: true))
            let size = try #require(size(rest))
            #expect(size == ImageRenderer(content: busy).nsImage?.size, "\(kind)")
            #expect(Double(size.height) == PillButtonMetrics.height(kind))
        }
    }
}
