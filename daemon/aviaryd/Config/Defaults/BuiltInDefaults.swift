import Foundation

/// A resource profile as the built-in defaults give it.
public struct BuiltInVMProfile: Sendable, Hashable {
    /// The key under `vm.profiles`: `small`, `standard` or `large`.
    public let name: String
    /// Virtual CPUs.
    public let cpus: Int
    /// Memory in whole binary gigabytes.
    public let memoryGB: Int

    /// A resource profile.
    public init(name: String, cpus: Int, memoryGB: Int) {
        self.name = name
        self.cpus = cpus
        self.memoryGB = memoryGB
    }

    /// The memory as a configuration size, such as `12GB`.
    public var memory: String { "\(memoryGB)GB" }
}

/// Level 1: the Strict profile and the key defaults, as a
/// `ConfigNode` tree.
///
/// Every node's mark points into the pseudo-file `<built-in>`. Lines and columns are those of
/// the tree written out as block YAML (two spaces per level, one key or sequence item per
/// line), so each default has a mark of its own that a "where did this come from" view can
/// show. Physical memory is an input: the Standard profile's memory depends on it, and tests pass it in rather than reading the machine.
public enum BuiltInDefaults {
    /// The file name in every mark of the built-in tree.
    public static let file = "<built-in>"

    /// The agent ids that get an `agents.<id>.enabled` entry (Integrations: Claude Code, Codex, Droid, all on).
    // Open point: whether the built-in tree lists agents by id. The app shows one toggle per
    // built-in agent, on by default, so each built-in agent gets an entry.
    public static let builtInAgentIDs: [String] =
        BuiltInData.shared.node("agents").entries?.map(\.key) ?? []

    /// The Standard profile's ceiling before it was raised.
    public static let standardMemoryCeilingGB =
        BuiltInData.shared.standardMemoryCeilingGB

    /// The Standard profile's memory: the smaller of 12 GB and 40% of physical memory, in whole binary gigabytes.
    // 40% of 16 GB is 6.4 GB, so the share is
    // rounded down to a whole gigabyte, and never below 1 GB.
    public static func standardMemoryGB(physicalMemory: UInt64) -> Int {
        let gib: UInt64 = 1 << 30
        let share = physicalMemory / 10 * BuiltInData.shared.standardMemoryTenths / gib
        return max(1, min(standardMemoryCeilingGB, Int(clamping: share)))
    }

    /// The three resource profiles, with the raised Standard.
    public static func vmProfiles(physicalMemory: UInt64) -> [BuiltInVMProfile] {
        let profiles = BuiltInData.shared.node("vm", "profiles").entries ?? []
        return profiles.map { entry in
            guard
                case .int(let cpus)? = entry.value.entries?.first(where: { $0.key == "cpus" })?
                    .value.value,
                let memory = entry.value.entries?.first(where: { $0.key == "memory" })?.value.string
            else { fatalError("The built-in defaults: vm profile \(entry.key)") }
            guard entry.key != "standard" else {
                return BuiltInVMProfile(
                    name: entry.key, cpus: cpus,
                    memoryGB: standardMemoryGB(physicalMemory: physicalMemory))
            }
            guard let gb = Int(memory.dropLast(2)), memory.hasSuffix("GB") else {
                fatalError("The built-in defaults: vm profile \(entry.key)")
            }
            return BuiltInVMProfile(name: entry.key, cpus: cpus, memoryGB: gb)
        }
    }

    /// The built-in tree for a machine with `physicalMemory` bytes of memory.
    public static func tree(physicalMemory: UInt64) -> ConfigNode {
        var writer = MarkWriter()
        return writer.root(entries(physicalMemory: physicalMemory))
    }

    /// The built-in tree for this Mac. Never used by tests, which pass the memory in.
    public static func treeForThisMac() -> ConfigNode {
        tree(physicalMemory: ProcessInfo.processInfo.physicalMemory)
    }

    // MARK: Content

    /// The tree of `shared/defaults`, with the memory of the Standard profile put in.
    private static func entries(physicalMemory: UInt64) -> [(String, Item)] {
        let memory = "\(standardMemoryGB(physicalMemory: physicalMemory))GB"
        func item(_ node: ConfigNode, at path: String) -> Item {
            switch node.value {
            case .bool(let value): return .bool(value)
            case .int(let value): return .int(value)
            case .string(let value):
                return .string(path == "vm.profiles.standard.memory" ? memory : value)
            case .sequence(let list): return .seq(list.map { item($0, at: path) })
            case .mapping(let list):
                return .map(
                    list.map {
                        ($0.key, item($0.value, at: path.isEmpty ? $0.key : "\(path).\($0.key)"))
                    })
            case .null, .float: fatalError("The built-in defaults: a value at \(path)")
            }
        }
        guard case .map(let entries) = item(BuiltInData.shared.tree, at: "") else {
            fatalError("The built-in defaults: no tree")
        }
        return entries
    }

    // MARK: Tree writing

    /// A default before it gets its marks.
    private indirect enum Item {
        case bool(Bool)
        case int(Int)
        case string(String)
        case seq([Item])
        case map([(String, Item)])
    }

    /// Turns items into nodes, giving each the line and column it would have in block YAML.
    private struct MarkWriter {
        private var line = 0

        mutating func root(_ entries: [(String, Item)]) -> ConfigNode {
            mapping(entries, depth: 0)
        }

        private func mark(_ line: Int, _ column: Int) -> SourceMark {
            SourceMark(file: BuiltInDefaults.file, line: line, column: column)
        }

        /// A mapping whose keys start on the next line, at `depth`.
        private mutating func mapping(_ entries: [(String, Item)], depth: Int) -> ConfigNode {
            var out: [ConfigNode.Entry] = []
            for (key, item) in entries {
                line += 1
                let keyColumn = depth * 2 + 1
                let keyMark = mark(line, keyColumn)
                let value = node(item, depth: depth, inlineColumn: keyColumn + key.count + 2)
                out.append(ConfigNode.Entry(key: key, keyMark: keyMark, value: value))
            }
            return ConfigNode(.mapping(out), mark: out.first?.keyMark ?? mark(line, depth * 2 + 1))
        }

        /// The value of an entry or item at `depth`. Scalars and empty collections sit on the
        /// current line at `inlineColumn`; other collections start on the next line.
        private mutating func node(_ item: Item, depth: Int, inlineColumn: Int) -> ConfigNode {
            let here = mark(line, inlineColumn)
            switch item {
            case .bool(let b):
                return ConfigNode(.bool(b), mark: here)
            case .int(let i):
                return ConfigNode(.int(i), mark: here)
            case .string(let s):
                return ConfigNode(.string(s), mark: here)
            case .map(let entries) where entries.isEmpty:
                return ConfigNode(.mapping([]), mark: here)
            case .map(let entries):
                return mapping(entries, depth: depth + 1)
            case .seq(let items) where items.isEmpty:
                return ConfigNode(.sequence([]), mark: here)
            case .seq(let items):
                var nodes: [ConfigNode] = []
                for element in items {
                    line += 1
                    let dashColumn = (depth + 1) * 2 + 1
                    nodes.append(node(element, depth: depth + 1, inlineColumn: dashColumn + 2))
                }
                return ConfigNode(.sequence(nodes), mark: nodes.first?.mark ?? here)
            }
        }
    }
}
