import Foundation

/// The first version's effective defaults: the built-in defaults with every deferred
/// feature switched off.
///
/// Some built-in defaults ask for a feature the first version defers, such as
/// warm VMs or canary files. `VersionGate` refuses those values in a user's file; the gate
/// applies to files only. The product's own defaults are the built-in tree with the overlay
/// of `rows` on top, so the built-in tree keeps the full design and this table is the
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

    /// One difference from the built-in default.
    public struct Row: Sendable {
        /// The key path, written as in the key reference.
        public let key: String
        /// The first version's value.
        public let value: Value
        /// The id of the `VersionGate.rules` row that refuses the built-in value.
        public let gateRule: String
        /// Where the row comes from.
        public let source: String
    }

    /// The ids of the agent definitions the app bundles in `Contents/Resources/agents`. Only these agents may be enabled; `VersionGate` and the
    /// `--agent` option of aviaryd take the list from here. A test keeps it equal to the files
    /// in `apps/Aviary/Resources/agents`.
    public static let bundledAgentIDs: [String] = BuiltInData.shared.bundledAgents

    /// The overlay. One row per key the gate would refuse in the built-in tree.
    public static let rows: [Row] = BuiltInData.shared.overlay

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
