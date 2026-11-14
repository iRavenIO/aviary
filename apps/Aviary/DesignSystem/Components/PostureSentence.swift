import Foundation

// The one plain sentence under the posture strip (4.6, 7.3), built from the four dimensions.
// It never says "Secure" and never gives one safe or unsafe verdict (UX-8).

/// A declared guest user (spec 12.1): its name and whether it has sudo.
public struct DeclaredGuestUser: Sendable, Hashable {
    public let name: String
    public let hasSudo: Bool

    public init(name: String, hasSudo: Bool) {
        self.name = name
        self.hasSudo = hasSudo
    }
}

public enum PostureSentence {
    /// The sentence for `dimensions`.
    /// - Parameters:
    ///   - project: the project name shown in the sentence ("my-project").
    ///   - allowedDestinations: the number of allowlist rules; read only for an allowlist.
    ///   - declaredUser: the declared user, read only when the guest user is `.declared`.
    public static func make(
        _ dimensions: ProfileDimensions,
        project: String,
        allowedDestinations: Int = 0,
        declaredUser: DeclaredGuestUser? = nil
    ) -> String {
        let files: String =
            switch dimensions.files {
            case .isolated: "works on a copy of \(project)"
            case .direct: "writes \(project) directly"
            }

        let network: String =
            switch dimensions.network {
            case .allowlist:
                allowedDestinations == 1
                    ? "reaches 1 allowed destination"
                    : "reaches \(allowedDestinations) allowed destinations"
            case .open: "can reach any public host"
            }

        let hasRootPower: Bool
        let guest: String
        switch dimensions.guestUser {
        case .agent:
            hasRootPower = false
            guest = "runs unprivileged"
        case .root:
            hasRootPower = true
            guest = "runs as root in the VM"
        case .declared:
            // Spec is silent: wording for a declared user. It names the user and says
            // "with sudo" when it has it, as 4.3 does for the posture segment.
            let name = declaredUser?.name ?? "a declared user"
            hasRootPower = declaredUser?.hasSudo ?? false
            guest = hasRootPower ? "runs as \(name) with sudo" : "runs as \(name)"
        }

        var sentence = "The agent \(files), \(network) and \(guest)."

        if dimensions.files == .isolated {
            switch dimensions.changes {
            case .manual: sentence += " Changes wait for your review."
            // Spec is silent: wording for automatic change handling.
            case .automatic: sentence += " Changes are applied automatically."
            case .notApplicable: break
            }
        }

        // Spec is silent: when the recording sentence appears. The two examples of 7.3 show
        // it with open network (Full access) and not with an allowlist (Strict), so it
        // follows the open network; the "may have been altered" clause follows root power.
        let recorded = dimensions.network == .open
        switch (recorded, hasRootPower) {
        case (true, true):
            sentence +=
                " All traffic is recorded; events reported from inside the VM may have been altered."
        case (true, false):
            sentence += " All traffic is recorded."
        case (false, true):
            sentence += " Events reported from inside the VM may have been altered."
        case (false, false):
            break
        }
        return sentence
    }
}
