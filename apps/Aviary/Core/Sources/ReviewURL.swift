import Foundation

/// The URL that opens the Review window of one run (ruling H28): `aviary://review/<run-id>`.
/// The form is written here and nowhere else; the CLI writes the same form on its side.
public enum ReviewURL {
    public static let scheme = "aviary"
    public static let host = "review"
    /// Spec is silent: the longest run id accepted. Run ids are short; a longer text is not one.
    public static let maxRunIdLength = 64

    /// The URL for a run id, or nil when the id is not a valid one.
    public static func url(runId: String) -> URL? {
        guard isValidRunId(runId) else { return nil }
        return URL(string: "\(scheme)://\(host)/\(runId)")
    }

    /// The run id in a Review URL, or nil for any other URL. The URL comes from outside the app,
    /// so anything beyond the exact form is refused: another scheme or host, a user, a port, a
    /// query, a fragment, more path parts, a percent escape or a character outside the id set.
    public static func parse(_ url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            parts.scheme?.lowercased() == scheme, parts.host?.lowercased() == host,
            parts.user == nil, parts.password == nil, parts.port == nil,
            parts.query == nil, parts.fragment == nil
        else { return nil }
        let path = parts.percentEncodedPath
        guard path.hasPrefix("/") else { return nil }
        let id = String(path.dropFirst())
        return isValidRunId(id) ? id : nil
    }

    /// Letters, digits, `-` and `_` only (ASCII), 1 to `maxRunIdLength` characters.
    public static func isValidRunId(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= maxRunIdLength else { return false }
        return id.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == 0x2D || $0 == 0x5F
        }
    }
}
