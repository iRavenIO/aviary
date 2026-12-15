import AppKit
import AviaryAppCore
import Observation
import SwiftUI

/// Keeps the activation policy in step with the open windows and the Dock setting (ruling E74).
@MainActor final class ActivationPolicyWatcher {
    private var tokens: [NSObjectProtocol] = []
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeOcclusionStateNotification, UserDefaults.didChangeNotification,
        ]
        for name in names {
            tokens.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    let closing = note.name == NSWindow.willCloseNotification
                    let window = note.object as? NSWindow
                    MainActor.assumeIsolated { self?.apply(excluding: closing ? window : nil) }
                })
        }
    }

    /// Windows a person can see and work in; panels, the popover and the status bar do not count.
    private func visibleWindows(excluding closing: NSWindow?) -> Int {
        NSApp.windows.filter {
            $0 !== closing && $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain
                && !($0 is NSPanel)
        }.count
    }

    private func apply(excluding closing: NSWindow?) {
        let policy = AppPresence.activationPolicy(
            hideFromDock: AppPresence.hideFromDock(in: defaults),
            visibleWindows: visibleWindows(excluding: closing))
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }
}

/// The menu bar item (ruling E73, changed by the owner on 7 December 2026). A left click shows
/// the popover. A right click, Control-click or two-finger click does nothing.
@MainActor final class StatusItemController: NSObject {
    private let model: AppModel
    private let navigation: AppNavigation
    private let item: NSStatusItem
    private let popover = NSPopover()
    /// W7: the panel that shows an open access request without a click.
    private var requestPanel: AccessRequestPresenter?

    init(model: AppModel, navigation: AppNavigation, setup: SetupModel?) {
        self.model = model
        self.navigation = navigation
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        if let button = item.button {
            let image = NSImage(named: "MenuBarIcon")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Aviary"
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp])
        }
        watchAccessRequests()
        requestPanel = AccessRequestPresenter(
            model: model,
            anchor: { [weak self] in
                guard let button = self?.item.button, let window = button.window else { return nil }
                return window.convertToScreen(button.convert(button.bounds, to: nil))
            })
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPopover(
                model: model, navigation: navigation, setup: setup,
                dismiss: { [weak self] in self?.popover.performClose(nil) }))
    }

    /// C7: a mark beside the icon while an access request is open.
    private func watchAccessRequests() {
        let open = withObservationTracking {
            model.access.hasOpen
        } onChange: { [weak self] in
            Task { @MainActor in self?.watchAccessRequests() }
        }
        guard let button = item.button else { return }
        item.length = open ? NSStatusItem.variableLength : NSStatusItem.squareLength
        button.title = open ? "\u{25CF}" : ""
        button.imagePosition = open ? .imageLeading : .imageOnly
        button.toolTip = open ? "Aviary: the agent asks for access" : "Aviary"
    }

    /// Shows the panel under the menu bar item: at launch and on a Dock click (B1).
    func showPanel() {
        guard let button = item.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        guard StatusClick.opensPopover(type: event.type, modifiers: event.modifierFlags) else {
            return
        }
        // W7: while a request is open the icon shows the request, not the popover.
        if model.access.hasOpen, let requestPanel {
            popover.performClose(nil)
            requestPanel.toggle()
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            showPanel()
        }
    }
}
