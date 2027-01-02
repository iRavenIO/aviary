import Foundation

@testable import AviaryConfig

/// SplitMix64: a small, fast generator whose whole state is one seed, so a failing case is
/// reproduced from the seed alone.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func chance(_ p: Double) -> Bool { Double.random(in: 0..<1, using: &self) < p }

    mutating func pick<T>(_ items: [T]) -> T {
        items[Int.random(in: 0..<items.count, using: &self)]
    }

    /// Up to `max` items drawn from `pool`, repeats allowed.
    mutating func some<T>(_ pool: [T], max: Int) -> [T] {
        (0..<Int.random(in: 0...max, using: &self)).map { _ in pick(pool) }
    }
}

/// One random input to the fold: the levels in both forms, the model's and the fold's.
struct RandomScenario {
    /// The seed that made it.
    var seed: UInt64
    /// The levels as the reference model takes them.
    var model: [RefLevelInput]
    /// The same levels as the fold takes them, with a distinct file per level for its marks.
    var inputs: [LevelInput]
    /// The ids of the agent definition's own rules.
    var agentOwnRuleIDs: Set<String>
    /// Keys written at a level the key table forbids, when the scenario asked for them.
    var forbidden: [(level: RefLevel, path: String)]

    /// The fold's input for `level`, if the scenario has that level.
    func input(_ level: RefLevel) -> LevelInput? {
        inputs.first { $0.level == level.configLevel }
    }
}

extension RefLevel {
    /// The fold's level for this model level.
    var configLevel: ConfigLevel {
        switch self {
        case .defaults: return .default
        case .global: return .global
        case .agent: return .agent
        case .project: return .project
        case .projectAgent: return .projectAgent
        case .run: return .run
        }
    }

    /// The model level of a fold level.
    init(_ level: ConfigLevel) {
        switch level {
        case .default: self = .defaults
        case .global: self = .global
        case .agent: self = .agent
        case .project: self = .project
        case .projectAgent: self = .projectAgent
        case .run: self = .run
        case .policyDefault, .policy:
            preconditionFailure("the reference model has no policy levels")
        }
    }

    /// The file name the level's marks point into.
    var file: String { "/levels/\(self).yaml" }
}

/// A seeded generator of random, valid level files over all six levels and every
/// key class of the key table: profiles, scalars, replaced lists, maps, the union lists, allow
/// rules
/// with repeated ids and the disable list.
enum RandomLevels {
    /// The memory the built-in defaults are computed for (16 GB).
    static let physicalMemory: UInt64 = 16 << 30

    /// The built-in defaults, made once.
    static let builtInTree = BuiltInDefaults.tree(physicalMemory: physicalMemory)
    static let builtInModel = mapOf(RefConvert.value(builtInTree))

    static let ruleIDs = ["github", "npm", "pypi", "openai-status", "agent-model", "docs"]
    static let hosts = [
        "github.com", "registry.npmjs.org", "pypi.org", "status.openai.com", "docs.example.com",
    ]
    static let denyHosts = [
        "evil.example.com", "*.tracker.example", "ads.example.net", "bad.example.org",
    ]
    static let cidrs = ["10.0.0.0/8", "192.168.1.0/24", "172.16.0.0/12", "fd00::/8"]
    static let blockedAddresses = ["203.0.113.7", "198.51.100.0/24", "2001:db8::/32", "192.0.2.1"]
    static let countries = ["KP", "IR", "RU", "CU"]
    static let ports = ["3000", "8080:80", "5173", "9000:9000"]
    static let protectedPatterns = [".env*", "*.pem", "secrets/**", "deploy/**", "Makefile"]
    static let excludePatterns =
        ["*.key", "private/**", "dumps/*.sql"] + BuiltInLists.excludes.prefix(2).map(\.pattern)
    static let vmLocalNames = ["node_modules", ".venv", "target", "build", ".gradle"]
    static let envNames = ["GOFLAGS", "NODE_ENV", "LANG", "TZ"]
    static let args = ["--verbose", "--model", "fast", "--no-color"]

    /// Keys outside `run` that a level may hold: Global-only sections and `image`.
    static let extraKeys: [(path: String, level: RefLevel)] = [
        ("app.terminalApp", .global), ("images.maxAgeDays", .global), ("vm.warm.linux", .global),
        ("advanced.logLevel", .global), ("storage.keepRunsDays", .global),
        ("image.disk", .project), ("image.rosetta", .project), ("image.packages.apt", .project),
        ("image.env", .project),
    ]

    /// Makes a scenario. With `forbidden`, some levels also write a key the key table forbids
    /// at that level, so the scenario is no longer a valid set of files.
    static func make(seed: UInt64, forbidden: Bool = false) -> RandomScenario {
        var rng = SeededGenerator(seed: seed)
        var model: [RefLevelInput] = []
        var inputs: [LevelInput] = []
        var forbiddenWrites: [(level: RefLevel, path: String)] = []

        // The defaults level: mostly the real built-in tree, sometimes a random one, sometimes
        // none at all.
        let defaultsRoll = Double.random(in: 0..<1, using: &rng)
        if defaultsRoll < 0.4 {
            model.append(RefLevelInput(level: .defaults, tree: builtInModel))
            inputs.append(LevelInput(level: .default, tree: builtInTree))
        } else if defaultsRoll < 0.9 {
            let tree = randomTree(for: .defaults, rng: &rng)
            model.append(RefLevelInput(level: .defaults, tree: tree))
            inputs.append(
                LevelInput(
                    level: .default,
                    tree: RefConvert.node(.map(tree), file: RefLevel.defaults.file, rng: &rng)))
        }

        for level in RefLevel.allCases where level != .defaults && rng.chance(0.8) {
            var tree = randomTree(for: level, rng: &rng)
            if forbidden, rng.chance(0.5) {
                let candidates = RefKeyTable.run.filter { !$0.allowed(at: level) }
                if !candidates.isEmpty {
                    let key = rng.pick(candidates)
                    insert(&tree, key.path, randomValue(for: key.path, rng: &rng))
                    forbiddenWrites.append((level, key.path))
                }
            }
            model.append(RefLevelInput(level: level, tree: tree))
            inputs.append(
                LevelInput(
                    level: level.configLevel,
                    tree: RefConvert.node(.map(tree), file: level.file, rng: &rng)))
        }

        var own: Set<String> = []
        if rng.chance(0.5) { own.insert("agent-model") }
        if rng.chance(0.3) { own.insert("github") }

        // The fold takes levels in any order (the precedence rules fix the order, not the caller).
        inputs.shuffle(using: &rng)
        return RandomScenario(
            seed: seed, model: model, inputs: inputs, agentOwnRuleIDs: own,
            forbidden: forbiddenWrites)
    }

    /// A random tree for `level`: each key the level may set, with some probability.
    static func randomTree(for level: RefLevel, rng: inout SeededGenerator) -> [String: RefValue] {
        var tree: [String: RefValue] = [:]
        for key in RefKeyTable.run where key.allowed(at: level) && rng.chance(0.35) {
            insert(&tree, key.path, randomValue(for: key.path, rng: &rng))
        }
        for extra in extraKeys where (level == .defaults || extra.level == level) && rng.chance(0.3)
        {
            insert(&tree, extra.path, randomValue(for: extra.path, rng: &rng))
        }
        return tree
    }

    /// A random valid value for the key at `path` (the "Values" column of the key table).
    static func randomValue(for path: String, rng: inout SeededGenerator) -> RefValue {
        func strings(_ pool: [String], max: Int) -> RefValue {
            .list(rng.some(pool, max: max).map { .string($0) })
        }
        switch path {
        case "run.profile":
            return .string(rng.pick(["strict", "open-network", "direct", "full-access"]))
        case "run.filesystem.mode": return .string(rng.pick(["isolated", "direct"]))
        case "run.filesystem.vmLocal": return strings(vmLocalNames, max: 3)
        case "run.guest.user": return .string(rng.pick(["agent", "root"]))
        case "run.network.mode": return .string(rng.pick(["allowlist", "open"]))
        case "run.network.allow":
            var ids = Array(
                ruleIDs.shuffled(using: &rng).prefix(Int.random(in: 0...3, using: &rng)))
            ids.sort()
            return .list(
                ids.map { id in
                    .map([
                        "id": .string(id), "host": .string(rng.pick(hosts)),
                        "port": .int(rng.pick([443, 80, 8443])),
                    ])
                })
        case "run.network.disable": return strings(ruleIDs, max: 2)
        case "run.network.deny": return strings(denyHosts, max: 3)
        case "run.network.tlsPassthrough": return strings(denyHosts, max: 2)
        case "run.network.allowPrivate": return strings(cidrs, max: 2)
        case "run.network.blockAddresses": return strings(blockedAddresses, max: 3)
        case "run.network.blockCountries": return strings(countries, max: 2)
        case "run.ports": return strings(ports, max: 3)
        case "run.network.registry.cooldownDays": return .int(Int.random(in: 0...30, using: &rng))
        case "run.changes.apply": return .string(rng.pick(["manual", "automatic"]))
        case "run.changes.review": return .string("run-end")
        case "run.changes.protected": return strings(protectedPatterns, max: 3)
        case "run.changes.limits":
            var limits: [String: RefValue] = [:]
            if rng.chance(0.5) { limits["maxFiles"] = .int(Int.random(in: 1...500, using: &rng)) }
            if rng.chance(0.5) {
                limits["maxBytes"] = .string("\(Int.random(in: 1...64, using: &rng)) MB")
            }
            if rng.chance(0.5) {
                limits["maxDeletions"] = .int(Int.random(in: 0...100, using: &rng))
            }
            if limits.isEmpty || rng.chance(0.5) {
                limits["maxDeletionPercent"] = .int(Int.random(in: 1...100, using: &rng))
            }
            return .map(limits)
        case "run.vm.profile": return .string(rng.pick(["standard", "large"]))
        case "run.maxMinutes": return .int(Int.random(in: 1...1440, using: &rng))
        case "run.maxModelCalls": return .int(Int.random(in: 1...1000, using: &rng))
        case "run.agent.modelGateway.ceiling":
            return .int(Int.random(in: 1...100_000, using: &rng))
        case "run.agent.modelGateway.address":
            return .string("https://models-\(Int.random(in: 1...9, using: &rng)).example.com/v")
        case "run.vm.cpus": return .int(Int.random(in: 1...16, using: &rng))
        case "run.vm.memory": return .string("\(Int.random(in: 2...32, using: &rng))GB")
        case "run.env", "image.env":
            var env: [String: RefValue] = [:]
            for name in rng.some(envNames, max: 3) {
                env[name] = .string("v\(Int.random(in: 0...9, using: &rng))")
            }
            if env.isEmpty { env[rng.pick(envNames)] = .string("v0") }
            return .map(env)
        case "run.agent.args": return strings(args, max: 3)
        case "run.security.exclude": return strings(excludePatterns, max: 3)
        case "run.image.version": return .int(Int.random(in: 1...5, using: &rng))
        case "app.terminalApp": return .string(rng.pick(["terminal", "iterm2"]))
        case "images.maxAgeDays", "storage.keepRunsDays":
            return .int(Int.random(in: 0...60, using: &rng))
        case "vm.warm.linux": return .int(Int.random(in: 0...2, using: &rng))
        case "advanced.logLevel": return .string(rng.pick(["info", "debug"]))
        case "image.disk": return .string("\(rng.pick([50, 100, 200]))GB")
        case "image.packages.apt":
            return strings(["git", "jq", "redis-tools", "postgresql-client-16"], max: 3)
        default:
            // Every remaining key of the table is a Boolean.
            return .bool(rng.chance(0.5))
        }
    }

    /// Writes `value` at the dotted `path` of `tree`, creating mappings on the way.
    static func insert(_ tree: inout [String: RefValue], _ path: String, _ value: RefValue) {
        let parts = path.split(separator: ".").map(String.init)
        func go(_ map: [String: RefValue], _ i: Int) -> [String: RefValue] {
            var map = map
            if i == parts.count - 1 {
                map[parts[i]] = value
            } else {
                var child: [String: RefValue] = [:]
                if case .map(let existing)? = map[parts[i]] { child = existing }
                map[parts[i]] = .map(go(child, i + 1))
            }
            return map
        }
        tree = go(tree, 0)
    }

    private static func mapOf(_ value: RefValue) -> [String: RefValue] {
        if case .map(let m) = value { return m }
        return [:]
    }
}

/// Conversion between the model's values and the fold's nodes.
enum RefConvert {
    /// A model value from a node, marks dropped.
    static func value(_ node: ConfigNode) -> RefValue {
        switch node.value {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .float(let d): return .string("\(d)")
        case .string(let s): return .string(s)
        case .sequence(let items): return .list(items.map(value))
        case .mapping(let entries):
            return .map(
                Dictionary(
                    entries.map { ($0.key, value($0.value)) }, uniquingKeysWith: { a, _ in a }))
        }
    }

    /// A node from a model value. Every node gets its own line of `file`; mapping entries come
    /// in a random order, so a test also covers key order inside a level.
    static func node(_ value: RefValue, file: String, rng: inout SeededGenerator) -> ConfigNode {
        var line = 0
        func build(_ value: RefValue, depth: Int) -> ConfigNode {
            line += 1
            let mark = SourceMark(file: file, line: line, column: depth * 2 + 1)
            switch value {
            case .null: return ConfigNode(.null, mark: mark)
            case .bool(let b): return ConfigNode(.bool(b), mark: mark)
            case .int(let i): return ConfigNode(.int(i), mark: mark)
            case .string(let s): return ConfigNode(.string(s), mark: mark)
            case .list(let items):
                return ConfigNode(.sequence(items.map { build($0, depth: depth + 1) }), mark: mark)
            case .map(let entries):
                let keys = entries.keys.sorted().shuffled(using: &rng)
                let built = keys.map { key -> ConfigNode.Entry in
                    let keyMark = SourceMark(file: file, line: line + 1, column: depth * 2 + 1)
                    let child = build(entries[key] ?? .null, depth: depth + 1)
                    return ConfigNode.Entry(key: key, keyMark: keyMark, value: child)
                }
                return ConfigNode(.mapping(built), mark: mark)
            }
        }
        return build(value, depth: 0)
    }
}
