import Foundation

/// How each end of the XPC connection checks the other.
///
/// Both policies are plain values, so tests read them. `PeerPolicy.forThisProgram` picks one by
/// the program's own signature, never by the build type: a release may be a Debug build.
public enum PeerPolicy: Sendable, Equatable {
    /// A program signed by a team: the peer must satisfy this code signing requirement, and its
    /// effective user id must be this program's.
    case signed(requirement: String)
    /// A program without a team (development, tests): no requirement; the peer's effective user
    /// id must be this one.
    case sameUser(uid: uid_t)

    /// A team identifier is exactly 10 characters, A-Z and 0-9.
    public static func isValid(teamIdentifier: String) -> Bool {
        teamIdentifier.utf8.count == 10
            && teamIdentifier.utf8.allSatisfy {
                ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39)
            }
    }

    /// The requirement. An empty or malformed team identifier is refused.
    public static func releaseRequirement(teamIdentifier: String) throws(AviaryError) -> String {
        guard isValid(teamIdentifier: teamIdentifier) else {
            throw AviaryError(
                .internal,
                message: "This build has no valid team identifier, so Aviary will not connect.")
        }
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    }

    public static func release(teamIdentifier: String) throws(AviaryError) -> PeerPolicy {
        .signed(requirement: try releaseRequirement(teamIdentifier: teamIdentifier))
    }

    public static func debug(uid: uid_t = geteuid()) -> PeerPolicy {
        .sameUser(uid: uid)
    }

    /// The one place that picks the policy. A program signed by a team demands that team of its
    /// peer. One without a team checks the user id. A signature that cannot be read throws: it
    /// never falls back to the user id.
    /// - Parameter teamIdentifier: reads the program's own team; tests give their own.
    public static func forThisProgram(
        teamIdentifier: () throws(AviaryError) -> String? = ProgramSignature.teamIdentifier
    ) throws(AviaryError) -> PeerPolicy {
        guard let team = try teamIdentifier() else { return debug() }
        return try release(teamIdentifier: team)
    }

    /// The listener's own check of an incoming peer: the user id, under both policies. The
    /// system checks the requirement of a signed policy as well; both must hold.
    public func accepts(peerUserId: uid_t) -> Bool {
        switch self {
        case .signed: return peerUserId == geteuid()
        case .sameUser(let uid): return peerUserId == uid
        }
    }

    /// Server end: `setConnectionCodeSigningRequirement` on the listener.
    public func apply(to listener: NSXPCListener) {
        if case .signed(let requirement) = self {
            listener.setConnectionCodeSigningRequirement(requirement)
        }
    }

    /// Client end: `setCodeSigningRequirement` on the connection.
    public func apply(to connection: NSXPCConnection) {
        if case .signed(let requirement) = self {
            connection.setCodeSigningRequirement(requirement)
        }
    }
}
