import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Observation
import SwiftUI

/// The panels that open and close: the window's sidebar on
/// the left, and on the Runs page the run list and the right panel. All take their animation,
/// icon and toggle from here, so they cannot drift apart. The bottom side is the shell
/// terminals' panel at the bottom of a run's page.
enum ShellSide: CaseIterable, Hashable {
    case leading
    /// The run list column of the Runs page.
    case runList
    case trailing
    /// The shell terminals' docked panel at the bottom of the run page.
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

    /// The toggle's help text. The shell terminals' toggle keeps its fixed text.
    func helpText(shown: Bool) -> String {
        self == .bottom ? "Shell terminals" : toggleLabel(shown: shown)
    }
}

/// The sizes and the motion both panels share.
enum ShellPanelMetrics {
    static let minWidth: CGFloat = 220
    static let idealWidth: CGFloat = 240
    static let maxWidth: CGFloat = 300
    /// The thin rows inside a page that hold a toggle, as high as the toggle.
    static let barHeight: CGFloat = Tokens.Control.height
    /// The title row above the page.
    static let titleRowHeight: CGFloat = Tokens.Control.height + Tokens.Spacing.s
    /// The strip at the top of the sidebar where the window's own buttons lie.
    static let windowStripHeight: CGFloat = 28
    /// The room beside the first and the last toggle: the icon's edge then stands on the column of
    /// the page, and the round place for the click reaches over it.
    static let toggleInset: CGFloat =
        Tokens.Spacing.contentPadding - (Tokens.Control.height - Tokens.SymbolSize.place) / 2
    /// The gap between two toggles of one row.
    static let toggleSpacing: CGFloat = Tokens.Spacing.xs
    /// The line at the edge of a panel.
    static let edgeWidth: CGFloat = 1

    /// Show and hide use one movement on all sides, and none with Reduce Motion.
    static func animation(reduceMotion: Bool) -> Animation? {
        .av(Tokens.Motion.open, reduceMotion: reduceMotion)
    }
}

/// The button that shows or hides one panel. One component for all sides: a round button
/// without a ground at rest: the panel itself shows that it is open. Its label says Show or Hide.
struct ShellPanelToggle: View {
    let side: ShellSide
    @Binding var isShown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        IconButton(
            symbol: side.symbol, label: side.toggleLabel(shown: isShown), kind: .quiet,
            fitted: true
        ) {
            withAnimation(ShellPanelMetrics.animation(reduceMotion: reduceMotion)) {
                isShown.toggle()
            }
        }
        .help(side.helpText(shown: isShown))
    }
}

/// The title row above the page: the sidebar's toggle at the left end, then
/// the run list's, and the right panel's at the right end. The run list and the right panel belong
/// to the Runs page: other pages pass nil and show neither toggle.
struct ShellPanelBar: View {
    @Binding var sidebarShown: Bool
    var runListShown: Binding<Bool>?
    var rightPanelShown: Binding<Bool>?
    /// The room at the left end for the window's own buttons (`WindowButtons.lead`).
    var lead: CGFloat = 0
    /// How far the middle of the window's own buttons is from the top (`WindowButtons.middle`).
    var middle: CGFloat = ShellPanelMetrics.titleRowHeight / 2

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
        .padding(.horizontal, ShellPanelMetrics.toggleInset)
        .padding(.leading, lead)
        .padding(.top, max(0, middle - Tokens.Control.height / 2))
        .frame(height: ShellPanelMetrics.titleRowHeight, alignment: .top)
    }
}

/// The shell terminals' toggle. It works only while the run is Running; the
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

extension View {
    /// Sets a column's width from the shared metrics. The sidebar uses the split view's column
    /// width; the run list and the right panel are fixed columns of the Runs page.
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
                // One fixed width from the token; content that is wider is cut here and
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
/// with no content the panel says so.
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

/// The right panel's content: the open run's, or a word where no run is open.
struct ShellRightPanel: View {
    let slot: RightPanelSlot
    static let emptyLine = "Open a run to see its details here."

    var body: some View {
        Group {
            if let content = slot.content {
                content
            } else {
                TabEmptyState(
                    symbol: ShellSide.trailing.symbol, title: "No run is open", line: Self.emptyLine
                )
            }
        }
        // The column starts at the same height as the run list, below the top row.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Right panel")
    }
}

/// The right panel in a window too narrow for its column: it floats at the right over the page,
/// which keeps its layout under it. Its button in the title row closes it, and so does Escape
/// while the keyboard is in it.
struct ShellRightPanelOver: View {
    let slot: RightPanelSlot
    let onClose: () -> Void

    var body: some View {
        ShellRightPanel(slot: slot)
            .frame(width: Tokens.Panel.width, alignment: .leading)
            .clipped()
            .padding(.vertical, Tokens.Spacing.contentPadding)
            .padding(.trailing, Tokens.Spacing.m)
            // It lies over the page, so it has the ground of what is raised.
            .background {
                Color.av.bgPopover
                    .floatingShadow()
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .leading) {
                Color.av.separator.frame(width: ShellPanelMetrics.edgeWidth)
                    .accessibilityHidden(true)
            }
            .onExitCommand(perform: onClose)
    }
}
