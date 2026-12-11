import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Observation
import SwiftUI

/// The panels that open and close (ruling E68, finding F4, ruling H1): the window's sidebar on
/// the left, and on the Runs page the run list and the right panel. All take their animation,
/// icon and toggle from here, so they cannot drift apart. The bottom side is the shell
/// terminals' panel at the bottom of a run's page (ruling K3).
enum ShellSide: CaseIterable, Hashable {
    case leading
    /// The run list column of the Runs page (ruling H1).
    case runList
    case trailing
    /// The shell terminals' docked panel at the bottom of the run page (ruling K3).
    case bottom

    /// The same symbol, mirrored.
    var symbol: String {
        switch self {
        case .leading: "sidebar.left"
        case .runList: "list.bullet.rectangle"
        case .trailing: "sidebar.right"
        // There is no `sidebar.bottom`; this is the bottom variant of the inset rectangles,
        // present since macOS 12.
        case .bottom: "rectangle.bottomthird.inset.filled"
        }
    }

    /// What the panel is called in the toggle's label.
    var name: String {
        switch self {
        case .leading: "sidebar"
        case .runList: "run list"
        case .trailing: "right panel"
        case .bottom: "shell terminals"
        }
    }

    func toggleLabel(shown: Bool) -> String {
        "\(shown ? "Hide" : "Show") the \(name)"
    }

    /// The toggle's help text. The shell terminals' toggle keeps its fixed text (ruling K3).
    func helpText(shown: Bool) -> String {
        self == .bottom ? "Shell terminals" : toggleLabel(shown: shown)
    }
}

/// The sizes and the motion both panels share.
enum ShellPanelMetrics {
    static let minWidth: CGFloat = 220
    static let idealWidth: CGFloat = 240
    static let maxWidth: CGFloat = 300
    /// The row of the toggles above the page; a chip toggle fits inside it.
    static let barHeight: CGFloat = 28
    /// The width the window's three buttons take at the left of the top strip.
    static let windowButtonsWidth: CGFloat = 68
    static let toggleSymbolSize: CGFloat = 13
    /// The gap between two chip toggles of one row.
    static let toggleSpacing: CGFloat = Tokens.Spacing.xs
    /// Show and hide use one animation on both sides.
    static let animation: Animation = .default
}

/// The button that shows or hides one panel. One component for all sides. It is a chip button
/// (design refresh plan, stage D3): marked while its panel is shown.
struct ShellPanelToggle: View {
    let side: ShellSide
    @Binding var isShown: Bool

    var body: some View {
        Button {
            withAnimation(ShellPanelMetrics.animation) { isShown.toggle() }
        } label: {
            Image(systemName: side.symbol)
                .font(.system(size: ShellPanelMetrics.toggleSymbolSize))
        }
        .buttonStyle(.chip(selected: isShown))
        .help(side.helpText(shown: isShown))
        .accessibilityLabel(side.toggleLabel(shown: isShown))
    }
}

/// The row above the page that holds the toggles (rulings E100 and H1): the sidebar's at the
/// left end, then the run list's, and the right panel's at the right end. The run list and the
/// right panel belong to the Runs page: other pages pass nil and show neither toggle.
struct ShellPanelBar: View {
    @Binding var sidebarShown: Bool
    var runListShown: Binding<Bool>?
    var rightPanelShown: Binding<Bool>?
    /// True when the window's close, minimise and zoom buttons lie over the row's left end (the
    /// sidebar is hidden): the sidebar's toggle then starts to the right of them.
    var clearsWindowButtons = false

    var body: some View {
        HStack(spacing: ShellPanelMetrics.toggleSpacing) {
            ShellPanelToggle(side: .leading, isShown: $sidebarShown)
            if let runListShown {
                ShellPanelToggle(side: .runList, isShown: runListShown)
            }
            Spacer(minLength: 0)
            if let rightPanelShown {
                ShellPanelToggle(side: .trailing, isShown: rightPanelShown)
            }
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .padding(.leading, clearsWindowButtons ? ShellPanelMetrics.windowButtonsWidth : 0)
        .frame(height: ShellPanelMetrics.barHeight)
    }
}

/// The shell terminals' toggle (ruling K3). It works only while the run is Running; the
/// panel's state stays in `RunShells`.
struct ShellBottomToggle: View {
    let shells: RunShells?
    let run: RunSummary

    private var enabled: Bool { run.state == .running && shells?.hasClient == true }

    /// Shown only while the run is Running, as the panel itself.
    private var shown: Binding<Bool> {
        Binding(
            get: { run.state == .running && (shells?.isShown(run.id) ?? false) },
            set: { _ in shells?.toggle(runId: run.id, state: run.state) })
    }

    var body: some View {
        ShellPanelToggle(side: .bottom, isShown: shown)
            .disabled(!enabled)
    }
}

/// The thin row at the bottom of the run page while the shell panel is closed: as high as the
/// top row, with the toggle at the right end. When the panel opens, the toggle moves up into
/// the panel's top row.
struct ShellBottomBar: View {
    let shells: RunShells?
    let run: RunSummary

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            ShellBottomToggle(shells: shells, run: run)
        }
        .padding(.horizontal, Tokens.Spacing.s)
        .frame(height: ShellPanelMetrics.barHeight)
    }
}

extension View {
    /// Sets a column's width from the shared metrics. The sidebar uses the split view's column
    /// width; the run list and the right panel are fixed columns of the Runs page (ruling H1).
    func shellPanelWidth(_ side: ShellSide) -> some View {
        Group {
            switch side {
            case .leading:
                navigationSplitViewColumnWidth(
                    min: ShellPanelMetrics.minWidth, ideal: ShellPanelMetrics.idealWidth,
                    max: ShellPanelMetrics.maxWidth)
            case .runList:
                frame(width: RunsLayout.sideColumnWidth)
            case .trailing:
                // Task G-1: one fixed width from the token; content that is wider is cut here and
                // never pushes into the run's page.
                // Left-aligned, so a row that is still too wide loses its end, never its start.
                frame(width: Tokens.Panel.width, alignment: .leading).clipped()
            case .bottom:
                // The shell terminals' panel takes a share of the page's height, not a width.
                self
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

/// The right panel's column of the Runs page (ruling H1): the open run's content, or an empty
/// panel.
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
        // The column starts at the same height as the run list, below the top row.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityLabel("Right panel")
    }
}
