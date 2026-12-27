import Foundation

/// The server of an account: an address and the id of the app's client there. Both come from outside.
public struct AccountServer: Sendable, Equatable {
    public enum Readiness: Sendable, Equatable {
        case ready
        /// No client id: this server is not ready for sign-in.
        case notReadyForSignIn
    }

    public let address: URL
    public let clientID: String?

    public var readiness: Readiness { clientID == nil ? .notReadyForSignIn : .ready }

    /// Nil for an address that is not https, or that holds a user, a query or a fragment.
    /// A client id that is empty or has another form counts as none.
    public init?(address: URL, clientID: String?) {
        self.init(address: address, clientID: clientID, scheme: "https")
    }

    #if DEBUG
        /// For the tests alone: a stand-in server on this machine, without TLS. Not in a release build.
        init?(loopback address: URL, clientID: String?) {
            guard address.host() == "127.0.0.1" else { return nil }
            self.init(address: address, clientID: clientID, scheme: "http")
        }
    #endif

    private init?(address: URL, clientID: String?, scheme: String) {
        guard let parts = URLComponents(url: address, resolvingAgainstBaseURL: true),
            parts.scheme?.lowercased() == scheme, !(parts.host ?? "").isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        self.address = address
        let plain = clientID.flatMap { id in
            (1...128).contains(id.utf8.count)
                && id.utf8.allSatisfy { Self.allowed.contains($0) } ? id : nil
        }
        self.clientID = plain
    }

    private static let allowed = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-".utf8)
}
