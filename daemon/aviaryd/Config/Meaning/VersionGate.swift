import AviaryKit
import Foundation

/// The first version's scope, enforced on configuration (ADR 0006, amendments B13 and E).
///
/// The schemas keep every key of the specification, so the data model does not assume one
/// agent, one guest system or one guest user (ADR 0006, consequences). What the first version
/// does not do is refused here instead, by value, from one table: `VersionGate.rules`. Each row
/// names the kinds of file it applies to, a key path pattern, the values it refuses, the
/// deferred feature, what to use instead and its source, so the table can be read line by line
/// against ADR 0006.
///
/// The reading of the rows (ruling Q3, reading (a)):
///
/// - A value that asks for a deferred feature is refused with "not available in this version".
/// - A value that leaves the deferred feature off is accepted: `vm.warm.linux: 0`,
///   `security.canaries: false`, an empty `run.network.tlsPassthrough`. Such a key has no effect
///   in this version; showing it as not applicable is the fold's work, not this gate's.
/// - A section that exists only for a deferred feature is refused when it holds anything.
/// - `agents.<id>.run` in a Project file is refused whatever it holds (amendment B13 drops that
///   level).
///
/// Once a node is refused, nothing below it is reported, so `agents.codex.run` with
/// `filesystem.mode: direct` inside gives one finding, not two.
///
/// Run it after the schema pass: it assumes the types are right and ignores values of another
/// type, which the schema pass reports.
public enum VersionGate {
    /// The words every row's message carries.
    public static let notAvailable = "not available in this version"

    /// The configuration kinds of spec 13.2, as the `kind` key spells them.
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case global = "Global"
        case project = "Project"
        case agent = "Agent"
        case baseImage = "BaseImage"
    }

    /// A scalar value a row compares with.
    public enum Scalar: Sendable, Hashable, CustomStringConvertible, ExpressibleByStringLiteral,
        ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral
    {
        case string(String)
        case bool(Bool)
        case int(Int)

        public init(stringLiteral value: String) { self = .string(value) }
        public init(booleanLiteral value: Bool) { self = .bool(value) }
        public init(integerLiteral value: Int) { self = .int(value) }

        /// The value as a message shows it: strings in double quotes, as in spec 13.7.
        public var description: String {
            switch self {
            case .string(let s): return "\"\(s)\""
            case .bool(let b): return b ? "true" : "false"
            case .int(let i): return String(i)
            }
        }

        /// The scalar of `node`. A number whose fraction is zero (`1.0`) reads as its integer,
        /// as the schema pass reads it.
        init?(_ node: ConfigNode) {
            switch node.value {
            case .string(let s): self = .string(s)
            case .bool(let b): self = .bool(b)
            default:
                guard let i = node.wholeNumber else { return nil }
                self = .int(i)
            }
        }
    }

    /// Which written values a row refuses.
    public enum Condition: Sendable, Hashable {
        /// Any value at all.
        case present
        /// A sequence or mapping with at least one item, or any scalar.
        case nonEmpty
        /// This exact value.
        case equals(Scalar)
        /// Any value of the same type other than this one.
        case notEquals(Scalar)
        /// An integer above this one.
        case greaterThan(Int)

        func refuses(_ node: ConfigNode) -> Bool {
            switch self {
            case .present:
                return true
            case .nonEmpty:
                switch node.value {
                case .null: return false
                case .sequence(let items): return !items.isEmpty
                case .mapping(let entries): return !entries.isEmpty
                default: return true
                }
            case .equals(let wanted):
                return Scalar(node) == wanted
            case .notEquals(let allowed):
                guard let written = Scalar(node) else { return false }
                switch (written, allowed) {
                case (.string, .string), (.bool, .bool), (.int, .int): return written != allowed
                default: return false
                }
            case .greaterThan(let limit):
                guard let written = node.wholeNumber else { return false }
                return written > limit
            }
        }

        /// True when the message names the written value.
        var namesValue: Bool {
            switch self {
            case .present, .nonEmpty: return false
            case .equals, .notEquals, .greaterThan: return true
            }
        }
    }

    /// One refused item.
    public struct Rule: Sendable {
        /// A stable name; the fixture of the row is `tests/fixtures/config/version-gate/refused/<id>.json`.
        public let id: String
        /// The kinds of file the row applies to.
        public let kinds: Set<Kind>
        /// The key path pattern, such as `run.network.allow[*].protocol`. See `GateKeyPattern`.
        public let path: String
        /// The values refused.
        public let condition: Condition
        /// The deferred feature, shown in brackets after "not available in this version".
        public let feature: String
        /// The fix, shown as the hint.
        public let instead: String
        /// Where the deferral is decided: the ADR 0006 row or amendment, and the spec section.
        public let source: String

        let pattern: GateKeyPattern
    }

    private static let all = Set(Kind.allCases)
    private static let global: Set<Kind> = [.global]
    private static let project: Set<Kind> = [.project]
    private static let both: Set<Kind> = [.global, .project]

    private static func row(
        _ id: String, _ kinds: Set<Kind>, _ path: String, _ condition: Condition,
        feature: String, instead: String, source: String
    ) -> Rule {
        Rule(
            id: id, kinds: kinds, path: path, condition: condition, feature: feature,
            instead: instead, source: source, pattern: GateKeyPattern(path))
    }

    // swift-format-ignore
    /// The table. One row per refused key path and value.
    public static let rules: [Rule] = [
        // Configuration kinds
        row("kind-agent", all, "kind", .equals("Agent"),
            feature: "Agent configuration files",
            instead: "put the run settings in the Global or the Project file",
            source: "ADR 0006 Agents and Configuration; spec 13.2"),
        row("kind-baseimage", all, "kind", .equals("BaseImage"),
            feature: "custom base images",
            instead: "use image.packages, image.steps and image.verify in the Project file",
            source: "ADR 0006 Images; spec 13.2, 8.3"),
        row("project-agent-run", project, "agents.<id>.run", .present,
            feature: "the Project level for one agent",
            instead: "move these keys to the run section of this file",
            source: "amendment B13; spec 13.3"),

        // Agents
        row("agent-enabled", global, "agents.<id other than claude-code>.enabled", .equals(true),
            feature: "agents other than Claude Code",
            instead: "set enabled: false, or remove the entry",
            source: "ADR 0006 Agents; spec 5.16, 12.4 to 12.6"),
        row("import-settings", both, "run.agent.importSettings", .equals(true),
            feature: "import of host settings",
            instead: "set false, or remove it",
            source: "ADR 0006 Agents; spec 12.1"),

        // Guest system
        row("image-os-macos", project, "image.os", .equals("macos"),
            feature: "the macOS guest",
            instead: "use linux",
            source: "ADR 0006 Guest system; spec 8.10"),
        row("packages-brew", project, "image.packages.brew", .nonEmpty,
            feature: "brew packages, which need the macOS guest",
            instead: "use image.packages.apt",
            source: "ADR 0006 Guest system; spec 8.4"),
        row("warm-macos", global, "vm.warm.macos", .greaterThan(0),
            feature: "the macOS guest and warm VMs",
            instead: "set 0, or remove it",
            source: "ADR 0006 Guest system and Images; spec 8.9"),
        row("warm-linux", global, "vm.warm.linux", .greaterThan(0),
            feature: "warm VMs",
            instead: "set 0, or remove it",
            source: "ADR 0006 Images; spec 8.9"),

        // Guest user
        row("guest-user", both, "run.guest.user", .notEquals("agent"),
            feature: "root and declared users",
            instead: "use agent",
            source: "ADR 0006 Guest user; spec 7.6"),
        row("image-users", project, "image.users", .nonEmpty,
            feature: "declared users",
            instead: "remove it; runs use the agent user",
            source: "ADR 0006 Guest user and Images; spec 8.4"),

        // Filesystem
        row("filesystem-direct", both, "run.filesystem.mode", .equals("direct"),
            feature: "Direct mount",
            instead: "use isolated",
            source: "ADR 0006 Filesystem; spec 9.12"),
        row("filesystem-direct-section", both, "run.filesystem.direct", .nonEmpty,
            feature: "Direct mount",
            instead: "remove run.filesystem.direct",
            source: "ADR 0006 Filesystem; spec 9.12"),

        // Profiles
        row("profile-direct", both, "run.profile", .equals("direct"),
            feature: "the direct profile, which needs Direct mount",
            instead: "use strict or open-network",
            source: "ADR 0006 consequences; spec 7.3"),
        row("profile-full-access", both, "run.profile", .equals("full-access"),
            feature: "the full-access profile, which needs Direct mount and root",
            instead: "use strict or open-network",
            source: "ADR 0006 consequences; spec 7.3"),

        // Change handling
        row("apply-automatic", both, "run.changes.apply", .equals("automatic"),
            feature: "automatic apply",
            instead: "use manual",
            source: "ADR 0006 Change handling; spec 9.9"),
        row("apply-limits", both, "run.changes.limits", .nonEmpty,
            feature: "the limits of automatic apply",
            instead: "remove run.changes.limits",
            source: "ADR 0006 Change handling; spec 9.9"),
        row("review-turn-end", both, "run.changes.review", .equals("turn-end"),
            feature: "review at turn end",
            instead: "use run-end",
            source: "spec 13.4, OD-2"),

        // Network
        row("rule-tcp", both, "run.network.allow[*].protocol", .equals("tcp"),
            feature: "tcp rules",
            instead: "use protocol: http, or remove the rule",
            source: "ADR 0006 Network; spec 10.4"),
        row("build-rule-tcp", project, "image.build.network.allow[*].protocol", .equals("tcp"),
            feature: "tcp rules",
            instead: "use protocol: http, or remove the rule",
            source: "ADR 0006 Network; spec 10.4"),
        // run.network.tlsPassthrough (the bypass list) is accepted since amendment C43, ruling
        // M7 of M5 wave 13; its fixture moved to accepted/tls-passthrough.json.
        row("quic", both, "run.network.quic", .equals(true),
            feature: "QUIC; it is blocked and recorded",
            instead: "set false, or remove it",
            source: "ADR 0006 Network; spec 10.5"),

        // Context and advice (amendment C45). The keys stay in the schema; these values wait
        // for stage 2 (compact, pause), stage 4 and the amendment of apply (apply,
        // local-model) of docs/plans/context-plan.md.
        row("context-compact", both, "run.context.atAct", .equals("compact"),
            feature: "compact at the act mark is not built yet",
            instead: "use notify, or remove it",
            source: "amendment C45; not in spec 13.4"),
        row("context-pause", both, "run.context.atAct", .equals("pause"),
            feature: "pause at the act mark is not built yet",
            instead: "use notify, or remove it",
            source: "amendment C45; not in spec 13.4"),
        row("auto-context-apply", both, "auto.context", .equals("apply"),
            feature: "applying advice on the context is not built yet",
            instead: "use suggest or off, or remove it",
            source: "amendment C45; not in spec 13.4"),
        row("auto-memory-apply", both, "auto.memory", .equals("apply"),
            feature: "applying advice on memory is not built yet",
            instead: "use suggest or off, or remove it",
            source: "amendment C45; not in spec 13.4"),
        row("auto-model-apply", both, "auto.model", .equals("apply"),
            feature: "applying advice on the model is not built yet",
            instead: "use suggest or off, or remove it",
            source: "amendment C45; not in spec 13.4"),
        row("auto-provider-local-model", both, "auto.provider", .equals("local-model"),
            feature: "advice from the local model is not built yet",
            instead: "use rules, or remove it",
            source: "amendment C45; not in spec 13.4"),

        // Supply chain
        row("registry-cooldown", both, "run.network.registry.cooldownDays", .greaterThan(0),
            feature: "the package cooldown",
            instead: "remove it",
            source: "ADR 0006 Supply chain; spec 10.9"),
        // Spec is silent on what `installScripts: false` does without the registry guard. Read:
        // it asks for enforced ignore-scripts, which is deferred, so it is refused; `true` is
        // what the first version does anyway and is accepted.
        row("registry-install-scripts", both, "run.network.registry.installScripts", .equals(false),
            feature: "blocking install scripts",
            instead: "remove it; install scripts are not blocked in this version",
            source: "ADR 0006 Supply chain; spec 10.9"),

        // Record
        row("canaries", global, "security.canaries", .equals(true),
            feature: "canary files",
            instead: "set false, or remove it",
            source: "ADR 0006 Record; spec 7.8"),
        row("pause-on-canary", global, "security.pauseOnCanary", .equals(true),
            feature: "monitor pause rules",
            instead: "set false, or remove it",
            source: "ADR 0006 Record; spec 7.10"),

        // Images
        row("image-base", project, "image.base", .notEquals("ubuntu-24.04"),
            feature: "custom base images",
            instead: "use ubuntu-24.04, or remove it",
            source: "ADR 0006 Images; spec 8.3"),
        row("image-runtimes", project, "image.runtimes", .nonEmpty,
            feature: "the typed image section runtimes",
            instead: "install runtimes in image.steps",
            source: "ADR 0006 Images; spec 8.4"),
        row("image-tools", project, "image.tools", .nonEmpty,
            feature: "the typed image section tools",
            instead: "download and install tools in image.steps",
            source: "ADR 0006 Images; spec 8.4"),
        row("image-env", project, "image.env", .nonEmpty,
            feature: "the typed image section env",
            instead: "use run.env, or write /etc/environment in image.steps",
            source: "ADR 0006 Images; spec 8.4"),
        row("image-files", project, "image.files", .nonEmpty,
            feature: "the typed image section files",
            instead: "remove it",
            source: "ADR 0006 Images; spec 8.4"),
        row("concurrent-builds", global, "images.concurrentBuilds", .greaterThan(1),
            feature: "concurrent builds",
            instead: "use 1",
            source: "ADR 0006 Images; spec 8.4"),
    ]

    /// One refused node: the row and where it is.
    struct Finding: Sendable {
        let rule: Rule
        let path: KeyPath
        let located: ConfigNode.Located
    }

    /// The diagnostics of `root`, the root node of one file, in file order. Empty when the file
    /// asks for nothing deferred, or when its `kind` is missing or unknown (the schema pass
    /// reports that).
    public static func check(_ root: ConfigNode) -> [Diagnostic] {
        findings(root).map(diagnostic)
    }

    static func findings(_ root: ConfigNode) -> [Finding] {
        guard let kindText = root["kind"]?.string, let kind = Kind(rawValue: kindText) else {
            return []
        }
        let applicable = rules.filter { $0.kinds.contains(kind) }
        var found: [Finding] = []
        var refused: [KeyPath] = []
        root.walk { path, located in
            guard !path.isRoot else { return }
            if refused.contains(where: { $0.gateIsPrefix(of: path) }) { return }
            for rule in applicable
            where rule.pattern.matches(path) && rule.condition.refuses(located.node) {
                found.append(Finding(rule: rule, path: path, located: located))
                refused.append(path)
            }
        }
        return found
    }

    static func diagnostic(_ finding: Finding) -> Diagnostic {
        let rule = finding.rule
        let node = finding.located.node
        let mark: SourceMark
        let problem: String
        if rule.condition.namesValue, let value = Scalar(node) {
            mark = finding.located.valueMark
            problem = "\(value) is \(notAvailable) (\(rule.feature))"
        } else {
            mark = finding.located.keyMark ?? finding.located.valueMark
            problem = "\(notAvailable) (\(rule.feature))"
        }
        return Diagnostic(
            filePath: mark.file, line: mark.line, column: mark.column,
            keyPath: finding.path.description, problem: problem, hint: rule.instead)
    }
}

/// A key path pattern of the gate's tables, read from text.
///
/// Steps are separated by `.`. A step is a key, `<name>` for any key, or
/// `<name other than a, b>` for any key but those listed. `[*]` after a step is any index.
/// Example: `agents.<id other than claude-code>.enabled`, `run.network.allow[*].protocol`.
/// The patterns are fixed in code, so a pattern that does not read is a programming error.
struct GateKeyPattern: Sendable, Hashable {
    enum Step: Sendable, Hashable {
        case key(String)
        case anyKey(except: Set<String>)
        case anyIndex
    }

    let steps: [Step]

    init(_ text: String) {
        var steps: [Step] = []
        for segment in text.split(separator: ".", omittingEmptySubsequences: false) {
            var name = String(segment)
            var indexes = 0
            while name.hasSuffix("[*]") {
                name.removeLast(3)
                indexes += 1
            }
            precondition(!name.isEmpty, "empty step in pattern \(text)")
            if name.hasPrefix("<") && name.hasSuffix(">") {
                let inner = name.dropFirst().dropLast()
                let parts = inner.components(separatedBy: " other than ")
                precondition(parts.count <= 2, "bad placeholder in pattern \(text)")
                let except =
                    parts.count == 2
                    ? Set(parts[1].components(separatedBy: ", ").filter { !$0.isEmpty }) : []
                steps.append(.anyKey(except: except))
            } else {
                precondition(
                    !name.contains { "<>[]*\"\\".contains($0) }, "bad key in pattern \(text)")
                steps.append(.key(name))
            }
            steps.append(contentsOf: Array(repeating: .anyIndex, count: indexes))
        }
        self.steps = steps
    }

    func matches(_ path: KeyPath) -> Bool {
        guard path.components.count == steps.count else { return false }
        for (step, component) in zip(steps, path.components) {
            switch (step, component) {
            case (.key(let wanted), .key(let name)) where wanted == name: continue
            case (.anyKey(let except), .key(let name)) where !except.contains(name): continue
            case (.anyIndex, .index): continue
            default: return false
            }
        }
        return true
    }
}

extension KeyPath {
    /// True when `other` starts with every step of this path. A path is a prefix of itself.
    fileprivate func gateIsPrefix(of other: KeyPath) -> Bool {
        other.components.count >= components.count
            && Array(other.components.prefix(components.count)) == components
    }
}
