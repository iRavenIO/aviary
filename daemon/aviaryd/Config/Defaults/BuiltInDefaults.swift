import Foundation

/// A resource profile of spec 8.11 as the built-in defaults give it.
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

/// Level 1 of spec 13.3: the Strict profile and the defaults of 13.4 and 5.16, as a
/// `ConfigNode` tree.
///
/// Every node's mark points into the pseudo-file `<built-in>`. Lines and columns are those of
/// the tree written out as block YAML (two spaces per level, one key or sequence item per
/// line), so each default has a mark of its own that a "where did this come from" view can
/// show. Physical memory is an input: the Standard profile's memory depends on it
/// (amendment B7), and tests pass it in rather than reading the machine.
public enum BuiltInDefaults {
    /// The file name in every mark of the built-in tree.
    public static let file = "<built-in>"

    /// The agent ids of spec 12 that get an `agents.<id>.enabled` entry (spec 5.16,
    /// Integrations: Claude Code, Codex, Droid, all on).
    // Spec is silent on whether the built-in tree lists agents by id; 5.16 shows one toggle per
    // built-in agent, on by default, so each built-in agent gets an entry.
    public static let builtInAgentIDs = ["claude-code", "codex", "droid"]

    /// The Standard profile's ceiling before amendment B7 (spec 8.11).
    public static let standardMemoryCeilingGB = 12

    /// The Standard profile's memory: the smaller of 12 GB and 40% of physical memory
    /// (amendment B7), in whole binary gigabytes.
    // Spec is silent on rounding: B7 gives "6 GB on a 16 GB Mac" for 6.4 GB, so the share is
    // rounded down to a whole gigabyte, and never below 1 GB.
    public static func standardMemoryGB(physicalMemory: UInt64) -> Int {
        let gib: UInt64 = 1 << 30
        let share = physicalMemory / 10 * 4 / gib
        return max(1, min(standardMemoryCeilingGB, Int(clamping: share)))
    }

    /// The three resource profiles of spec 8.11, with amendment B7 applied to Standard.
    public static func vmProfiles(physicalMemory: UInt64) -> [BuiltInVMProfile] {
        [
            BuiltInVMProfile(name: "small", cpus: 2, memoryGB: 4),
            BuiltInVMProfile(
                name: "standard", cpus: 4,
                memoryGB: standardMemoryGB(physicalMemory: physicalMemory)),
            BuiltInVMProfile(name: "large", cpus: 8, memoryGB: 24),
        ]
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

    private static func entries(physicalMemory: UInt64) -> [(String, Item)] {
        let strict = SecurityProfile.builtInDefault.dimensions
        let applyMode: String
        switch strict.changeHandling {
        case .apply(let mode): applyMode = mode.rawValue
        case .notApplicable: applyMode = "manual"
        }
        let profiles: [(String, Item)] = vmProfiles(physicalMemory: physicalMemory).map {
            ($0.name, .map([("cpus", .int($0.cpus)), ("memory", .string($0.memory))]))
        }
        return [
            (
                "app",
                .map([
                    ("launchAtLogin", .bool(true)),
                    ("menuBarIcon", .bool(true)),
                    ("terminalApp", .string("terminal")),
                    ("banner", .bool(true)),
                ])
            ),
            (
                "run",
                .map([
                    ("profile", .string(SecurityProfile.builtInDefault.rawValue)),
                    (
                        "filesystem",
                        .map([
                            ("mode", .string(strict.filesystemMode.rawValue)),
                            ("direct", .map([("snapshot", .bool(true))])),
                            ("vmLocal", .seq(BuiltInLists.vmLocal.map { .string($0) })),
                            ("volumes", .seq([])),
                        ])
                    ),
                    ("guest", .map([("user", .string(strict.guestUser.name))])),
                    (
                        "network",
                        .map([
                            ("mode", .string(strict.networkMode.rawValue)),
                            ("deny", .seq([])),
                            ("tlsPassthrough", .seq([])),
                            ("allowPrivate", .seq([])),
                            ("blockAddresses", .seq([])),
                            (
                                "blockCountries",
                                .seq(BuiltInLists.blockedCountries.map { .string($0) })
                            ),
                            ("quic", .bool(false)),
                            ("recordBodies", .bool(true)),
                            (
                                "registry",
                                .map([
                                    ("cooldownDays", .int(7)),
                                    ("installScripts", .bool(false)),
                                ])
                            ),
                        ])
                    ),
                    ("ports", .seq([])),
                    (
                        "changes",
                        .map([
                            ("apply", .string(applyMode)),
                            ("review", .string("run-end")),
                            ("openReviewWindow", .bool(true)),
                            ("protectedDefaults", .bool(true)),
                            (
                                "limits",
                                .map([
                                    ("maxFiles", .int(200)),
                                    ("maxBytes", .string("20 MB")),
                                    ("maxDeletions", .int(50)),
                                    ("maxDeletionPercent", .int(20)),
                                ])
                            ),
                        ])
                    ),
                    ("vm", .map([("profile", .string("standard"))])),
                    (
                        "agent",
                        .map([
                            // Amendment C66: the default is Allow all (the owner's choice).
                            ("skipPermissions", .bool(true)),
                            ("importSettings", .bool(false)),
                        ])
                    ),
                    // Amendment C45: the context window and its marks.
                    (
                        "context",
                        .map([
                            ("size", .string("auto")),
                            ("warnAt", .int(70)),
                            ("actAt", .int(90)),
                            ("atAct", .string("notify")),
                        ])
                    ),
                ])
            ),
            // Amendment C45: every advice domain is off, and rules make the advice.
            (
                "auto",
                .map([
                    ("context", .string("off")),
                    ("memory", .string("off")),
                    ("model", .string("off")),
                    ("provider", .string("rules")),
                ])
            ),
            (
                "image",
                .map([
                    ("os", .string("linux")),
                    ("disk", .string("100GB")),
                    ("rosetta", .bool(false)),
                    ("build", .map([("network", .map([("mode", .string("allowlist"))]))])),
                ])
            ),
            (
                "images",
                .map([
                    ("autoRebuild", .bool(true)),
                    ("maxAgeDays", .int(14)),
                    ("keepVersions", .int(2)),
                    ("concurrentBuilds", .int(1)),
                ])
            ),
            (
                "vm",
                .map([
                    ("profiles", .map(profiles)),
                    ("memoryBudgetPercent", .int(75)),
                    ("warm", .map([("linux", .int(1)), ("macos", .int(0))])),
                ])
            ),
            (
                "security",
                .map([
                    ("terminalFilter", .bool(true)),
                    ("canaries", .bool(true)),
                    ("pauseOnCanary", .bool(true)),
                ])
            ),
            (
                "storage",
                .map([
                    ("root", .string("~/Library/Application Support/Aviary")),
                    ("keepRunsDays", .int(0)),
                    ("bodyRetentionDays", .int(30)),
                    ("workspaceRetentionDays", .int(7)),
                    ("undoRetentionDays", .int(30)),
                ])
            ),
            ("agents", .map(builtInAgentIDs.map { ($0, .map([("enabled", .bool(true))])) })),
            (
                "advanced",
                .map([
                    ("logLevel", .string("info")),
                    ("keepVM", .bool(false)),
                ])
            ),
        ]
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
