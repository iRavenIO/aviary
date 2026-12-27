import AviaryDesignSystem
import CoreGraphics

/// How the sidebar shows: open with its labels, as the rail of tiles, or not at all.
enum SidebarMode: Equatable, Sendable {
    case full
    case rail
    case hidden

    /// The width the sidebar takes from the page.
    var width: CGFloat {
        switch self {
        case .full: SidebarLayout.fullWidth
        case .rail: SidebarLayout.railWidth
        case .hidden: 0
        }
    }
}

/// The widths of the window (change 7): under 1180 pt the panel at the right
/// is closed and opens over the page; under 1000 pt the sidebar is the rail. The width never
/// changes what the person chose: a wider window shows it again.
enum SidebarLayout {
    /// The open sidebar: wide enough for the longest label with its tile and count.
    static let fullWidth: CGFloat = Tokens.Sidebar.minimumWidth

    /// The rail of tiles.
    static let railWidth: CGFloat = Tokens.RowHeight.sidebarRail

    /// The least size of the window. `Tokens.Window` still holds the size.
    static let windowMinWidth: CGFloat = 900
    static let windowMinHeight: CGFloat = 600

    /// The least width of a window that shows the open sidebar.
    static let fullSidebarFrom: CGFloat = 1000

    /// The least width of a window that gives the right panel a column of its own.
    static let rightPanelColumnFrom: CGFloat = 1180

    /// How the sidebar shows. One the person closed is gone, with no tiles left; the button above
    /// the page opens it again. An open one is the rail in a narrow window.
    static func mode(chosenOpen: Bool, windowWidth: CGFloat) -> SidebarMode {
        guard chosenOpen else { return .hidden }
        return windowWidth >= fullSidebarFrom ? .full : .rail
    }
}

/// Where the panel at the right of the Runs page stands.
enum RightPanelPlace: Equatable, Sendable {
    case closed
    /// A column beside the run.
    case column
    /// Over the page, in a window too narrow for the column.
    case over
}

/// What the window shows at its width, from what the person chose. It only reads the choice.
struct ShellColumns: Equatable, Sendable {
    let sidebar: SidebarMode
    let runList: Bool
    let rightPanel: RightPanelPlace

    init(sidebar: SidebarMode, runList: Bool, rightPanel: RightPanelPlace) {
        self.sidebar = sidebar
        self.runList = runList
        self.rightPanel = rightPanel
    }

    /// `rightPanelOver` is whether the person opened the panel over the page. `keeps` is the side
    /// that stays when a window from 1180 pt on still has no room for the list, the run and the
    /// panel: the one opened last.
    init(
        windowWidth: CGFloat, sidebarOpen: Bool, runListShown: Bool, rightPanelShown: Bool,
        rightPanelOver: Bool, keeps: ShellSide
    ) {
        let sidebar = SidebarLayout.mode(chosenOpen: sidebarOpen, windowWidth: windowWidth)
        guard windowWidth >= SidebarLayout.rightPanelColumnFrom else {
            self.init(
                sidebar: sidebar, runList: runListShown,
                rightPanel: rightPanelOver ? .over : .closed)
            return
        }
        let row = windowWidth - sidebar.width - 2 * Tokens.Spacing.contentPadding
        let shown = RunsLayout.shownSides(
            width: row, list: runListShown, panel: rightPanelShown, keep: keeps)
        self.init(
            sidebar: sidebar, runList: shown.list, rightPanel: shown.panel ? .column : .closed)
    }
}
