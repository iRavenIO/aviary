import AviaryDesignSystem
import CoreGraphics

/// How the sidebar shows: open with its labels, as the rail of tiles, or not at all.
enum SidebarMode: Equatable, Sendable {
    case full
    case rail
    case hidden
}

/// The widths of the window's left side (owner's review of 6 December 2026, picture 20): a
/// sidebar label is never cut. The open sidebar has one fixed width; when the window cannot
/// hold it and the page's least width, the sidebar shows as the rail instead.
enum SidebarLayout {
    /// The open sidebar: wide enough for the longest label ("Virtual Machines" with its tile and
    /// badge) at the sidebar's padding.
    static let fullWidth: CGFloat = Tokens.Sidebar.minimumWidth

    /// The rail of tiles.
    static let railWidth: CGFloat = Tokens.RowHeight.sidebarRail

    /// The least width of a page: the Runs page's run with one side column (task G-6), the
    /// widest least width of all pages. The other pages flow into any width above it.
    static let pageMinWidth: CGFloat = Tokens.Panel.width + 1 + RunsLayout.leastRunWidth

    /// The window's least width: the rail and the page's least width.
    /// Spec is silent: spec 4.5 names 1024 pt; the rail lets the window go narrower than that.
    static let windowMinWidth: CGFloat = railWidth + pageMinWidth

    /// The window's least height (spec 4.5).
    static let windowMinHeight: CGFloat = Tokens.Window.minimumHeight

    /// How the sidebar shows. A sidebar the person closed is gone, with no tiles left (owner's
    /// request, 6 December 2026); the toggle above the page opens it again. An open one
    /// becomes the rail while the window is narrower than the open sidebar and the page's
    /// least width, and opens again once there is room.
    static func mode(chosenOpen: Bool, windowWidth: CGFloat, pageMinWidth: CGFloat) -> SidebarMode {
        guard chosenOpen else { return .hidden }
        return windowWidth >= fullWidth + 1 + pageMinWidth ? .full : .rail
    }
}
