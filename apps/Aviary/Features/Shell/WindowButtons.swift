import AppKit
import AviaryDesignSystem
import SwiftUI

/// Where the window's close, minimise and zoom buttons stand, so the title row can start beside
/// them and in line with them. A window in full screen shows none.
struct WindowButtons: Equatable, Sendable {
    /// The right end of the last button, from the window's left edge. The value of a window that
    /// has not told its own yet.
    var trailing: CGFloat = 70
    /// The middle of the buttons, from the window's upper edge.
    var middle: CGFloat = 16
    var fullScreen = false

    /// The room the title row leaves at its left end beside a sidebar of the given width.
    func lead(sidebarWidth: CGFloat) -> CGFloat {
        guard !fullScreen else { return 0 }
        return max(
            0, trailing + Tokens.Spacing.xs - ShellPanelMetrics.toggleInset - sidebarWidth)
    }

    /// The middle of the title row's toggles: in line with the buttons, or of the row without them.
    var toggleMiddle: CGFloat { fullScreen ? ShellPanelMetrics.titleRowHeight / 2 : middle }

    /// The strip at the top of the sidebar that belongs to the buttons.
    var sidebarStrip: CGFloat { fullScreen ? 0 : ShellPanelMetrics.windowStripHeight }

    @MainActor static func read(_ window: NSWindow) -> WindowButtons {
        var found = WindowButtons()
        found.fullScreen = window.styleMask.contains(.fullScreen)
        if let zoom = window.standardWindowButton(.zoomButton), zoom.superview != nil {
            let place = zoom.convert(zoom.bounds, to: nil)
            found.trailing = place.maxX
            found.middle = window.frame.height - place.midY
        }
        return found
    }
}

/// Reads the place of the window's buttons when the view comes into a window, and again when the
/// window changes its size or goes in or out of full screen. It draws nothing.
struct WindowButtonsReader: NSViewRepresentable {
    @Binding var buttons: WindowButtons

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onRead = { buttons = $0 }
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        var onRead: ((WindowButtons) -> Void)?
        private var last: WindowButtons?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            for name in [
                NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification,
            ] {
                center.addObserver(
                    self, selector: #selector(windowChanged), name: name, object: window)
            }
            // Not inside the update of the view that made this one.
            DispatchQueue.main.async { [weak self] in self?.windowChanged() }
        }

        @objc private func windowChanged() {
            guard let window else { return }
            let now = WindowButtons.read(window)
            guard now != last else { return }
            last = now
            onRead?(now)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
