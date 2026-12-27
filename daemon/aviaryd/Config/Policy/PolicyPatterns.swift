/// The matcher of a policy's ceiling patterns.
///
/// A pattern is one of:
/// - `*`: any entry;
/// - `*.d`: any subdomain of `d`, at any depth, but not `d` itself;
/// - a path prefix ending in `/`: any path below that folder;
/// - anything else: the entry's exact text.
///
/// The gateway's matcher is in Go and cannot be reused here, so this one is deliberately
/// small. Every other form is exact text, so a pattern the matcher does not know can only
/// refuse more, never let more through.
public enum PolicyPatterns {
    /// True when `subject` matches one of `patterns`. With `hosts`, both are DNS names and
    /// match without regard to case; paths, names and ports match case-sensitively.
    public static func matches(_ subject: String, anyOf patterns: [String], hosts: Bool = false)
        -> Bool
    {
        patterns.contains { matches(subject, pattern: $0, hosts: hosts) }
    }

    /// True when `subject` matches `pattern`. With `hosts`, the match ignores letter case, as
    /// DNS names do (RFC 4343).
    public static func matches(_ subject: String, pattern: String, hosts: Bool = false) -> Bool {
        if hosts {
            return matches(subject.lowercased(), pattern: pattern.lowercased(), hosts: false)
        }
        if subject.isEmpty { return false }
        if pattern == "*" { return true }
        if pattern.hasPrefix("*.") {
            let domain = String(pattern.dropFirst(2))
            guard !domain.isEmpty, !domain.contains("*") else { return false }
            let suffix = "." + domain
            guard subject.hasSuffix(suffix), subject.count > suffix.count else { return false }
            // The label in front of the domain must be a real label, not another dot.
            let label = subject.dropLast(suffix.count)
            return !label.hasSuffix(".") && !label.hasPrefix(".") && !label.contains("..")
        }
        if pattern.hasSuffix("/"), pattern.hasPrefix("/") {
            guard subject.hasPrefix(pattern), subject.count > pattern.count else { return false }
            return isPlainPath(subject)
        }
        return subject == pattern
    }

    /// True when `path` is absolute and has no empty, `.` or `..` part, so a prefix match on
    /// it cannot be escaped by walking up out of the folder.
    static func isPlainPath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        for (i, part) in parts.enumerated() {
            if part == "." || part == ".." { return false }
            // A trailing slash leaves one empty last part; an empty part elsewhere is `//`.
            if part.isEmpty && i != parts.count - 1 { return false }
        }
        return true
    }
}
