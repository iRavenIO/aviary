import Foundation

// One table of the setting keys (roadmap decision R2): a key is one `RunSettingKey` case and
// one row here. The Settings tab and the CLI both read their titles, groups, units and help
// text from it, so neither describes a key again by hand.

/// The groups of the Settings tab. The app's `RunSettingGroup` maps from these.
public enum RunSettingGroupName: String, Sendable, Equatable, CaseIterable {
    case agent = "Agent"
    case context = "Context"
    case virtualMachine = "Virtual machine"
    case network = "Network"
    case firewall = "Firewall"
    case ports = "Ports"
    case folders = "Folders"
    case image = "Image"
    case app = "App"
    case changes = "Changes"
    case security = "Security"
    case storage = "Storage"
    case images = "Images"
    case integrations = "Integrations"
    case features = "Features"
    case access = "Access"
    case log = "Log"
    case advanced = "Advanced"
}

/// The shape of a key's value.
public enum RunSettingKind: String, Sendable, Equatable, CaseIterable {
    case choice
    case integer
    case text
    case list
}

/// What is only description of a key.
public struct RunSettingInfo: Sendable, Equatable {
    /// The title of the row in the Settings tab.
    public let title: String
    public let group: RunSettingGroupName
    /// One line saying what the key does and its effect.
    public let help: String
    public let kind: RunSettingKind
    /// "", "%" or "tokens".
    public let unit: String
    /// A short phrase for help text: the range or the choices, and the default when a constant
    /// of AviaryKit holds it. Empty for a key the user cannot set.
    public let accepts: String

    public init(
        title: String, group: RunSettingGroupName, help: String = "", kind: RunSettingKind,
        unit: String = "", accepts: String
    ) {
        self.title = title
        self.group = group
        self.help = help
        self.kind = kind
        self.unit = unit
        self.accepts = accepts
    }
}

extension RunSettingKey {
    /// The row of this key. Title, group and help come from the schema; the kind,
    /// unit and accepted values stay in code.
    public var info: RunSettingInfo {
        let schema = Self.schemaRows[rawValue]
        let shape = self.shape
        return RunSettingInfo(
            title: schema?.title ?? rawValue,
            group: schema?.group.flatMap(RunSettingGroupName.init(rawValue:)) ?? .advanced,
            help: schema?.help ?? "", kind: shape.kind, unit: shape.unit, accepts: shape.accepts)
    }

    /// The generated rows by key path; a path in several kinds has the same words in each.
    private static let schemaRows: [String: ConfigKeyInfo] = Dictionary(
        ConfigKind.allCases.flatMap { ConfigKeyTable.keys(for: $0) }.map { ($0.path, $0) },
        uniquingKeysWith: { first, _ in first })

    /// What is not description: the kind, unit and accepted values. One exhaustive switch: a new
    /// case does not compile without a row.
    private struct Shape {
        let kind: RunSettingKind
        let unit: String
        let accepts: String
        init(kind: RunSettingKind, unit: String = "", accepts: String) {
            self.kind = kind
            self.unit = unit
            self.accepts = accepts
        }
    }

    private var shape: Shape {
        typealias L = ProjectSettingLimits
        func words(_ values: [String]) -> String { values.joined(separator: ", ") }
        switch self {
        case .agentModel:
            return Shape(kind: .text, accepts: "a model name")
        case .agentEffort:
            return Shape(kind: .choice, accepts: "an effort level")
        case .agentPermissions:
            return Shape(kind: .choice, accepts: "")
        case .vmProfile:
            return Shape(kind: .choice, accepts: "a profile name")
        case .vmCpus:
            return Shape(kind: .integer, accepts: "a number")
        case .vmMemory:
            return Shape(kind: .text, accepts: "a size")
        case .networkMode:
            return Shape(
                kind: .choice,
                accepts: "Allow list, or Open, with a block list")
        case .networkAllow:
            return Shape(kind: .list, accepts: "")
        case .networkDeny:
            return Shape(
                kind: .list,
                accepts: "blocked domains")
        case .networkBlockAddresses:
            return Shape(
                kind: .list,
                accepts: "blocked addresses and CIDR ranges, at most \(L.maxBlockAddresses)")
        case .networkBlockCountries:
            return Shape(
                kind: .list,
                accepts: "ISO 3166 two-letter codes, at most \(L.maxBlockCountries)")
        case .networkTLSPassthrough:
            return Shape(kind: .list, accepts: "bypass hosts")
        case .ports:
            return Shape(
                kind: .list,
                accepts: "guestPort or macPort:guestPort, Mac port "
                    + "\(PortForwardState.lowestMacPort) or above, at most \(L.maxPorts)")
        case .filesystemMode:
            return Shape(kind: .choice, accepts: "")
        case .filesystemVolumes:
            return Shape(
                kind: .list,
                accepts: "folders, at most \(L.maxVolumes)")
        case .filesystemSyncFromMac:
            return Shape(
                kind: .choice,
                accepts: "true or false")
        case .image:
            return Shape(kind: .text, accepts: "")
        case .agentMcpAllow:
            return Shape(
                kind: .list,
                accepts: "MCP server names of the project's .mcp.json, at most \(L.maxMcpServers)")
        case .agentSignIn:
            return Shape(
                kind: .choice,
                accepts: "a sign-in way of the agent, see `aviary sign-in`")
        case .agentHookSet:
            return Shape(
                kind: .text,
                accepts: "none, or a hook set of the agent's definition")
        case .agentSubagents:
            return Shape(kind: .choice, accepts: "true or false")
        case .agentFold:
            return Shape(kind: .choice, accepts: "off, rules or model")
        case .contextSift:
            return Shape(kind: .choice, accepts: "off, cap or smart")
        case .keepRunning:
            return Shape(kind: .choice, accepts: "true or false")
        case .restart:
            return Shape(
                kind: .choice, accepts: RestartRule.allCases.map(\.rawValue).joined(separator: ", ")
            )
        }
    }

    /// The keys that `setProjectSetting` saves, each with what it accepts, as one list for help
    /// text. A key whose `accepts` is empty is left out.
    public static func helpList() -> String {
        savable.compactMap { key -> String? in
            let accepts = key.info.accepts
            return accepts.isEmpty ? nil : "\(key.rawValue) (\(accepts))"
        }.joined(separator: ", ")
    }
}

extension RunSettingKey {
    /// Keys an older file may still hold. The reader skips each one with
    /// the notice "<key> is no longer used and was ignored." and a run never fails on one.
    public static let retiredKeys: [String] = [
        "run.context.size", "run.context.warnAt", "run.context.actAt", "run.context.atAct",
        "auto.context", "auto.memory", "auto.model", "auto.provider",
    ]
}

/// Global setting keys that are not a row of a run's Settings tab (level G only).
public enum GlobalSettingKey {
    /// The size limit of the Mac's container image cache, av-registry, in GiB. Oldest last-used content goes first past it.
    public static let containerCacheLimitGiB = "images.containerCacheLimitGiB"
    /// The default of `containerCacheLimitGiB`.
    public static let defaultContainerCacheLimitGiB = 20
}

extension RunSettingKey {
    /// How the Settings tab and the CLI name a value of `run.network.mode`. The stored values do not change. Nil for a value that has no such name.
    public static func networkModeLabel(_ value: String) -> String? {
        switch value {
        case "allowlist": "Allow list"
        case "open": "Open, with a block list"
        default: nil
        }
    }
}
