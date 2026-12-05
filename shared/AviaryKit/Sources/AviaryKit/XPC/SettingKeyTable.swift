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
    case advice = "Advice"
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
                title: "Mode", group: .network, kind: .choice, accepts: "a network mode")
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
        case .image:
            return RunSettingInfo(title: "Image", group: .image, kind: .text, accepts: "")
        case .contextSize:
            return RunSettingInfo(
                title: "Context size", group: .agent, kind: .text, unit: "tokens",
                accepts: "\(L.contextSizeAuto), or \(L.contextSizeRange.lowerBound) to "
                    + "\(L.contextSizeRange.upperBound) tokens")
        case .contextWarnAt:
            return RunSettingInfo(
                title: "Warn at", group: .agent, kind: .integer, unit: "%",
                accepts:
                    "\(L.contextWarnAtRange.lowerBound) to \(L.contextWarnAtRange.upperBound), "
                    + "default \(L.contextWarnAtDefault)")
        case .contextActAt:
            return RunSettingInfo(
                title: "Act at", group: .agent, kind: .integer, unit: "%",
                accepts: "\(L.contextActAtRange.lowerBound) to \(L.contextActAtRange.upperBound) "
                    + "and above warnAt, default \(L.contextActAtDefault)")
        case .contextAtAct:
            return RunSettingInfo(
                title: "At the act mark", group: .agent, kind: .choice,
                accepts: words(L.contextAtActValues))
        case .autoContext:
            return RunSettingInfo(
                title: "Advice on context", group: .advice, kind: .choice,
                accepts: words(L.autoLevelValues)
                    + ". apply: Aviary sets the context size of a new run from the last "
                    + "completed run and shows it, with undo")
        case .autoMemory:
            return RunSettingInfo(
                title: "Advice on memory", group: .advice, kind: .choice,
                accepts: words(L.autoLevelValues))
        case .autoModel:
            return RunSettingInfo(
                title: "Advice on the model", group: .advice, kind: .choice,
                accepts: words(L.autoLevelValues))
        case .autoProvider:
            return RunSettingInfo(
                title: "Advice from", group: .advice, kind: .choice,
                accepts: words(L.autoProviderValues)
                    + ". local-model: the model on this Mac orders the suggestions; it never "
                    + "changes a run")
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
