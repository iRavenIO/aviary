import AviaryConfig
import AviaryKit
import AviaryStorage
import Foundation

/// A value of an earlier run that a restarted run must keep: the key's path in
/// the effective configuration and the value.
public struct KeptRunPin: Sendable, Equatable {
    public var path: [String]
    public var value: RecordJSON
    /// False for a value the person gave for the run alone, which goes back to the Run level.
    /// True for one that only holds back a file that was opened since.
    public var isLimit: Bool

    public init(path: [String], value: RecordJSON, isLimit: Bool = false) {
        self.isLimit = isLimit
        self.path = path
        self.value = value
    }

    /// `tree` with every pin set at its path. A later pin of the same path wins.
    static func apply(_ pins: [KeptRunPin], to tree: ConfigNode?) -> ConfigNode? {
        let mark = SourceMark(file: "the kept run", line: 1, column: 1)
        var out = tree
        for pin in pins { out = set(pin.path[...], node(pin.value, mark), in: out, mark) }
        return out
    }

    private static func set(
        _ path: ArraySlice<String>, _ value: ConfigNode, in tree: ConfigNode?, _ mark: SourceMark
    ) -> ConfigNode {
        guard let key = path.first else { return value }
        var entries: [ConfigNode.Entry] = []
        if case .mapping(let old)? = tree?.value { entries = old }
        let index = entries.firstIndex { $0.key == key }
        let child = set(path.dropFirst(), value, in: index.map { entries[$0].value }, mark)
        let entry = ConfigNode.Entry(key: key, keyMark: mark, value: child)
        if let index { entries[index] = entry } else { entries.append(entry) }
        return ConfigNode(.mapping(entries), mark: tree?.mark ?? mark)
    }

    private static func node(_ value: RecordJSON, _ mark: SourceMark) -> ConfigNode {
        switch value {
        case .null: ConfigNode(.null, mark: mark)
        case .bool(let flag): ConfigNode(.bool(flag), mark: mark)
        case .int(let number): ConfigNode(.int(Int(number)), mark: mark)
        case .double(let number): ConfigNode(.float(number), mark: mark)
        case .string(let text): ConfigNode(.string(text), mark: mark)
        case .array(let items): ConfigNode(.sequence(items.map { node($0, mark) }), mark: mark)
        case .object(let members):
            ConfigNode(
                .mapping(
                    members.sorted { $0.key < $1.key }.map {
                        ConfigNode.Entry(key: $0.key, keyMark: mark, value: node($0.value, mark))
                    }), mark: mark)
        }
    }
}

/// Compares the configuration a kept run had with the one it would come back with. For each key that differs, the stricter value holds. A key this file does not know,
/// or two values with no order, cannot be decided, and the run does not come back.
public enum KeptRunLimits {
    struct Outcome: Equatable {
        /// The old values that must hold, because the new ones are more open.
        var pins: [KeptRunPin] = []
        /// The keys that cannot be decided.
        var undecided: [String] = []
        var holds: Bool { pins.isEmpty && undecided.isEmpty }
    }

    /// How two values of a key compare.
    private enum Order {
        /// Says nothing about what the run may reach.
        case free
        /// A switch; the value given is the more open one.
        case open(Bool)
        /// Words from the strictest to the most open.
        case rank([String])
        /// The network mode: see `modeChains`.
        case mode
        /// A list of what is allowed.
        case allowed
        /// A list of what is allowed; no list at all allows everything.
        case allowedOrAll
        /// The network rules, which only `run.network.disable` takes away.
        case rules
        /// A list of what is refused.
        case refused
        case atLeast, atMost
        case none
    }

    /// The parts of the configuration that say what a run may do.
    private static let sections = ["run", "mcp", "features", "access", "security"]

    private static func order(_ path: [String]) -> Order {
        if path.first == "features" { return .open(true) }
        if path.first == "mcp", path.count == 4, path[1] == "servers" {
            return path[3] == "hosts" ? .allowed : path[3] == "way" ? .rank(["off"]) : .none
        }
        if path.starts(with: ["run", "vm"]) || path.starts(with: ["run", "image"]) {
            return .free
        }
        switch path.joined(separator: ".") {
        case "run.keepRunning", "run.restart", "run.maxMinutes", "run.maxModelCalls", "run.profile",
            "run.agent.modelGateway.ceiling",
            "run.agent.model", "run.agent.effort", "run.agent.fold", "run.agent.subagents",
            "run.context.sift",
            "run.changes.review", "run.changes.openReviewWindow", "access.answerTimeoutSeconds":
            return .free
        case "run.filesystem.syncFromMac", "run.network.quic",
            "run.network.registry.installScripts", "run.agent.skipPermissions",
            "run.agent.importSettings":
            return .open(true)
        case "run.filesystem.direct.snapshot", "run.network.recordBodies",
            "run.changes.protectedDefaults", "security.terminalFilter", "security.canaries",
            "security.pauseOnCanary":
            return .open(false)
        case "run.filesystem.mode": return .rank(["isolated", "direct"])
        case "run.network.mode": return .mode
        case "run.changes.apply": return .rank(["manual", "automatic"])
        case "run.network.allow": return .rules
        case "run.network.tlsPassthrough", "run.network.allowPrivate", "run.filesystem.volumes",
            "run.ports", "access.kinds", "access.answers":
            return .allowed
        case "run.agent.mcp.allow": return .allowedOrAll
        case "run.network.deny", "run.network.disable", "run.network.blockAddresses",
            "run.network.blockCountries", "run.changes.protected", "run.security.exclude",
            "run.filesystem.vmLocal":
            return .refused
        case "run.network.registry.cooldownDays": return .atLeast
        case "run.changes.limits.maxFiles", "run.changes.limits.maxDeletions",
            "run.changes.limits.maxDeletionPercent":
            return .atMost
        default: return .none
        }
    }

    /// The member of `runs.stats` that holds the rules the person added to the run, while it lived
    /// or after it ended.
    public static let rulesMember = "nextStartRules"

    public static func personRules(_ stats: RecordJSON?) -> [RecordJSON] {
        guard case .object(let members)? = stats, case .array(let rules)? = members[rulesMember]
        else { return [] }
        return rules
    }

    /// The member of `runs.stats` that holds the network mode the person chose after the run ended.
    public static let networkMember = "nextStartNetworkMode"

    /// That mode, as `run.network.mode` writes it.
    static func personNetworkMode(_ stats: RecordJSON?) -> RecordJSON? {
        guard case .object(let members)? = stats, let mode = members[networkMember],
            case .string = mode
        else { return nil }
        return mode
    }

    private static let networkPath = ["run", "network", "mode"]

    /// The chains of the network modes, from the strictest to the most open, as the key table has
    /// them. `agent-mcp` shares none with `allowlist` and `open`: it alone opens
    /// ports of the Mac. Without a table no two modes have an order.
    private static let modeChains: [[JSONValue]] = {
        let key = ConfigKeyTable.keys(for: .project).first {
            $0.path == networkPath.joined(separator: ".")
        }
        guard case .chains(let chains)? = key?.order else { return [] }
        return chains
    }()

    /// Whether the mode `now` is more open than `was`; nil for two modes that no chain holds both.
    private static func isMoreOpen(_ now: String, than was: String) -> Bool? {
        if now == was { return false }
        for chain in modeChains {
            if let old = chain.firstIndex(of: .string(was)),
                let new = chain.firstIndex(of: .string(now))
            {
                return new > old
            }
        }
        return nil
    }

    /// `run` with the stricter of the mode it started in and `last`, the one it was switched to
    /// while it lived. Nil when the two have no order and the person chose none after the end.
    static func holding(_ last: NetworkMode, on run: Run) -> Run? {
        guard let opened = isMoreOpen(last.rawValue, than: run.networkMode.rawValue) else {
            return personNetworkMode(run.stats) == nil ? nil : run
        }
        if opened || last == run.networkMode { return run }
        var out = run
        out.networkMode = last
        out.effectiveConfig = setting(
            networkPath[...], .string(last.rawValue), in: run.effectiveConfig)
        return out
    }

    /// The network mode of a resume by hand: `settings`, what the files give now, unless it is more
    /// open than `last`, the mode `run` had at its end, or has no order with it. A mode the person
    /// chose after the end is in the files, and counts.
    public static func resumeMode(
        settings: NetworkMode, last: NetworkMode, of run: Run
    ) -> NetworkMode {
        if personNetworkMode(run.stats) != nil { return settings }
        return isMoreOpen(settings.rawValue, than: last.rawValue) == false ? settings : last
    }

    private static func setting(
        _ path: ArraySlice<String>, _ value: RecordJSON, in config: RecordJSON?
    ) -> RecordJSON {
        guard let key = path.first else { return value }
        var members: [String: RecordJSON] = [:]
        if case .object(let old)? = config { members = old }
        members[key] = setting(path.dropFirst(), value, in: members[key])
        return .object(members)
    }

    /// Why a live run could never come back, so it can't be marked to keep running.
    public static func neverComesBack(_ run: Run) -> String? { RunStartFacts.neverComesBack(run) }

    /// The values the person gave for this run alone (a flag, the New Run sheet). They are in no
    /// file, so they are set again.
    static func personal(_ run: Run) -> [KeptRunPin] {
        guard case .object(let origins)? = run.configOrigins else { return [] }
        func isPersonal(_ key: String) -> Bool {
            guard case .object(let record)? = origins[key] else { return false }
            return record["level"] == .string("run")
        }
        return leaves(run.effectiveConfig).compactMap { path, value -> KeptRunPin? in
            // The start sets these two itself.
            if path == ["run", "keepRunning"] || path == ["run", "restart"] { return nil }
            // The person chose another one since, in the project file.
            if path == networkPath, personNetworkMode(run.stats) != nil { return nil }
            let key = path.joined(separator: ".")
            if case .array(let items) = value {
                let own = items.indices.filter { isPersonal("\(key)[\($0)]") }.map { items[$0] }
                if !own.isEmpty { return KeptRunPin(path: path, value: .array(own)) }
            }
            return isPersonal(key) ? KeptRunPin(path: path, value: value) : nil
        }.sorted { $0.path.joined(separator: ".") < $1.path.joined(separator: ".") }
    }

    /// The member of `runs.stats` that holds the live permission mode, and its value once the
    /// mode is not known any more.
    static let modeMember = "liveMode"
    static let unknownMode = "unknown"

    /// The pin that makes the new run ask for permission: the old run was switched away from
    /// Allow all while it lived, or its mode is not known any more. Nil when no report ever came
    /// (the mode is then the one it started with, which `compare` holds) or the last one said
    /// Allow all. A new run can start only with Allow all or asking, so Plan and Accept edits
    /// come back as asking.
    static func modePin(_ old: Run) -> KeptRunPin? {
        guard case .object(let stats)? = old.stats, let mode = stats[modeMember],
            mode != .string(AgentLiveMode.bypassPermissions.rawValue)
        else { return nil }
        return KeptRunPin(
            path: ["run", "agent", "skipPermissions"], value: .bool(false), isLimit: true)
    }

    /// Whether the run started with Allow all.
    static func startedSkipping(_ run: Run) -> Bool {
        leaves(run.effectiveConfig)[["run", "agent", "skipPermissions"]] == .bool(true)
    }

    static func compare(old: Run, new: FrozenRunConfig) -> Outcome {
        let before = leaves(old.effectiveConfig)
        let after = leaves(new.effectiveConfig)
        var defaults: Set<String> = []
        if case .object(let origins) = new.configOrigins {
            for (key, value) in origins {
                if case .object(let record) = value, record["level"] == .string("default") {
                    defaults.insert(key)
                }
            }
        }
        var out = Outcome()
        let person = personRules(old.stats)
        for path in Set(before.keys).union(after.keys).sorted(by: {
            $0.joined(separator: ".") < $1.joined(separator: ".")
        }) {
            let was = before[path]
            let now = after[path]
            if was == now { continue }
            let key = path.joined(separator: ".")
            // A key a newer Aviary added, with its built-in value: nobody opened anything.
            if was == nil, defaults.contains(key) { continue }
            // The network mode the person chose after the run ended is theirs too.
            if path == networkPath, now != nil, now == personNetworkMode(old.stats) { continue }
            var held = was
            if path == ["run", "network", "disable"], case .array(let ids)? = was {
                // The run before held a rule back that the person has added since: it is theirs now.
                let added = personIDs(person, in: after[["run", "network", "allow"]])
                held = .array(ids.filter { !added.contains($0) })
            }
            judge(path, key, held, now, person: person, into: &out)
        }
        return out
    }

    /// The ids of the person's own rules that the new allow list holds exactly as they wrote them.
    private static func personIDs(_ person: [RecordJSON], in allow: RecordJSON?) -> [RecordJSON] {
        guard case .array(let rules)? = allow else { return [] }
        return rules.filter(person.contains).compactMap {
            guard case .object(let members) = $0 else { return nil }
            return members["id"]
        }
    }

    private static func judge(
        _ path: [String], _ key: String, _ was: RecordJSON?, _ now: RecordJSON?,
        person: [RecordJSON], into out: inout Outcome
    ) {
        func hold(_ value: RecordJSON) {
            out.pins.append(KeptRunPin(path: path, value: value, isLimit: true))
        }
        func list(_ value: RecordJSON?) -> [RecordJSON] {
            if case .array(let items)? = value { return items }
            return []
        }
        func isList(_ value: RecordJSON?) -> Bool {
            if case .array? = value { return true }
            return value == nil
        }
        switch order(path) {
        case .free: return
        case .open(let open):
            if now == .bool(!open) { return }
            if was == .bool(!open) { return hold(.bool(!open)) }
        case .rank(let words):
            func index(_ value: RecordJSON?) -> Int? {
                guard case .string(let word)? = value else { return nil }
                return words.firstIndex(of: word)
            }
            // The way of an MCP server: no entry is `off`.
            if words == ["off"] {
                if now == nil || index(now) == 0 { return }
                if was == nil || index(was) == 0 { return hold(.string("off")) }
            } else if let old = index(was), let new = index(now) {
                if new > old, let was { hold(was) }
                return
            }
        case .mode:
            if case .string(let old)? = was, case .string(let new)? = now,
                let opens = isMoreOpen(new, than: old)
            {
                if opens { hold(.string(old)) }
                return
            }
        case .allowed where isList(was) && isList(now):
            let old = list(was)
            let both = list(now).filter(old.contains)
            if both.count != list(now).count { hold(.array(both)) }
            return
        case .allowedOrAll where isList(was) && isList(now):
            guard let was else { return }
            guard now != nil else { return hold(was) }
            let old = list(was)
            let both = list(now).filter(old.contains)
            if both.count != list(now).count { hold(.array(both)) }
            return
        case .rules where isList(was) && isList(now):
            let old = list(was)
            var ids: [RecordJSON] = []
            // A rule the person added to the run, as they wrote it, is theirs.
            for rule in list(now) where !old.contains(rule) && !person.contains(rule) {
                guard case .object(let members) = rule, let id = members["id"], id != .null else {
                    out.undecided.append(key)
                    return
                }
                ids.append(id)
            }
            if !ids.isEmpty {
                out.pins.append(
                    KeptRunPin(
                        path: ["run", "network", "disable"], value: .array(ids), isLimit: true))
            }
            return
        case .refused where isList(was) && isList(now):
            let new = list(now)
            let lost = list(was).filter { !new.contains($0) }
            if !lost.isEmpty { hold(.array(new + lost)) }
            return
        case .atLeast:
            if case .int(let old)? = was, case .int(let new)? = now {
                if new < old { hold(.int(old)) }
                return
            }
        case .atMost:
            if case .int(let old)? = was, case .int(let new)? = now {
                if new > old { hold(.int(old)) }
                return
            }
        case .allowed, .allowedOrAll, .rules, .refused, .none: break
        }
        out.undecided.append(key)
    }

    /// Every value of the compared sections by its path. A list is one value.
    private static func leaves(_ config: RecordJSON?) -> [[String]: RecordJSON] {
        guard case .object(let root)? = config else { return [:] }
        var out: [[String]: RecordJSON] = [:]
        func walk(_ value: RecordJSON, _ path: [String]) {
            if case .object(let members) = value {
                for (key, member) in members { walk(member, path + [key]) }
            } else {
                out[path] = value
            }
        }
        for section in sections { if let value = root[section] { walk(value, [section]) } }
        return out
    }

    /// The facts that are columns of the run, checked once more on what the run would really
    /// use, whatever the comparison above said. Nil when none is more open.
    static func columnProblem(old: Run, new: FrozenRunConfig) -> String? {
        // Two modes with no order count as more open.
        if isMoreOpen(new.networkMode.rawValue, than: old.networkMode.rawValue) != false,
            personNetworkMode(old.stats) != .string(new.networkMode.rawValue)
        {
            return "run.network.mode"
        }
        if old.filesystemMode != .direct, new.filesystemMode == .direct {
            return "run.filesystem.mode"
        }
        if old.guestUser != new.guestUser { return "run.guest.user" }
        if new.changeApply == .automatic, old.changeApply != .automatic {
            return "run.changes.apply"
        }
        return nil
    }
}
