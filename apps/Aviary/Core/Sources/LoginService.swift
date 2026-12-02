import Foundation
import ServiceManagement

/// The four states of the login service (spec 3.1 step 2), the same as `SMAppService.Status`.
public enum LoginServiceState: Sendable, Equatable, CaseIterable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
}

/// What the app needs from the login service. The live type wraps `SMAppService`; tests use a fake.
public protocol LoginServiceControlling: Sendable {
    var state: LoginServiceState { get }
    func register() throws
    func unregister() throws
    /// Opens System Settings, Login Items and Extensions.
    func openLoginItems()
}

/// The login service over `SMAppService.agent(plistName:)`. Registering adds a login item, so
/// nothing calls this type until the Setup screen does (M6 part b).
public struct LiveLoginService: LoginServiceControlling {
    /// The plist in `Contents/Library/LaunchAgents` (spec 15.4).
    public static let plistName = "com.iraven.aviary.daemon.plist"

    public init() {}

    private var service: SMAppService { SMAppService.agent(plistName: Self.plistName) }

    public var state: LoginServiceState {
        switch service.status {
        case .notRegistered: return .notRegistered
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    public func register() throws { try service.register() }
    public func unregister() throws { try service.unregister() }
    public func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

/// The sentences the app shows for the login service.
public enum LoginServiceText {
    /// The sentence for a state.
    public static func sentence(for state: LoginServiceState) -> String {
        switch state {
        case .enabled:
            return "Aviary's background service starts when you log in."
        case .notRegistered:
            return "Aviary's background service is not set up yet. Turn it on to run agents."
        case .requiresApproval:
            return "Aviary's background service is turned off. Turn it on in System Settings, "
                + "General, Login Items and Extensions."
        case .notFound:
            return "Aviary cannot find its background service in the app. Reinstall Aviary."
        }
    }
}

/// Where the app bundle sits, for the check before registering (installer notes 3.4).
public enum BundleLocation: Sendable, Equatable {
    case fine
    /// Started from a random read-only path made by App Translocation.
    case translocated
    /// Started from a mounted disk image.
    case diskImage

    /// The sentence that asks the user to move the app, or nil when the place is fine.
    public var sentence: String? {
        switch self {
        case .fine: return nil
        case .translocated:
            return "Aviary is running from a temporary read-only place. Move Aviary to the "
                + "Applications folder, then open it again."
        case .diskImage:
            return "Aviary is running from a disk image. Move Aviary to the Applications "
                + "folder, eject the disk image, then open it again."
        }
    }

    /// Classifies an absolute bundle path. Pure: it looks at the text only.
    /// Spec is silent: the two places are told apart by the path text (installer notes 3.4).
    public static func check(bundlePath: String) -> BundleLocation {
        if bundlePath.contains("/AppTranslocation/") { return .translocated }
        if bundlePath.hasPrefix("/Volumes/") { return .diskImage }
        return .fine
    }
}
