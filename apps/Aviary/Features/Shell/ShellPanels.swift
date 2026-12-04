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
    static let barHeight: CGFloat = 28
    /// The width the window's three buttons take at the left of the top strip.
    static let windowButtonsWidth: CGFloat = 68
    static let toggleWidth: CGFloat = 30
    static let toggleSymbolSize: CGFloat = 14
    /// Show and hide use one animation on both sides.
    static let animation: Animation = .default
}

/// The button that shows or hides one panel. One component for both sides. It is a bare icon,
/// with no border and no background (rulings E99 and E100).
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

/// The row above the page that holds the two toggles (ruling E100): the sidebar's at the left
/// end, the right panel's at the right end, each next to the panel it moves.
struct ShellPanelBar: View {
    @Binding var sidebarShown: Bool
    @Binding var rightPanelShown: Bool
    /// True when the window's close, minimise and zoom buttons lie over the row's left end (the
    /// sidebar is hidden): the sidebar's toggle then starts to the right of them.
    var clearsWindowButtons = false

    var body: some View {
        HStack(spacing: 0) {
            ShellPanelToggle(side: .leading, isShown: $sidebarShown)
            Spacer(minLength: 0)
            ShellPanelToggle(side: .trailing, isShown: $rightPanelShown)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.leading, clearsWindowButtons ? ShellPanelMetrics.windowButtonsWidth : 0)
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
        // The content stays below the window's top strip, so its first line is never cut; only
        // the background goes up to the window's top edge.
        .padding(.top, Tokens.Spacing.s)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.av.bgWindow.ignoresSafeArea())
        .accessibilityLabel("Right panel")
    }
}
