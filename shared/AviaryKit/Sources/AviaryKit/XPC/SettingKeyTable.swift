import Foundation

// One table of the setting keys (roadmap decision R2): a key is one `RunSettingKey` case and
// one row here. The Settings tab and the CLI both read their titles, groups, units and help
// text from it, so neither describes a key again by hand.

/// The groups of the Settings tab. The app's `RunSettingGroup` maps from these.
public enum RunSettingGroupName: String, Sendable, Equatable, CaseIterable {
    case agent = "Agent"
    case virtualMachine = "Virtual machine"
    case network = "Network"
    case firewall = "Firewall"
    case ports = "Ports"
    case folders = "Folders"
    case image = "Image"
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
    public let kind: RunSettingKind
    /// "", "%" or "tokens".
    public let unit: String
    /// A short phrase for help text: the range or the choices, and the default when a constant
    /// of AviaryKit holds it. Empty for a key the user cannot set.
    public let accepts: String

    public init(
        title: String, group: RunSettingGroupName, kind: RunSettingKind, unit: String = "",
        accepts: String
    ) {
        self.title = title
        self.group = group
        self.kind = kind
        self.unit = unit
        self.accepts = accepts
    }
}

extension RunSettingKey {
    /// The row of this key. One exhaustive switch: a new case does not compile without a row.
    public var info: RunSettingInfo {
        typealias L = ProjectSettingLimits
        func words(_ values: [String]) -> String { values.joined(separator: ", ") }
        switch self {
        case .agentModel:
            return RunSettingInfo(
                title: "Model", group: .agent, kind: .text, accepts: "a model name")
        case .agentEffort:
            return RunSettingInfo(
                title: "Effort", group: .agent, kind: .choice, accepts: "an effort level")
        case .agentPermissions:
            return RunSettingInfo(
                title: "Permissions", group: .agent, kind: .choice, accepts: "")
        case .vmProfile:
            return RunSettingInfo(
                title: "Profile", group: .virtualMachine, kind: .choice, accepts: "a profile name")
        case .vmCpus:
            return RunSettingInfo(
                title: "CPUs", group: .virtualMachine, kind: .integer, accepts: "a number")
        case .vmMemory:
            return RunSettingInfo(
                title: "Memory", group: .virtualMachine, kind: .text, accepts: "a size")
        case .networkMode:
            return RunSettingInfo(
                title: "Mode", group: .network, kind: .choice,
                accepts: "Allow list, or Open, with a block list")
        case .networkAllow:
            return RunSettingInfo(
                title: "Allowed hosts", group: .network, kind: .list, accepts: "")
        case .networkDeny:
            return RunSettingInfo(
                title: "Blocked domains", group: .firewall, kind: .list,
                accepts: "blocked domains")
        case .networkBlockAddresses:
            return RunSettingInfo(
                title: "Blocked addresses", group: .firewall, kind: .list,
                accepts: "blocked addresses and CIDR ranges, at most \(L.maxBlockAddresses)")
        case .networkBlockCountries:
            return RunSettingInfo(
                title: "Blocked countries", group: .firewall, kind: .list,
                accepts: "ISO 3166 two-letter codes, at most \(L.maxBlockCountries)")
        case .networkTLSPassthrough:
            return RunSettingInfo(
                title: "Bypass hosts", group: .firewall, kind: .list, accepts: "bypass hosts")
        case .ports:
            return RunSettingInfo(
                title: "Ports", group: .ports, kind: .list,
                accepts: "guestPort or macPort:guestPort, Mac port "
                    + "\(PortForwardState.lowestMacPort) or above, at most \(L.maxPorts)")
        case .filesystemMode:
            return RunSettingInfo(
                title: "Folder access", group: .folders, kind: .choice, accepts: "")
        case .filesystemVolumes:
            return RunSettingInfo(
                title: "Further folders", group: .folders, kind: .list,
                accepts: "folders, at most \(L.maxVolumes)")
        case .filesystemSyncFromMac:
            return RunSettingInfo(
                title: "Sync from the Mac", group: .folders, kind: .choice,
                accepts: "true or false")
        case .image:
            return RunSettingInfo(title: "Image", group: .image, kind: .text, accepts: "")
        case .agentMcpAllow:
            return RunSettingInfo(
                title: "MCP servers", group: .agent, kind: .list,
                accepts: "MCP server names of the project's .mcp.json, at most \(L.maxMcpServers)")
        case .agentSignIn:
            return RunSettingInfo(
                title: "Sign-in", group: .agent, kind: .choice,
                accepts: "a sign-in way of the agent, see `aviary sign-in`")
        case .agentHookSet:
            return RunSettingInfo(
                title: "Hook set", group: .agent, kind: .text,
                accepts: "none, or a hook set of the agent's definition")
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
    /// Keys an older file may still hold (next version plan, A7). The reader skips each one with
    /// the notice "<key> is no longer used and was ignored." and a run never fails on one.
    public static let retiredKeys: [String] = [
        "run.context.size", "run.context.warnAt", "run.context.actAt", "run.context.atAct",
        "auto.context", "auto.memory", "auto.model", "auto.provider",
    ]
}

/// Global setting keys that are not a row of a run's Settings tab (level G only).
public enum GlobalSettingKey {
    /// The size limit of the Mac's container image cache, av-registry (next version plan,
    /// stage K, task K3), in GiB. Oldest last-used content goes first past it.
    public static let containerCacheLimitGiB = "images.containerCacheLimitGiB"
    /// The default of `containerCacheLimitGiB`.
    public static let defaultContainerCacheLimitGiB = 20
}

extension RunSettingKey {
    /// How the Settings tab and the CLI name a value of `run.network.mode` (next version plan,
    /// D2). The stored values do not change. Nil for a value that has no such name.
    public static func networkModeLabel(_ value: String) -> String? {
        switch value {
        case "allowlist": "Allow list"
        case "open": "Open, with a block list"
        default: nil
        }
    }
}
