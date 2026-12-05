// The bypass list (ruling M7) beside the rules of a run. av-proxy and av-injector make the same
// checks (`gateway/internal/wire/bypass.go`) and do not trust these.

/// What the bypass list allows beside it.
public enum GatewayBypass {
    /// Why a rule cannot hold beside the bypass list, or nil when it can. A bypassed host is
    /// relayed unread, so neither a credential nor a limit of a rule (methods, paths, a body
    /// limit other than the default, WebSocket, a schema) could take effect there (review 3,
    /// A-M1 and A-L3). A host-wide rule with no limits is what allows a bypass host in
    /// allowlist mode, so it stays.
    public static func conflict(_ rule: GatewayRule, bypass: [String]) -> String? {
        let limits = limitNames(rule)
        let credential = !(rule.credential ?? "").isEmpty
        guard credential || !limits.isEmpty else { return nil }
        guard let pattern = bypass.first(where: { overlaps(rule.host, $0) }) else { return nil }
        if credential {
            return "The rule \(rule.id) adds a credential for \(rule.host), but "
                + "run.network.tlsPassthrough lists \(pattern), so the gateway never "
                + "opens that traffic and cannot add the credential. Remove the host "
                + "from one of the two."
        }
        return "The rule \(rule.id) limits \(limits.joined(separator: ", ")) for \(rule.host), "
            + "but run.network.tlsPassthrough lists \(pattern). A bypassed host is not "
            + "inspected, so the rule's limits could not hold. Remove the limits or the "
            + "bypass entry."
    }

    /// The limits a rule sets; empty for a host-wide rule.
    static func limitNames(_ rule: GatewayRule) -> [String] {
        var names: [String] = []
        if !rule.methods.isEmpty { names.append("methods") }
        if !rule.paths.isEmpty { names.append("paths") }
        if rule.maxRequestBytes != GatewayRule.defaultMaxRequestBytes {
            names.append("the body size")
        }
        if rule.websocket { names.append("WebSocket") }
        if !(rule.schema ?? "").isEmpty { names.append("the schema") }
        return names
    }

    /// Whether a bypass pattern is `*.` and a single label, such as `*.com` (review 3, A-L4).
    /// It would turn inspection off for every name under a public suffix.
    public static func isTooWide(_ pattern: String) -> Bool {
        let p = normal(pattern)
        guard p.hasPrefix("*.") else { return false }
        return !p.dropFirst(2).contains(".")
    }

    /// The message for a pattern `isTooWide` refuses.
    public static func tooWideMessage(_ pattern: String) -> String {
        "run.network.tlsPassthrough lists \(pattern), which would turn inspection off for every "
            + "name under a public suffix. Name a base of two labels or more, such as "
            + "*.example.com."
    }

    /// Whether two host patterns can match the same name. A pattern is an exact name or
    /// `*.` and a suffix that matches every name under the suffix, not the suffix itself.
    public static func overlaps(_ a: String, _ b: String) -> Bool {
        let a = normal(a)
        let b = normal(b)
        switch (a.hasPrefix("*."), b.hasPrefix("*.")) {
        case (false, false):
            return a == b
        case (false, true):
            return a.hasSuffix(String(b.dropFirst(1)))
        case (true, false):
            return b.hasSuffix(String(a.dropFirst(1)))
        case (true, true):
            let x = String(a.dropFirst(2))
            let y = String(b.dropFirst(2))
            return x == y || x.hasSuffix("." + y) || y.hasSuffix("." + x)
        }
    }

    private static func normal(_ host: String) -> String {
        var h = host.lowercased()
        while h.hasSuffix(".") { h.removeLast() }
        return h
    }
}
