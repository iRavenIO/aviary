import AppKit
import AviaryAppCore
import SwiftUI

/// Put behind the main window's content: it gives the window its saved frame and keeps it.
struct MainWindowFrame: NSViewRepresentable {
    let store: WindowFrameStore

    func makeNSView(context: Context) -> NSView { Keeper(store: store) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Keeper: NSView {
        private let store: WindowFrameStore

        init(store: WindowFrameStore) {
            self.store = store
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard window != nil else { return }
            // After SwiftUI has applied its default size.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                if let frame = store.frame(screens: NSScreen.screens.map(\.visibleFrame)) {
                    window.setFrame(frame, display: true)
                }
                for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                    center.addObserver(self, selector: #selector(keep), name: name, object: window)
                }
            }
        }

        @objc private func keep() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            store.save(window.frame)
        }
    }
}
