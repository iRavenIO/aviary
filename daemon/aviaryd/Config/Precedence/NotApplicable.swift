import AviaryKit

/// Why a key of the effective configuration has no effect (spec 13.3): the key is kept, and the
/// effective view shows "not applicable" with the reason.
public struct NotApplicable: Sendable, Hashable {
    /// The reason, such as `direct writes`.
    public let reason: String
    /// The key whose effective value takes the effect away, such as `run.filesystem.mode`.
    public let because: KeyPath

    /// A not-applicable mark.
    public init(reason: String, because: KeyPath) {
        self.reason = reason
        self.because = because
    }

    /// The text the effective view shows, such as `not applicable: direct writes` (spec 9.9,
    /// CF-7).
    public var display: String { "not applicable: \(reason)" }
}

/// The pairs of keys where one key's effective value makes the other meaningless.
///
/// These are the pairs the specification names: `run.changes.apply` under
/// `run.filesystem.mode: direct` (spec 7.3, 9.9, 13.3), and `run.network.quic` under
/// `run.network.mode: allowlist` (spec 13.4 "open mode only", 13.7).
/// The same pairs written in one file are a validation error (spec 13.7); inherited across
/// levels they are kept and marked here.
public enum NotApplicableRules {
    /// One pair: `key` has no effect while `controller` is `value`.
    public struct Rule: Sendable, Hashable {
        /// The key that loses its effect.
        public let key: KeyPath
        /// The key whose value decides.
        public let controller: KeyPath
        /// The controller's value that takes the effect away.
        public let value: String
        /// The reason shown.
        public let reason: String

        /// A rule.
        public init(key: KeyPath, controller: KeyPath, value: String, reason: String) {
            self.key = key
            self.controller = controller
            self.value = value
            self.reason = reason
        }
    }

    // Spec is silent on the reason text for the two open-mode-only keys; "allowlist mode" names
    // the controlling value the way "direct writes" does for run.changes.apply.
    /// The reason shown beside an open-mode-only key under `run.network.mode: allowlist`.
    public static let allowlistModeReason = "allowlist mode"
    /// The reason shown beside a key that mode blocked takes the effect of (amendment C65).
    public static let blockedModeReason = "blocked mode"
    /// The reason shown beside a key that mode agent-mcp takes the effect of (amendment C71).
    public static let agentMcpModeReason = "agent-mcp mode"

    /// Every rule, in a fixed order.
    public static let rules: [Rule] = [
        Rule(
            key: KeyPath(keys: "run", "changes", "apply"),
            controller: KeyPath(keys: "run", "filesystem", "mode"),
            value: FilesystemMode.direct.rawValue,
            reason: ChangeHandling.directWritesReason),
        // run.network.tlsPassthrough (the bypass list) applies in both modes since amendment
        // C43 (ruling M7 of M5 wave 13): in allowlist mode its host must also be allowed.
        Rule(
            key: KeyPath(keys: "run", "network", "quic"),
            controller: KeyPath(keys: "run", "network", "mode"),
            value: NetworkMode.allowlist.rawValue,
            reason: allowlistModeReason),
        // Amendment C65: in mode blocked only the agent's own rules hold; QUIC and the bypass
        // list do not.
        Rule(
            key: KeyPath(keys: "run", "network", "quic"),
            controller: KeyPath(keys: "run", "network", "mode"),
            value: NetworkMode.blocked.rawValue,
            reason: blockedModeReason),
        Rule(
            key: KeyPath(keys: "run", "network", "tlsPassthrough"),
            controller: KeyPath(keys: "run", "network", "mode"),
            value: NetworkMode.blocked.rawValue,
            reason: blockedModeReason),
        // Amendment C71: mode agent-mcp is blocked plus the MCP servers' hosts and forwards.
        Rule(
            key: KeyPath(keys: "run", "network", "quic"),
            controller: KeyPath(keys: "run", "network", "mode"),
            value: NetworkMode.agentMcp.rawValue,
            reason: agentMcpModeReason),
        Rule(
            key: KeyPath(keys: "run", "network", "tlsPassthrough"),
            controller: KeyPath(keys: "run", "network", "mode"),
            value: NetworkMode.agentMcp.rawValue,
            reason: agentMcpModeReason),
    ]

    /// The not-applicable mark of `key` in the effective tree `tree`, or `nil` when the key
    /// keeps its effect.
    public static func mark(for key: KeyPath, in tree: ConfigNode) -> NotApplicable? {
        for rule in rules where rule.key == key {
            if tree.node(at: rule.controller)?.string == rule.value {
                return NotApplicable(reason: rule.reason, because: rule.controller)
            }
        }
        return nil
    }
}
