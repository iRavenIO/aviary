import AviaryKit
import Foundation

/// The Dashboard's warning about a run with an open network (amendment C61). It replaces the
/// "Preview build" banner of ruling S3, whose words were false for the build that `make app`
/// makes: every run goes through its gateway, keys stay on the host and the VM gets only
/// placeholders (`LiveServeServices.swift`, `RunCoordinator.swift`). Only a run whose network
/// mode is open has traffic that its allow list does not limit (amendment C12).
public enum OpenNetworkNotice {
    public static let title = "Open network"
    public static let body =
        "A run has an open network. Its traffic is not limited to the allow list, but Aviary "
        + "records it. Your keys stay on this Mac, and the VM gets only placeholders."

    /// The profiles whose network is open (spec profiles and amendment C12). Used only for a
    /// summary from an older daemon, which does not send the mode.
    public static let openProfiles: Set<String> = ["open-network", "direct", "full-access"]

    /// Whether the notice shows, from the active runs. The run's mode decides: the mode set by
    /// the configuration, by `--net open` or by a live switch. The profile name decides only
    /// when the mode is absent.
    public static func shows(activeRuns: [RunSummary]) -> Bool {
        activeRuns.contains(where: isOpen)
    }

    /// Whether one run's network is open now.
    public static func isOpen(_ run: RunSummary) -> Bool {
        if let mode = run.networkMode { return mode == .open }
        return openProfiles.contains(run.profile)
    }
}
