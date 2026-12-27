/// `siftReport` (guest protocol 15): the sums of Sift's
/// reports of one rule, as the guest agent added them up from the datagrams of the agent's hook.
/// Untrusted: every number comes from the agent's side of the VM. The host shows the sums as such
/// and uses them for nothing else.
public struct GuestSiftReport: Sendable, Equatable, Hashable {
    /// One of `SiftRuleList.names`.
    public var rule: String
    /// The sifted calls summed here, at least 1.
    public var calls: Int
    public var bytesIn: Int
    public var bytesOut: Int
    public var linesLeftOut: Int

    public init(rule: String, calls: Int, bytesIn: Int, bytesOut: Int, linesLeftOut: Int) {
        self.rule = rule
        self.calls = calls
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.linesLeftOut = linesLeftOut
    }

    /// Bounds of a report, the same as the guest's (`proto/sift.go`). Every number.
    public static let bytesPerCall = 16 << 20
    public static let linesPerCall = 16 << 20
    public static let maxCalls = 1_000_000

    /// Throws unless the rule is on the list and 1 <= calls <= `maxCalls`,
    /// 0 <= bytesOut <= bytesIn <= calls * `bytesPerCall` and
    /// 0 <= linesLeftOut <= calls * `linesPerCall`.
    func validate(_ context: String) throws(AviaryError) {
        guard SiftRuleList.contains(rule) else {
            throw GuestWireError.message(context, "\"rule\" is not a known Sift rule")
        }
        guard (1...Self.maxCalls).contains(calls) else {
            throw GuestWireError.message(context, "\"calls\" is out of range")
        }
        guard (0...(calls * Self.bytesPerCall)).contains(bytesIn) else {
            throw GuestWireError.message(context, "\"bytesIn\" is out of range")
        }
        guard (0...bytesIn).contains(bytesOut) else {
            throw GuestWireError.message(context, "\"bytesOut\" is out of range")
        }
        guard (0...(calls * Self.linesPerCall)).contains(linesLeftOut) else {
            throw GuestWireError.message(context, "\"linesLeftOut\" is out of range")
        }
    }
}

/// The rule ids a Sift report may name. The list equals the guest's fixture
/// `guest/linux/internal/proto/siftrules.json` (a test compares them), which a guest test
/// compares with the guest's rules folder.
public enum SiftRuleList {
    public static let names: [String] = [
        "cap", "cargo-build", "cargo-test", "find", "generic", "git-commit", "git-pull", "go-test",
        "grep", "ls", "pip-install", "pytest", "repeat", "rg", "ruff", "tree",
        "tsc",
    ]

    private static let set = Set(names)

    public static func contains(_ rule: String) -> Bool { set.contains(rule) }
}
