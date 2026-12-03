import AppKit
import Foundation
import ServiceManagement

/// The login item of the app (ruling E74). Tests use a fake; they never register a real one.
public protocol LoginItemControl {
    /// True when the app is registered to open at login.
    var isEnabled: Bool { get }
    /// True when the system waits for the person to approve the item in Login Items settings.
    var requiresApproval: Bool { get }
    /// Registers or unregisters the item.
    func setEnabled(_ on: Bool) throws
}

/// The live control over `SMAppService.mainApp`.
public struct LiveLoginItemControl: LoginItemControl {
    public init() {}

    public var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    public var requiresApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    public func setEnabled(_ on: Bool) throws {
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Opens Login Items in System Settings.
    public static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// Settings of the app's presence (ruling E74).
public enum AppPresence {
    /// UserDefaults key of "Open at login". Default off.
    public static let openAtLoginKey = "openAtLogin"
    /// UserDefaults key of "Hide from the Dock when no window is open". Default on.
    public static let hideFromDockKey = "hideFromDockWhenClosed"

    /// The kept value of "Hide from the Dock when no window is open"; true when none is stored.
    public static func hideFromDock(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: hideFromDockKey) == nil
            ? true : defaults.bool(forKey: hideFromDockKey)
    }

    /// The activation policy: `.accessory` only when the setting is on and no window is visible.
    public static func activationPolicy(hideFromDock: Bool, visibleWindows: Int)
        -> NSApplication.ActivationPolicy
    {
        hideFromDock && visibleWindows <= 0 ? .accessory : .regular
    }
}
