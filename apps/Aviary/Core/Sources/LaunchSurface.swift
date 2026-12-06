import Foundation

/// What brought the app forward (owner's review of 6 December 2026, B1).
public enum LaunchEvent: Sendable, Equatable {
    /// The app started: from Finder, the Dock, Spotlight or `open`.
    case launch
    /// The app runs and the person opened it again: a click on the Dock icon, or a second
    /// launch from Finder or Spotlight.
    case reopen
    /// A URL or a command line request. `targetsPage` is true when it names a page or a window,
    /// such as `aviary://review/<run-id>`.
    case request(targetsPage: Bool)
    /// A click on one of the app's notifications.
    case notification
}

/// Where the app shows itself.
public enum LaunchSurface: Sendable, Equatable {
    /// The panel under the menu bar icon; no window opens.
    case panel
    /// The main window.
    case window
    /// The Setup window.
    case setup
}

/// The launch rule of B1: opening Aviary shows the panel under the menu bar icon and not the
/// main window. The window opens from the panel, a notification or a request that names a page.
/// The first launch, and a launch while setup is not finished, open Setup instead.
public enum LaunchRule {
    /// The UserDefaults key set once the app has started at least once. A Bool.
    public static let launchedBeforeKey = "aviary.launchedBefore"

    /// The surface for `event`.
    /// - Parameters:
    ///   - launchedBefore: whether the app started before on this Mac.
    ///   - setupFinished: whether every setup step is done or skipped (`SetupModel`).
    public static func surface(
        for event: LaunchEvent, launchedBefore: Bool, setupFinished: Bool
    ) -> LaunchSurface {
        switch event {
        case .launch:
            return launchedBefore && setupFinished ? .panel : .setup
        case .reopen:
            return .panel
        case .request(let targetsPage):
            return targetsPage ? .window : .panel
        case .notification:
            return .window
        }
    }

    /// The surface at launch from the values kept in `defaults`. "Do not show at launch" in Setup
    /// counts as finished, except on the very first launch.
    public static func atLaunch(defaults: UserDefaults) -> LaunchSurface {
        let finished =
            defaults.bool(forKey: SetupModel.finishedKey)
            || defaults.bool(forKey: SetupModel.hideAtLaunchKey)
        return surface(
            for: .launch, launchedBefore: defaults.bool(forKey: launchedBeforeKey),
            setupFinished: finished)
    }
}

/// Where the app runs from (B2). From a disk image, or from the copy macOS moves to a random
/// place before a first open (app translocation), the app asks to be dragged to Applications
/// first and registers no background service.
public enum InstallLocation {
    /// The one sentence the app shows instead of starting the service.
    public static let dragSentence =
        "Drag Aviary to your Applications folder, then open it from there."

    /// Whether the app at `bundlePath` must be moved to Applications before it starts its
    /// service: a translocated copy, or a copy on another volume that is not inside an
    /// Applications folder (a mounted disk image).
    public static func needsMove(bundlePath: String) -> Bool {
        let parts = (bundlePath as NSString).pathComponents
        if parts.contains("AppTranslocation") { return true }
        guard bundlePath.hasPrefix("/Volumes/") else { return false }
        return !parts.contains("Applications")
    }
}
