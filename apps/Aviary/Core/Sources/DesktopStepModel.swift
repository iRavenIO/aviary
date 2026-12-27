import AviaryKit
import Foundation
import Observation

/// The sign-in step "Use Aviary from Claude Desktop". The switch is on by
/// default. Going on runs the same enable as `aviary desktop enable` (through
/// `ClaudeDesktopModel`); a step that is already enabled changes nothing, and a switch that is
/// off writes nothing. The files are under the injected home, so tests touch none of the real ones.
@MainActor @Observable
public final class DesktopStepModel {
    public static let title = "Use Aviary from Claude Desktop"
    /// What the step changes, named before it does anything.
    public static let changesText =
        "Going on adds three marked lines at the top of ~/.ssh/config and writes "
        + "~/.aviary/ssh/config. Nothing else in ~/.ssh/config changes. You can turn it off "
        + "later in Settings."
    public static let alreadyText =
        "Already on. Aviary is in Claude Desktop's list of hosts, and nothing changes."
    public static let offText = "Off. Nothing is written."
    public static let afterText =
        "In Claude Desktop, add an SSH connection with the host aviary."

    /// The switch; on by default.
    public var wantsOn = true
    /// True once the files say the connection is set up.
    public private(set) var alreadyEnabled = false
    /// True after the person went on and the step ended without a failure.
    public private(set) var finished = false
    public private(set) var failure: String?
    public private(set) var isWorking = false
    /// True once the card was on screen. Nothing is written before that.
    public private(set) var shown = false

    @ObservationIgnored private let desktop: ClaudeDesktopModel
    @ObservationIgnored private let setup: DesktopSSHSetup

    public init(setup: DesktopSSHSetup, client: (any DesktopClient)?, executable: String?) {
        self.setup = setup
        self.desktop = ClaudeDesktopModel(setup: setup, client: client, executable: executable)
        self.alreadyEnabled = (try? setup.status()) == .enabled
    }

    /// Reads the files again.
    public func refresh() {
        alreadyEnabled = (try? setup.status()) == .enabled
    }

    /// The line under the switch.
    public var detail: String {
        if alreadyEnabled { return Self.alreadyText }
        return wantsOn ? Self.changesText : Self.offText
    }

    /// The line shown once the step is done: what to do in Claude Desktop.
    public var afterLine: String? {
        (finished || alreadyEnabled) && wantsOn ? Self.afterText : nil
    }

    /// The card is on screen: the step may act when the person goes on.
    public func markShown() {
        shown = true
        refresh()
    }

    /// Called when the person goes on with the sign-in: enables when the card was shown, the
    /// switch is on and the files do not say so yet. A switch that is off writes nothing and
    /// stays free to change.
    public func goOn() async {
        guard shown else { return }
        failure = nil
        refresh()
        guard wantsOn else { return }
        guard !alreadyEnabled else {
            finished = true
            return
        }
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        await desktop.confirmEnable()
        refresh()
        if alreadyEnabled {
            finished = true
        } else {
            failure = desktop.message ?? "Aviary could not be added to Claude Desktop."
        }
    }
}
