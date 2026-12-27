import AviaryKit
import Foundation

// The judge of a server's document (ADR 0015). Pure: what was taken before, the address and the
// bytes in, the answer out.

/// What the Keychain keeps: for each server address the highest version taken and the SHA-384
/// of its bytes, and which address is in force. It stays after a sign-out.
public struct ServerPolicyMark: Codable, Sendable, Equatable {
    public struct Taken: Codable, Sendable, Equatable {
        public var version: Int
        public var sha384: String

        public init(version: Int, sha384: String) {
            self.version = version
            self.sha384 = sha384
        }
    }

    public var inForce: String?
    public var servers: [String: Taken]
    /// Addresses whose server answered that it holds no policy, with nothing taken before.
    public var without: Set<String>?

    public init(inForce: String? = nil, servers: [String: Taken] = [:]) {
        self.inForce = inForce
        self.servers = servers
    }
}

public enum ServerPolicyVerdict: Sendable, Equatable {
    case taken(ServerPolicyMark.Taken)
    /// The same bytes as before: only the time of the fetch is new.
    case unchanged(ServerPolicyMark.Taken)
    case refused(reason: String, diagnostics: [Diagnostic])
    /// The server answered that it holds none.
    case noPolicy
}

public enum ServerPolicyJudge {
    /// The largest document taken.
    public static let largestDocument = 1_048_576

    /// One spelling for one server, so that another spelling does not start the count anew.
    /// Nil: not an address of a server. The way is TLS, so only `https` is one.
    public static func address(_ text: String) -> String? {
        guard var parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
            let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil,
            parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return nil }
        parts.scheme = "https"
        parts.host = host.hasSuffix(".") ? String(host.dropLast()) : host
        if parts.port == 443 { parts.port = nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.string
    }

    /// `address` is one that `address(_:)` gave; `file` is what diagnostics name.
    public static func judge(
        mark: ServerPolicyMark, address: String, bytes: Data, file: String
    ) -> ServerPolicyVerdict {
        guard bytes.count <= largestDocument else {
            return .refused(reason: "the document is larger than 1 MiB", diagnostics: [])
        }
        let document: PolicyDocument
        switch PolicySource.parse(bytes, path: file, source: .server) {
        case .active(let active): document = active.document
        case .invalid(_, let diagnostics, _):
            return .refused(reason: "the document is not valid", diagnostics: diagnostics)
        case .none, .refused:
            return .refused(reason: "the document is not valid", diagnostics: [])
        }
        let new = ServerPolicyMark.Taken(
            version: document.version, sha384: PolicySource.sha384Hex(bytes))
        guard let old = mark.servers[address] else { return .taken(new) }
        if new.version < old.version {
            return .refused(
                reason: "version \(new.version) is lower than version \(old.version), "
                    + "which was taken before",
                diagnostics: [])
        }
        if new.version == old.version {
            guard new.sha384 == old.sha384 else {
                return .refused(
                    reason: "version \(new.version) was taken before with other content",
                    diagnostics: [])
            }
            return .unchanged(new)
        }
        return .taken(new)
    }
}
