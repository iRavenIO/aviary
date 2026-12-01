import Foundation

/// How each end of the XPC connection checks the other (plan ruling R4, spec 14.1).
///
/// Both policies are plain values, so tests read them. `#if DEBUG` appears once, in
/// `PeerPolicy.forThisBuild`.
public enum PeerPolicy: Sendable, Equatable {
    /// Release: the peer must satisfy this code signing requirement.
    case signed(requirement: String)
    /// Debug: no requirement; the peer's effective user id must be this one.
    case sameUser(uid: uid_t)

    /// A team identifier is exactly 10 characters, A-Z and 0-9.
    public static func isValid(teamIdentifier: String) -> Bool {
        teamIdentifier.utf8.count == 10
            && teamIdentifier.utf8.allSatisfy {
                ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39)
            }
    }

    /// The Release requirement of spec 14.1. An empty or malformed team identifier is refused.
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

    /// The one place that picks the policy by build type.
    public static func forThisBuild(teamIdentifier: String) throws(AviaryError) -> PeerPolicy {
        #if DEBUG
            return debug()
        #else
            return try release(teamIdentifier: teamIdentifier)
        #endif
    }

    /// The decision the listener makes for an incoming peer. A signed policy leaves the check
    /// to the system, which refuses a peer before the listener sees it.
    public func accepts(peerUserId: uid_t) -> Bool {
        switch self {
        case .signed: return true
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
