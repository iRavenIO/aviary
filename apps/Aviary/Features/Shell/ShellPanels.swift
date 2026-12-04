import AviaryDesignSystem
import Observation
import SwiftUI

/// The two side panels of the main window (ruling E68, finding F4): the sidebar on the left and
/// the panel on the right. Both take their width, animation, icon and toggle from here, so the
/// two sides cannot drift apart.
enum ShellSide: CaseIterable, Hashable {
    case leading
    case trailing

    /// The same symbol, mirrored.
    var symbol: String {
        switch self {
        case .leading: "sidebar.left"
        case .trailing: "sidebar.right"
        }
    }

    /// What the panel is called in the toggle's label.
    var name: String {
        switch self {
        case .leading: "sidebar"
        case .trailing: "right panel"
        }
    }

    func toggleLabel(shown: Bool) -> String {
        "\(shown ? "Hide" : "Show") the \(name)"
    }
}

/// The sizes and the motion both panels share.
enum ShellPanelMetrics {
    static let minWidth: CGFloat = 220
    static let idealWidth: CGFloat = 240
    static let maxWidth: CGFloat = 300
    /// The row of the two toggles under the page, and one toggle in it.
    static let barHeight: CGFloat = 26
    static let toggleWidth: CGFloat = 30
    static let toggleSymbolSize: CGFloat = 14
    /// Show and hide use one animation on both sides.
    static let animation: Animation = .default
}

/// The button that shows or hides one panel. One component for both sides. It is a bare icon,
/// with no border and no background (ruling E99).
struct ShellPanelToggle: View {
    let side: ShellSide
    @Binding var isShown: Bool

    var body: some View {
        Button {
            withAnimation(ShellPanelMetrics.animation) { isShown.toggle() }
        } label: {
            Image(systemName: side.symbol)
                .font(.system(size: ShellPanelMetrics.toggleSymbolSize))
                .foregroundStyle(Color.av.textSecondary)
                .frame(
                    width: ShellPanelMetrics.toggleWidth, height: ShellPanelMetrics.barHeight
                )
                // The whole frame takes the click, not only the drawn lines of the icon.
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(side.toggleLabel(shown: isShown))
        .accessibilityLabel(side.toggleLabel(shown: isShown))
    }
}

/// The row under the page that holds the two toggles (ruling E99): the sidebar's at the left
/// end, the right panel's at the right end, each next to the panel it moves.
struct ShellPanelBar: View {
    @Binding var sidebarShown: Bool
    @Binding var rightPanelShown: Bool

    var body: some View {
        HStack(spacing: 0) {
            ShellPanelToggle(side: .leading, isShown: $sidebarShown)
            Spacer(minLength: 0)
            ShellPanelToggle(side: .trailing, isShown: $rightPanelShown)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: ShellPanelMetrics.barHeight)
        .background(Color.av.bgWindow)
    }
}

extension View {
    /// Sets a column's width limits from the shared metrics. The sidebar uses the split view's
    /// column width, the right panel the inspector's.
    func shellPanelWidth(_ side: ShellSide) -> some View {
        Group {
            switch side {
            case .leading:
                navigationSplitViewColumnWidth(
                    min: ShellPanelMetrics.minWidth, ideal: ShellPanelMetrics.idealWidth,
                    max: ShellPanelMetrics.maxWidth)
            case .trailing:
                inspectorColumnWidth(
                    min: ShellPanelMetrics.minWidth, ideal: ShellPanelMetrics.idealWidth,
                    max: ShellPanelMetrics.maxWidth)
            }
        }
    }
}

/// What the right panel shows. A page puts its content here and takes it away when it goes;
/// with no content the panel stays, empty.
@MainActor @Observable final class RightPanelSlot {
    private(set) var content: AnyView?
    private var owner: UUID?

    init() {}

    func show(_ view: AnyView, owner: UUID) {
        content = view
        self.owner = owner
    }

    /// Clears the panel only when the caller still owns it: a page that goes after the next one
    /// came must not clear the next one's content.
    func clear(owner: UUID) {
        guard self.owner == owner else { return }
        content = nil
        self.owner = nil
    }
}

/// The right panel's column: the page's content, or an empty panel.
struct ShellRightPanel: View {
    let slot: RightPanelSlot

    var body: some View {
        Group {
            if let content = slot.content {
                content
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow)
        .accessibilityLabel("Right panel")
    }
}
