import Foundation

/// The first version's effective defaults: the specification's defaults with every deferred
/// feature switched off (ADR 0006).
///
/// Some defaults of the specification ask for a feature the first version defers, such as
/// warm VMs or canary files. `VersionGate` refuses those values in a user's file; the gate
/// applies to files only. The product's own defaults are the built-in tree with the overlay
/// of `rows` on top, so the built-in tree keeps the specification's text and this table is the
/// one place that says where the first version differs. The tests keep the table in step with
/// `VersionGate.rules`: it holds exactly the keys the gate would refuse in the built-in tree.
public enum V1Defaults {
    /// The value an overlay row puts in place.
    public enum Value: Sendable, Equatable {
        case bool(Bool)
        case int(Int)
        /// A mapping with no entries, for a section that exists only for a deferred feature.
        case emptyMapping
    }

    /// One difference from the specification's default.
    public struct Row: Sendable {
        /// The key path, written as in the key reference of spec 13.4.
        public let key: String
        /// The first version's value.
        public let value: Value
        /// The id of the `VersionGate.rules` row that refuses the specification's value.
        public let gateRule: String
        /// The ADR 0006 row or amendment behind it.
        public let source: String
    }

    /// The ids of the agent definitions the app bundles in `Contents/Resources/agents`
    /// (ADR 0006, amendment C59). Only these agents may be enabled; `VersionGate` and the
    /// `--agent` option of aviaryd take the list from here. A test keeps it equal to the files
    /// in `apps/Aviary/Resources/agents`.
    public static let bundledAgentIDs = ["claude-code", "codex"]

    /// The overlay. One row per key the gate would refuse in the built-in tree.
    public static let rows: [Row] = [
        Row(
            key: "vm.warm.linux", value: .int(0), gateRule: "warm-linux",
            source: "ADR 0006 Images (warm VMs)"),
        Row(
            key: "security.canaries", value: .bool(false), gateRule: "canaries",
            source: "ADR 0006 Record (canary files)"),
        Row(
            key: "security.pauseOnCanary", value: .bool(false), gateRule: "pause-on-canary",
            source: "ADR 0006 Record (monitor pause rules)"),
        Row(
            key: "agents.droid.enabled", value: .bool(false), gateRule: "agent-enabled",
            source: "ADR 0006 Agents and amendment C59 (Claude Code and Codex only)"),
        Row(
            key: "run.network.registry.cooldownDays", value: .int(0),
            gateRule: "registry-cooldown", source: "ADR 0006 Supply chain (package cooldown)"),
        Row(
            key: "run.network.registry.installScripts", value: .bool(true),
            gateRule: "registry-install-scripts",
            source: "ADR 0006 Supply chain (install scripts are not blocked)"),
        Row(
            key: "run.changes.limits", value: .emptyMapping, gateRule: "apply-limits",
            source: "ADR 0006 Change handling (limits of automatic apply)"),
        Row(
            key: "run.filesystem.direct", value: .emptyMapping,
            gateRule: "filesystem-direct-section", source: "ADR 0006 Filesystem (Direct mount)"),
    ]

    /// The built-in tree with the overlay applied, for a machine with `physicalMemory` bytes.
    /// Every mark stays in `<built-in>`.
    public static func tree(physicalMemory: UInt64) -> ConfigNode {
        var root = BuiltInDefaults.tree(physicalMemory: physicalMemory)
        for row in rows {
            let steps = row.key.split(separator: ".").map(String.init)
            root = replacing(root, steps: steps[...], with: row.value)
        }
        return root
    }

    /// The overlaid tree for this Mac. Never used by tests, which pass the memory in.
    public static func treeForThisMac() -> ConfigNode {
        tree(physicalMemory: ProcessInfo.processInfo.physicalMemory)
    }

    /// `node` with the value at `steps` replaced; the replaced node keeps its mark.
    private static func replacing(
        _ node: ConfigNode, steps: ArraySlice<String>, with value: Value
    ) -> ConfigNode {
        guard let step = steps.first else {
            switch value {
            case .bool(let b): return ConfigNode(.bool(b), mark: node.mark)
            case .int(let i): return ConfigNode(.int(i), mark: node.mark)
            case .emptyMapping: return ConfigNode(.mapping([]), mark: node.mark)
            }
        }
        guard let entries = node.entries else {
            preconditionFailure("V1Defaults: no mapping at \(step)")
        }
        precondition(entries.contains { $0.key == step }, "V1Defaults: no key \(step)")
        let changed = entries.map { entry -> ConfigNode.Entry in
            guard entry.key == step else { return entry }
            return ConfigNode.Entry(
                key: entry.key, keyMark: entry.keyMark,
                value: replacing(entry.value, steps: steps.dropFirst(), with: value))
        }
        return ConfigNode(.mapping(changed), mark: node.mark)
    }
}
