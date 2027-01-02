import AviaryChanges
import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Foundation

// The outside parts of the run coordinator. The coordinator talks to each
// of them through one of these protocols, so a test can replace every one with a fake. The
// live conformances are in `LiveRunParts.swift`.

// MARK: Configuration

/// The configuration of one run, frozen when the run starts. The
/// coordinator keeps this value and never asks the resolver again, so a change to a project
/// file during the run changes nothing.
public struct FrozenRunConfig: Sendable, Equatable {
    /// The security profile name, for the `runs.profile` column.
    public var profile: String
    public var filesystemMode: FilesystemMode
    public var guestUser: GuestUser
    public var networkMode: NetworkMode
    /// The number of `run.network.allow` rules, for the banner.
    public var allowRuleCount: Int
    public var changeApply: ChangeApplyMode
    public var cpus: Int
    public var memoryBytes: UInt64
    /// `run.env`.
    public var environment: [String: String]
    /// `run.agent.args`: arguments the configuration adds before the user's own.
    public var agentArguments: [String]
    /// `run.agent.skipPermissions`: the run adds the agent's `skipPermissionsArgs`.
    public var skipPermissions: Bool
    /// `run.agent.model` and `run.agent.effort` as the file holds them. They are
    /// checked again against the agent's definition at launch; a value that fails is not passed.
    public var agentModel: String?
    public var agentEffort: String?
    /// `run.agent.mcp.allow` as resolved: the MCP server names the run keeps.
    /// Nil: not set, Aviary adds nothing. Empty: no MCP server at all.
    public var mcpAllow: [String]?
    /// `mcp.servers.<name>.way` as resolved: the way of each Mac MCP server.
    /// A server not named here is `off`.
    public var mcpWays: [String: McpWay] = [:]
    /// `run.agent.signIn` as resolved: the id of the sign-in way the run
    /// uses. Nil: the daemon picks at the start.
    public var agentSignIn: String?
    /// `run.agent.modelGateway` as resolved; nil without an address.
    public var modelGateway: RunModelGateway?
    /// `run.agent.hookSet` as resolved: the name of the hook set to add,
    /// nil for `none` or not set. Not used yet.
    public var agentHookSet: String?
    /// `run.context.sift` as a file, a policy or the request set it. Nil when
    /// only the built-in default holds, so a hook set of `aviary-context` still means cap.
    public var contextSift: ConfigRun.Context.Sift?
    /// `run.agent.subagents`: the subagents and the work method.
    public var agentSubagents: Bool = true
    /// `run.agent.fold`: `off`, `rules` or `model`; the gateway folds turns by it.
    public var agentFold: String = "off"
    /// `agents.<id>.enabled` of the run's agent as resolved. A run of
    /// an agent that is not enabled is refused before a run exists.
    public var agentEnabled: Bool
    /// The project switch `failClosed`, read from the Project file. It is not a
    /// key of the precedence table, so it is not in `effectiveConfig`. True unless
    /// the project sets it to false.
    public var failClosed = true
    /// `run.filesystem.vmLocal`: the folder names that stay on the VM's disk.
    public var vmLocalNames: [String]
    /// `run.security.exclude`: extra patterns of files that never enter the workspace.
    public var exclude: [String]
    /// `run.filesystem.volumes`: further Mac folders, read-only in the VM.
    public var volumes: [String]
    /// `run.filesystem.syncFromMac`: files changed on the Mac reach the workspace of an isolated
    /// run.
    public var syncFromMac: Bool = true
    /// `image.rosetta`: the run's VM gets the Rosetta share and runs x86-64 programs.
    public var rosetta = false
    /// `run.keepRunning` and `run.restart`. Stored on the run.
    public var keepRunning = false
    public var restartRule: String?
    /// `run.maxMinutes`; nil when no file and no policy sets it.
    public var maxMinutes: Int?
    /// `run.maxModelCalls`; nil when no file and no policy sets it.
    public var maxModelCalls: Int?
    /// The image section, `images.maxAgeDays` and the run's pin, frozen with the rest.
    public var image: RunImageSettings
    /// The stored `effectiveConfig`, `configOrigins` and `configHash` columns.
    public var effectiveConfig: RecordJSON
    public var configOrigins: RecordJSON
    public var configHash: String
    /// `run.network` as resolved: the rules, `deny` and `allowPrivate` the run's gateway gets.
    public var network: ConfigRun.Network
    /// `run.ports` as parsed: the Mac port the daemon listens on and the guest port it reaches. Not part of the frozen hash beyond what `effectiveConfig` holds.
    public var ports: [PortForwardEntry]
    /// One sentence for each retired key the run's Global and Project files held; the run adds
    /// them to its warnings.
    public var notices: [String] = []
    /// The policy the run started with, or nil. A change to the living
    /// run is checked against it, not against the policy the daemon reads later.
    public var policy: ActivePolicy?

    /// The run's feature switches, read from its frozen effective configuration and the policy
    /// it started with. The only way run code reads `features.*`.
    public var features: FeatureSwitches {
        FeatureSwitches(effective: effectiveConfig, policy: policy?.document)
    }

    public init(
        profile: String = "strict", filesystemMode: FilesystemMode = .isolated,
        guestUser: GuestUser = .agent, networkMode: NetworkMode = .allowlist,
        allowRuleCount: Int = 0, changeApply: ChangeApplyMode = .manual, cpus: Int = 4,
        memoryBytes: UInt64 = 8 << 30, environment: [String: String] = [:],
        agentArguments: [String] = [], skipPermissions: Bool = false,
        vmLocalNames: [String] = CloneWalk.defaultVMLocalNames, exclude: [String] = [],
        image: RunImageSettings = RunImageSettings(),
        effectiveConfig: RecordJSON = .object([:]), configOrigins: RecordJSON = .object([:]),
        configHash: String = "", network: ConfigRun.Network = ConfigRun.Network(),
        agentModel: String? = nil, agentEffort: String? = nil, volumes: [String] = [],
        ports: [PortForwardEntry] = [], mcpAllow: [String]? = nil,
        agentSignIn: String? = nil, agentHookSet: String? = nil, agentEnabled: Bool = true,
        mcpWays: [String: McpWay] = [:], notices: [String] = []
    ) {
        self.notices = notices
        self.mcpWays = mcpWays
        self.agentEnabled = agentEnabled
        self.mcpAllow = mcpAllow
        self.agentSignIn = agentSignIn
        self.agentHookSet = agentHookSet
        self.ports = ports
        self.volumes = volumes
        self.agentModel = agentModel
        self.agentEffort = agentEffort
        self.network = network
        self.profile = profile
        self.filesystemMode = filesystemMode
        self.guestUser = guestUser
        self.networkMode = networkMode
        self.allowRuleCount = allowRuleCount
        self.changeApply = changeApply
        self.cpus = cpus
        self.memoryBytes = memoryBytes
        self.environment = environment
        self.agentArguments = agentArguments
        self.skipPermissions = skipPermissions
        self.vmLocalNames = vmLocalNames
        self.exclude = exclude
        self.image = image
        self.effectiveConfig = effectiveConfig
        self.configOrigins = configOrigins
        self.configHash = configHash
    }
}

/// What the image choice needs from the configuration, taken once when the run starts.
public struct RunImageSettings: Sendable, Equatable {
    /// The project's image section with defaults applied, or nil when it has none.
    public var image: EffectiveImage?
    public var maxAgeDays: Int
    /// The version the run asks for ("the run's pin"), when it asks for one.
    public var pinnedVersion: Int?
    /// `images.autoRebuild`: when false, an out of date base is used as it is. A
    /// missing base is built either way.
    public var autoRebuild: Bool
    /// The golden image tag the run asks for, when it asks
    /// for one. It wins over the pin and the stored choice.
    public var imageTag: String?

    public init(
        image: EffectiveImage? = nil, maxAgeDays: Int = ImageSettings.defaultMaxAgeDays,
        pinnedVersion: Int? = nil, autoRebuild: Bool = ImageSettings.defaultAutoRebuild,
        imageTag: String? = nil
    ) {
        self.image = image
        self.maxAgeDays = maxAgeDays
        self.pinnedVersion = pinnedVersion
        self.autoRebuild = autoRebuild
        self.imageTag = imageTag
    }
}

/// Resolves the effective configuration with the run-level overrides of the request
/// and freezes it. Throws `configInvalid` with the file, line and message.
public protocol RunConfigResolving: Sendable {
    func resolve(
        _ request: StartRunRequest, projectFolder: String
    ) async throws(AviaryError) -> FrozenRunConfig
    /// As `resolve`, with `pins` set above the files, or above the request's own values for the
    /// person's. A policy still wins over them.
    func resolve(
        _ request: StartRunRequest, projectFolder: String, pins: [KeptRunPin]
    ) async throws(AviaryError) -> FrozenRunConfig
}

extension RunConfigResolving {
    /// A resolver that cannot hold a value refuses, so a kept run never starts more open.
    public func resolve(
        _ request: StartRunRequest, projectFolder: String, pins: [KeptRunPin]
    ) async throws(AviaryError) -> FrozenRunConfig {
        guard pins.isEmpty else {
            throw AviaryError(.invalidState, message: "The run's own settings cannot be held.")
        }
        return try await resolve(request, projectFolder: projectFolder)
    }
}

/// Finds or creates the project of a folder. `ProjectCreation` conforms.
public protocol RunProjectResolving: Sendable {
    func project(forFolder startingFolder: String) async throws(AviaryError) -> ProjectRecord
}

/// What the agent's definition says about how to start it.
public struct RunAgentLaunch: Sendable, Equatable {
    /// The name shown in the banner, for example `Claude Code`.
    public var displayName: String
    /// The program and the arguments its definition gives.
    public var argv: [String]
    /// The arguments that switch off the agent's own permission prompts; the run adds them when
    /// `run.agent.skipPermissions` is true.
    public var skipPermissionsArgs: [String]
    /// Variables the definition sets for the agent.
    public var environment: [String: String]
    /// The definition's `persist` entries: the `~/...` paths kept between
    /// runs. Empty for an agent that keeps nothing.
    public var persist: [String]
    /// The definition's `credentials`: how the agent reads the placeholder of each slot.
    public var credentials: [RunAgentCredential]
    /// The definition's own network rules, which every run of the agent gets.
    public var rules: [GatewayRule]
    /// The definition's `launch.resumeArgs`, with `{session}` still in place.
    public var resumeArgs: [String]?
    /// The definition's `launch.continueArgs`.
    public var continueArgs: [String]?
    /// How the agent takes a model and an effort level.
    public var modelOptions: AgentModelOptions
    /// The definition's `context` block; nil when it has none.
    public var context: AgentDefinition.Context?
    /// The definition's `sessions`: the agent's session files; nil when it does not say.
    public var sessions: AgentSessionPattern?
    /// The definition's `launch.promptArgs`, with `{prompt}` still in place.
    /// Nil when the agent takes no task text this way.
    public var promptArgs: [String]?
    /// The definition's `guidePath`; nil when the agent gets no guide.
    public var guidePath: String?
    /// The definition's `launch.headless`; nil when the agent takes no task
    /// with nobody there.
    public var headless: AgentDefinition.Launch.Headless?
    /// The definition's `files`: where Aviary's files for the run go.
    public var files: AgentDefinition.Files
    /// The definition's `hooks`; nil when the agent takes none.
    public var hooks: AgentDefinition.Hooks?
    /// The definition's `home`: what the guest fills in or joins in the agent's home.
    public var home: [GuestAgentForm.HomeFile]
    /// The definition's `launch.environment`; the person's own variables win.
    public var defaultEnvironment: [String: String]
    /// The definition's `decoder`; nil when it names none.
    public var decoder: String?
    /// The hosts of the definition's rules that no decoder reads (`AgentRules`).
    public var undecodedHosts: [String]

    public init(
        displayName: String, argv: [String], environment: [String: String] = [:],
        persist: [String] = [], credentials: [RunAgentCredential] = [],
        rules: [GatewayRule] = [], skipPermissionsArgs: [String] = [],
        resumeArgs: [String]? = nil, continueArgs: [String]? = nil,
        modelOptions: AgentModelOptions = .none, context: AgentDefinition.Context? = nil,
        sessions: AgentSessionPattern? = nil, promptArgs: [String]? = nil,
        guidePath: String? = nil, headless: AgentDefinition.Launch.Headless? = nil,
        files: AgentDefinition.Files = .none, hooks: AgentDefinition.Hooks? = nil,
        home: [GuestAgentForm.HomeFile] = [],
        defaultEnvironment: [String: String] = [:], decoder: String? = nil,
        undecodedHosts: [String] = []
    ) {
        self.files = files
        self.hooks = hooks
        self.home = home
        self.defaultEnvironment = defaultEnvironment
        self.decoder = decoder
        self.undecodedHosts = undecodedHosts
        self.headless = headless
        self.guidePath = guidePath
        self.promptArgs = promptArgs
        self.sessions = sessions
        self.context = context
        self.modelOptions = modelOptions
        self.resumeArgs = resumeArgs
        self.continueArgs = continueArgs
        self.skipPermissionsArgs = skipPermissionsArgs
        self.credentials = credentials
        self.rules = rules
        self.displayName = displayName
        self.argv = argv
        self.environment = environment
        self.persist = persist
    }
}

extension RunAgentLaunch {
    /// The arguments that pass `prompt`: the definition's `promptArgs` with the
    /// text as the last element, right after `--`, through `AgentDefinition.Launch`'s own check.
    /// Nil when the definition names no `promptArgs` or the form or the text fails the check.
    public func promptArguments(_ prompt: RunPrompt) -> [String]? {
        guard let promptArgs else { return nil }
        return AgentDefinition.Launch(argv: [], promptArgs: promptArgs).promptArguments(prompt)
    }

    /// The arguments for `run.agent.model` and `run.agent.effort`, and one
    /// warning for each stored value that is not passed: a value that fails the check, an effort
    /// outside the definition's list, or a value for an agent whose definition takes none. The
    /// values were checked when they were saved; this check runs again so that a file edited by
    /// hand can never put an option or a second argument on the agent's command line.
    public func modelArguments(model: String?, effort: String?) -> (
        arguments: [String], warnings: [String]
    ) {
        var arguments: [String] = []
        var warnings: [String] = []
        if let model {
            if let added = modelOptions.modelArguments(model) {
                arguments += added
            } else {
                warnings.append(
                    modelOptions.takesModel
                        ? "The model in run.agent.model is not valid, so it is not passed to "
                            + "\(displayName)."
                        : "\(displayName) takes no model setting, so run.agent.model is not passed."
                )
            }
        }
        if let effort {
            if let added = modelOptions.effortArguments(effort) {
                arguments += added
            } else {
                warnings.append(
                    modelOptions.takesEffort
                        ? "The effort in run.agent.effort is not one of "
                            + modelOptions.effortLevels.joined(separator: ", ")
                            + ", so it is not passed to \(displayName)."
                        : "\(displayName) takes no effort setting, so run.agent.effort is not "
                            + "passed.")
            }
        }
        return (arguments, warnings)
    }
}

extension FrozenRunConfig {
    /// Records a value the policy filled in the run's effective configuration and
    /// its origins, like any other value, with the policy as its origin. The configuration hash
    /// stays the hash of the files' fold.
    mutating func recordPolicyFill(_ keys: [String], value: String, policy: ActivePolicy) {
        func set(_ node: RecordJSON, _ steps: ArraySlice<String>) -> RecordJSON {
            guard let step = steps.first else { return .string(value) }
            var members: [String: RecordJSON] = [:]
            if case .object(let existing) = node { members = existing }
            members[step] = set(members[step] ?? .object([:]), steps.dropFirst())
            return .object(members)
        }
        effectiveConfig = set(effectiveConfig, keys[...])
        var origins: [String: RecordJSON] = [:]
        if case .object(let existing) = configOrigins { origins = existing }
        origins[keys.joined(separator: ".")] = .object([
            "level": .string(ConfigLevel.policy.rawValue), "file": .string(policy.path),
            "line": .int(0), "column": .int(0), "overridden": .array([]),
            "filled": .string("the first allowed value of \(policy.document.label)"),
        ])
        configOrigins = .object(origins)
    }
}

extension RunAgentLaunch {
    /// A model or effort under `allow` that no level set (or whose value the fold refused and
    /// dropped) gets the first allowed value of what the agent offers, so the agent's own default
    /// outside `allow` is never used. A model or effort rule that shares no value with the agent's
    /// refuses the start. Each filled value is recorded in the run's effective configuration with
    /// the policy as its origin. No policy, no rule, or a value already set: nothing changes.
    ///
    /// The sign-in way is not filled here. The agent's ways are narrowed to the
    /// allowed ones, so with no way set the run takes the first allowed way that has a stored
    /// credential, then the first allowed way on the narrowed list. Refuses when no
    /// way is allowed.
    public mutating func applyPolicyFills(to config: inout FrozenRunConfig) throws(AviaryError) {
        guard let active = config.policy else { return }
        let policy = active.document
        if config.agentModel == nil, modelOptions.takesModel,
            let rule = policy.allowRule(for: PolicyDocument.modelPath)
        {
            guard
                let model = PolicyDocument.offeredModels(modelOptions.models, under: policy).first
            else {
                throw AviaryError(
                    .configInvalid,
                    message: "\(policy.label) allows no model that \(displayName) offers "
                        + "(\(rule.summary)), so the run cannot start. Ask the policy's "
                        + "administrator to allow one of: "
                        + modelOptions.models.joined(separator: ", ") + ".")
            }
            config.agentModel = model
            config.recordPolicyFill(["run", "agent", "model"], value: model, policy: active)
        }
        if config.agentEffort == nil, modelOptions.takesEffort,
            let rule = policy.allowRule(for: PolicyDocument.effortPath)
        {
            // A rule that shares no level with the agent refuses the start,
            // as for the model, instead of leaving the agent at its own default.
            guard
                let effort = PolicyDocument.offeredEfforts(
                    modelOptions.effortLevels, under: policy
                ).first
            else {
                throw AviaryError(
                    .configInvalid,
                    message: "\(policy.label) allows no effort level that \(displayName) offers "
                        + "(\(rule.summary)), so the run cannot start. Ask the policy's "
                        + "administrator to allow one of: "
                        + modelOptions.effortLevels.joined(separator: ", ") + ".")
            }
            config.agentEffort = effort
            config.recordPolicyFill(["run", "agent", "effort"], value: effort, policy: active)
        }
        let ids = RunSignIn.wayIds(credentials)
        if !ids.isEmpty, policy.allowRule(for: PolicyDocument.signInPath) != nil {
            let allowed = Set(PolicyDocument.offeredWays(ids, under: policy))
            guard !allowed.isEmpty else {
                throw AviaryError(
                    .configInvalid,
                    message: "\(policy.label) allows none of the sign-in ways of "
                        + "\(displayName): \(ids.joined(separator: ", ")).")
            }
            for index in credentials.indices {
                credentials[index].choices.removeAll { !allowed.contains($0.id) }
            }
        }
    }

    /// The policy's rule for the run flag arguments, which are no configuration level: while the
    /// policy governs the agent, each one must be listed under `allow: run.agent.args`. The
    /// arguments of the configuration levels are refused in the fold instead.
    public func policyRunArgumentRefusal(
        runArguments: [String], policy: PolicyDocument?
    ) -> AviaryError? {
        guard let policy else { return nil }
        let refused = policy.refusedRunArguments(runArguments)
        guard !refused.isEmpty else { return nil }
        // Only switch names are quoted: a value after a switch may be a secret.
        let names = refused.filter { $0.hasPrefix("-") }.map {
            String($0.split(separator: "=", maxSplits: 1).first ?? "")
        }
        let named = names.isEmpty ? "" : " Refused: " + names.joined(separator: ", ") + "."
        return AviaryError(
            .invalidState,
            message: "\(policy.label) governs how \(displayName) runs, so it allows only the "
                + "agent arguments it lists under allow: run.agent.args. \(refused.count) "
                + "argument(s) are not listed.\(named)")
    }

    /// What a run starts with for `run.agent.mcp.allow`.
    public struct McpStart: Sendable, Equatable {
        /// The definition's `mcpArgs` with the file's guest path in place of `{file}`. Empty
        /// when the list is not set or the agent has no `mcpArgs`.
        public var arguments: [String]
        /// The file for the agent's home. Nil when the list is not set or the agent has no
        /// `mcpArgs`.
        public var file: RunHomeFile?
        /// Plain notes: names left out, or an agent without an MCP server switch.
        public var notes: [String]
        /// The server names the file holds, sorted as written.
        public var kept: [String] = []

        public static let none = McpStart(arguments: [], file: nil, notes: [])
    }

    /// The MCP arguments and home file for `allow`. Not set (nil): nothing, as before the key
    /// existed. Set, also empty: the person's own arguments (`personArguments`) may not hold
    /// any switch of the definition's `mcpArgs`, in either form `--switch` or `--switch=value`,
    /// or the start is refused; then the project's `.mcp.json` in `projectRoot` is read and
    /// filtered (`McpConfig.render`). An agent without `mcpArgs` refuses the start.
    public func mcpStart(
        allow: [String]?, personArguments: [String], projectRoot: String
    ) throws(AviaryError) -> McpStart {
        guard let allow else { return .none }
        // The configuration refused these already; the daemon does not trust a value that did
        // not pass it.
        guard allow.count <= McpChecks.maxCount, allow.allSatisfy(McpChecks.isValidName) else {
            throw AviaryError(
                .configInvalid,
                message: "run.agent.mcp.allow must hold at most \(McpChecks.maxCount) names of 1 "
                    + "to \(McpChecks.maxNameBytes) ASCII letters, digits, '-' and '_'.")
        }
        // Fail closed. An agent that cannot be told its servers would load all of
        // them, so a list (also an empty one) refuses the start.
        guard let context, context.mcpArgs != nil else {
            throw AviaryError(
                .invalidState,
                message: "\(displayName) cannot limit its MCP servers; remove "
                    + "run.agent.mcp.allow.")
        }
        for argument in personArguments {
            for name in context.mcpSwitches
            where AgentDefinition.Context.holdsSwitch([argument], of: [name]) {
                throw AviaryError(
                    .invalidState,
                    message: "run.agent.mcp.allow is set, so the agent argument \(name) cannot "
                        + "be used: Aviary names the MCP servers to \(displayName) itself. "
                        + "Remove \(name) from the agent's arguments, or remove "
                        + "run.agent.mcp.allow.")
            }
        }
        guard let arguments = context.mcpArguments(file: McpConfig.guestPath) else {
            throw AviaryError(
                .internal,
                message: "The definition of \(displayName) has an mcpArgs entry that is not safe "
                    + "to pass, so the run was not started.")
        }
        let rendered = try McpConfig.render(allow: allow, projectRoot: projectRoot)
        return McpStart(
            arguments: arguments,
            file: RunHomeFile(
                path: McpConfig.homeRelativePath, mode: McpConfig.fileMode, data: rendered.data),
            notes: rendered.notes, kept: rendered.kept)
    }
}

public protocol RunAgentCatalog: Sendable {
    func launch(agentId: String) throws(AviaryError) -> RunAgentLaunch
    /// The JSON object of hook set `set` of agent `agentId`, from the app's resources.
    func hookSet(agentId: String, set: String) throws(AviaryError) -> Data
}

extension RunAgentCatalog {
    /// A catalog that reads no hook set refuses every one.
    public func hookSet(agentId: String, set: String) throws(AviaryError) -> Data {
        throw AviaryError(
            .notFound, message: "The hook set \(set) of agent \(agentId) is not there.")
    }
}

/// One `credentials` entry of an agent definition: the slot, and the variable that
/// carries its placeholder for each header form.
public struct RunAgentCredential: Sendable, Equatable {
    public struct Choice: Sendable, Equatable {
        /// The way's id from the definition, for example `api-key`.
        public var id: String
        /// The name shown to the person.
        public var title: String
        /// The variable the agent reads, for example `ANTHROPIC_API_KEY`.
        public var environment: String
        /// The header, lower case.
        public var header: String
        /// `<prefix>{secret}`.
        public var format: String
        public var setup: AgentDefinition.SignInSetup
        public var hint: String?
        /// Added after the launch `argv` when the run uses this way.
        public var launchArgs: [String]
        /// The sign-in file the VM gets; nil for a way that has none.
        public var signInFile: AgentDefinition.SignInFile?
        /// Set for a way that signs in at the model gateway and not at the provider.
        public var modelGateway: AgentDefinition.ModelGatewayWay?

        public init(
            id: String = "", title: String = "", environment: String, header: String,
            format: String, setup: AgentDefinition.SignInSetup = .paste, hint: String? = nil,
            launchArgs: [String] = [], signInFile: AgentDefinition.SignInFile? = nil,
            modelGateway: AgentDefinition.ModelGatewayWay? = nil
        ) {
            self.modelGateway = modelGateway
            self.signInFile = signInFile
            self.launchArgs = launchArgs
            self.id = id
            self.title = title
            self.environment = environment
            self.header = header.lowercased()
            self.format = format
            self.setup = setup
            self.hint = hint
        }

        init(_ choice: AgentDefinition.SignInChoice) {
            self.init(
                id: choice.id, title: choice.title, environment: choice.env,
                header: choice.header, format: choice.format, setup: choice.setup,
                hint: choice.hint, launchArgs: choice.launchArgs, signInFile: choice.signInFile,
                modelGateway: choice.modelGateway)
        }
    }

    public var slot: String
    /// The hosts the slot is for, from the definition.
    public var hosts: [String]
    public var choices: [Choice]

    public init(slot: String, hosts: [String] = [], choices: [Choice]) {
        self.slot = slot
        self.hosts = hosts
        self.choices = choices
    }

    /// What the definition's `credentials` block gives.
    public static func from(_ definition: AgentDefinition) -> [RunAgentCredential] {
        definition.credentials.map {
            RunAgentCredential(slot: $0.slot, hosts: $0.hosts, choices: $0.choices.map(Choice.init))
        }
    }

    /// The variable for a slot whose header and format are these, or nil.
    public func environment(header: String, format: String) -> String? {
        choices.first { $0.header == header.lowercased() && $0.format == format }?.environment
    }
}

// MARK: Network

/// The network rules an agent definition names in `rules`.
public enum AgentRules {
    /// The model API takes requests of up
    /// to 32 MB, so the agent's own rules allow that much.
    public static let modelRequestBytes: Int64 = 32 * 1024 * 1024

    // The rules of each rule id a definition may name are in the app's
    // `built-in-rules/rules.json` (`BuiltInRules`). The table names
    // providers, not agents. The request schema names one endpoint, so each endpoint has its
    // own rule: `anthropic-messages` brings `anthropic-count-tokens` and the two start-up
    // reads with it. Every rule is POST only, on port 443, with no WebSocket, a credential
    // slot and a request schema, except the reads.

    /// The decoder the gateway uses for each request schema that has one.
    public static let schemaDecoders = ModelSchemas.schemaDecoders

    /// The rules of the ids a definition names, in the order given. An id Aviary has no rule
    /// for is left out: `anthropic-account` is not built yet.
    public static func builtIn(_ ids: [String], from table: BuiltInRules) -> [GatewayRule] {
        var rules: [GatewayRule] = []
        for id in ids where !rules.contains(where: { $0.id == id }) {
            guard let rows = table.table[id] else { continue }
            rules.append(contentsOf: rows.filter { row in !rules.contains { $0.id == row.id } })
        }
        return rules
    }

    /// Nil when `decoder` (a definition's `decoder`) is the decoder each rule among `ids`
    /// names (`rules.json`), else the reason it is not. The gateway picks the
    /// decoder by schema, so a definition that names another one is a fault of the definition.
    public static func decoderProblem(
        decoder: String?, ruleIds ids: [String], from table: BuiltInRules
    ) -> String? {
        for rule in builtIn(ids, from: table) {
            guard let wanted = table.decoders[rule.id] else { continue }
            guard decoder == wanted else {
                return "the rule \(rule.id) needs the decoder \(wanted), but the definition names "
                    + (decoder ?? "none")
            }
        }
        return nil
    }

    /// Nil when every rule of the definition that sends a slot's credential with a body has the
    /// schema the slot names. A read without a body needs none.
    public static func slotSchemaProblem(
        slots: [AgentDefinition.SignInSlot], ruleIds ids: [String], from table: BuiltInRules
    ) -> String? {
        let rules = builtIn(ids, from: table)
        for slot in slots {
            guard let schema = slot.schema else { continue }
            for rule in rules where rule.credential == slot.slot && !isBodylessRead(rule) {
                guard let named = rule.schema, ModelSchemas.family(of: schema).contains(named)
                else {
                    return "the rule \(rule.id) sends the \(slot.slot) credential without the "
                        + "request schema \(schema) of that slot"
                }
            }
        }
        return nil
    }

    private static func isBodylessRead(_ rule: GatewayRule) -> Bool {
        rule.methods == ["GET"] && rule.maxRequestBytes == 0
    }

    /// The hosts that take requests with a body and that no decoder reads: their calls are
    /// recorded and shown as "not decoded".
    public static func undecodedHosts(ruleIds ids: [String], from table: BuiltInRules) -> [String] {
        let rules = builtIn(ids, from: table)
        let decoded = Set(rules.filter { table.decoders[$0.id] != nil }.map(\.host))
        return Set(rules.filter { !isBodylessRead($0) }.map(\.host)).subtracting(decoded).sorted()
    }

    static func notDecodedNote(_ hosts: [String]) -> String {
        "Calls to \(hosts.joined(separator: ", ")) are recorded, but not decoded: this agent's "
            + "model API is not decoded."
    }

    /// Refuses a definition whose `decoder` or slot schemas do not match its rules.
    public static func checkDecoder(
        _ definition: AgentDefinition, from table: BuiltInRules
    ) throws(AviaryError) {
        if let problem = decoderProblem(
            decoder: definition.decoder, ruleIds: definition.rules, from: table)
            ?? slotSchemaProblem(
                slots: definition.credentials, ruleIds: definition.rules, from: table)
        {
            throw AviaryError(
                .internal,
                message: "The agent definition \(definition.id) is not valid: \(problem).")
        }
    }

    /// The credential slots whose key may ride only on a rule with this request schema. Without the schema the OpenAI key would open the whole API of
    /// the key's project to the VM: stored files, vector stores, server-side tools.
    public static let credentialSchemas = ModelSchemas.credentialSchemas

    /// The three endpoints of the ChatGPT sign-in: the Responses call, and
    /// two reads Codex makes first: the model list and the account check of
    /// its workspace routing. The reads are GET only, no body, no request schema, so the
    /// gateway neither checks nor decodes them as a Responses request. They stay in code as
    /// the check of `credentialEndpoints`: a built-in rules file that changes
    /// them is refused.
    static let chatGPTEndpoints: [GatewayRule] = [
        GatewayRule(
            id: "openai-chatgpt", host: "chatgpt.com", port: 443, methods: ["POST"],
            paths: ["/backend-api/codex/responses"], credential: "openai-chatgpt",
            maxRequestBytes: modelRequestBytes, websocket: false, schema: "openai-chatgpt"),
        GatewayRule(
            id: "openai-chatgpt-models", host: "chatgpt.com", port: 443, methods: ["GET"],
            paths: ["/backend-api/codex/models"], credential: "openai-chatgpt",
            maxRequestBytes: 0, websocket: false, schema: nil),
        GatewayRule(
            id: "openai-chatgpt-accounts", host: "chatgpt.com", port: 443, methods: ["GET"],
            paths: ["/backend-api/wham/accounts/check"], credential: "openai-chatgpt",
            maxRequestBytes: 0, websocket: false, schema: nil),
    ]

    /// The credential slots whose secret is a person's session rather than an API key. A rule that names one must be exactly one of
    /// these endpoints: the ChatGPT token opens the person's chats, memory and account settings
    /// on any other path of chatgpt.com.
    public static let credentialEndpoints: [String: [GatewayRule]] = [
        "openai-chatgpt": chatGPTEndpoints
    ]

    /// Refuses a rule that would attach a slot without the schema or the endpoints of where the
    /// slot's secret goes. `agentCredentials` give each slot's hosts, so a
    /// slot of any name on such a host is held to the same floor. `where` names the rule.
    static func checkCredentialSchema(
        _ rule: GatewayRule, agentCredentials: [RunAgentCredential], where place: String
    ) throws(AviaryError) {
        guard let slot = rule.credential else { return }
        let hosts = agentCredentials.filter { $0.slot == slot }.flatMap(\.hosts)
        for floor in ModelSchemas.floors(slot: slot, hosts: hosts) {
            if let endpoints = credentialEndpoints[floor] {
                try checkCredentialEndpoint(rule, endpoints: endpoints, where: place)
            } else if let wanted = credentialSchemas[floor], rule.schema != wanted {
                throw AviaryError(
                    .configInvalid,
                    message: "\(place) puts the \(slot) credential on a rule without the request "
                        + "schema \(wanted). The \(slot) key may ride only on a rule with that "
                        + "schema. Remove the credential from the rule, or add schema: \(wanted).")
            }
        }
    }

    /// Refuses a rule that is not exactly one of `endpoints`: host, port, protocol, method,
    /// path and schema, with no WebSocket. Applies to the agent's
    /// rules, project and global rules, and a rule added live.
    static func checkCredentialEndpoint(
        _ rule: GatewayRule, endpoints: [GatewayRule], where place: String
    ) throws(AviaryError) {
        guard let slot = rule.credential else { return }
        let exact = endpoints.contains { wanted in
            rule.host.lowercased() == wanted.host && (rule.port ?? 443) == 443
                && rule.networkProtocol == wanted.networkProtocol
                && rule.methods.map { $0.uppercased() } == wanted.methods
                && rule.paths == wanted.paths && rule.schema == wanted.schema && !rule.websocket
        }
        guard !exact else { return }
        let named = endpoints.map { wanted in
            "\(wanted.methods.joined()) https://\(wanted.host)\(wanted.paths.joined())"
                + (wanted.schema.map { " with schema \($0)" } ?? " with no schema")
        }
        throw AviaryError(
            .configInvalid,
            message: "\(place) puts the \(slot) credential on a rule that is not exactly "
                + named.joined(separator: " or ") + ". That sign-in may ride only on those "
                + "endpoints. Remove the credential from the rule.")
    }

    /// The methods an opened rule names. A rule with no method takes only the default ones.
    static let everyMethod = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]

    /// The agent's own rules for `run.network.mode: open`.
    /// Open mode opens hosts, never the scope of a credential: a rule that names a
    /// credential is kept exactly as it is (host, method, path, body limit and schema), so the
    /// secret is put in only on a request that matches it. The gateway blocks any other request
    /// to that host in open mode, as outside the rule, and a placeholder
    /// sent where no credential rule matches.
    /// A rule with a schema and no credential is opened by itself and keeps its id: every
    /// method, every path, no request schema. Nothing is folded, so the open set and the plain
    /// set always hold the same ids in the same order, which a live switch depends on.
    public static func opened(_ rules: [GatewayRule]) -> [GatewayRule] {
        rules.map { rule in
            guard rule.schema != nil, rule.credential == nil else { return rule }
            var open = rule
            open.methods = everyMethod
            open.paths = []
            open.schema = nil
            return open
        }
    }
}

/// The header credentials of a run's copied MCP servers. Two lists are equal when their slots
/// and placeholders are; a secret is never compared or shown.
public struct RunMcpCredentials: Sendable, Equatable {
    public var list: [GatewayCredential]

    public init(_ list: [GatewayCredential] = []) { self.list = list }

    public static func == (a: RunMcpCredentials, b: RunMcpCredentials) -> Bool {
        a.list.map { [$0.slot, $0.placeholder] } == b.list.map { [$0.slot, $0.placeholder] }
    }
}

/// What the run's gateway enforces, from the frozen `run.network`. It holds
/// the slot names the rules use, and only the secrets of `mcpCredentials`.
public struct RunNetworkPlan: Sendable, Equatable {
    public var mode: GatewayMode
    public var rules: [GatewayRule]
    public var deny: [String]
    public var allowPrivate: [String]
    /// The slots the rules name, each once, in the order of the rules.
    public var slots: [String]
    /// The agent's own rules for each mode, for a live switch.
    public var modeRules: GatewayModeRules
    /// `run.network.blockAddresses`, folded. The gateway's firewall blocks them.
    public var blockAddresses: [String]
    /// `run.network.blockCountries`, folded with its built-in default.
    public var blockCountries: [String]
    /// `run.network.tlsPassthrough`, folded: the bypass list. The gateway relays TLS
    /// to these hosts on port 443 unread.
    public var bypass: [String]
    /// The header credentials of the run's copied MCP servers. They hold
    /// secrets read from the Mac's files at the start; the gateway gets them at `prepare`.
    public var mcpCredentials = RunMcpCredentials()
    /// `run.agent.fold`, sent to av-proxy in the start message.
    public var fold: String = "off"
    /// `run.maxModelCalls`, sent the same way.
    public var maxModelCalls: Int?
    /// `run.network.recordBodies`: false keeps no request or response body in the trace.
    public var recordBodies = true
    /// The project whose keys the run gets; nil gives none.
    public var keyScope: RunKeyScope?

    public init(
        mode: GatewayMode, rules: [GatewayRule] = [], deny: [String] = [],
        allowPrivate: [String] = [], slots: [String] = [],
        modeRules: GatewayModeRules = GatewayModeRules(),
        blockAddresses: [String] = [], blockCountries: [String] = [], bypass: [String] = []
    ) {
        self.bypass = bypass
        self.modeRules = modeRules
        self.blockAddresses = blockAddresses
        self.blockCountries = blockCountries
        self.mode = mode
        self.rules = rules
        self.deny = deny
        self.allowPrivate = allowPrivate
        self.slots = slots
    }

    /// The plan of `network`. The resolver has already dropped the rules `disable`
    /// names, and Allow adds a rule even when `disable` names its id, so `disable` is not read
    /// again here. A rule the gateway cannot take is refused with `configInvalid`.
    ///
    /// `agentRules` are the agent definition's own rules. They come first, `disable` cannot
    /// drop them, and a configuration rule may not take one of their ids.
    ///
    /// `mcp` holds the rules of the run's copied MCP servers and the Mac loopback ports of the
    /// connected ones (`HostMcpPlanner`). Its rules join the run's rules; mode
    /// `agent-mcp` lets only them, the agent's own rules and the ports through. With no MCP
    /// server the plan is as before.
    public static func make(
        _ network: ConfigRun.Network, agentRules: [GatewayRule] = [],
        mcp: (rules: [GatewayRule], loopbackPorts: [Int]) = ([], []),
        agentCredentials: [RunAgentCredential]
    ) throws(AviaryError) -> RunNetworkPlan {
        // Temporary: in open mode the agent's own rules are opened too.
        let modeRules = GatewayModeRules(
            allowlist: agentRules, open: AgentRules.opened(agentRules),
            mcp: GatewayMcp(ruleIds: mcp.rules.map(\.id), loopbackPorts: mcp.loopbackPorts))
        // The agent's own rules of both modes, not only the one in force, since
        // a live switch may put the other set in place.
        for rule in modeRules.allowlist + modeRules.open {
            try AgentRules.checkCredentialSchema(
                rule, agentCredentials: agentCredentials,
                where: "The agent's rule \(rule.id ?? "")")
        }
        let agentRules = network.mode == .open ? modeRules.open : modeRules.allowlist
        var rules: [GatewayRule] = agentRules
        var slots: [String] = []
        for slot in agentRules.compactMap(\.credential) where !slots.contains(slot) {
            slots.append(slot)
        }
        for (index, rule) in (network.allow ?? []).enumerated() {
            var plain = rule
            // A configuration rule without an id gets `allow-<n>`, n from 1.
            plain.id = rule.id ?? "allow-\(index + 1)"
            if agentRules.contains(where: { $0.id == plain.id }) {
                throw AviaryError(
                    .configInvalid,
                    message: "Rule \(index + 1) of run.network.allow has the id "
                        + "\(plain.id ?? ""), which is the id of one of the agent's own rules. "
                        + "Give it another id.")
            }
            plain.credential = nil
            plain.schema = nil
            var made: GatewayRule
            do throws(AviaryError) {
                made = try AllowRules.gatewayRule(plain)
            } catch {
                throw AviaryError(
                    .configInvalid,
                    message: "Rule \(index + 1) of run.network.allow: "
                        + error.message.replacingOccurrences(
                            of: "The allow rule is not valid: ", with: ""))
            }
            made.schema = rule.schema
            if let slot = rule.credential {
                guard SlotName.isValid(slot) else {
                    throw AviaryError(
                        .configInvalid,
                        message: "Rule \(index + 1) of run.network.allow names a credential slot "
                            + "that is not a valid slot name.")
                }
                made.credential = slot
                try AgentRules.checkCredentialSchema(
                    made, agentCredentials: agentCredentials,
                    where: "Rule \(index + 1) of run.network.allow")
                if !slots.contains(slot) { slots.append(slot) }
            }
            rules.append(made)
        }
        for rule in mcp.rules {
            guard !rules.contains(where: { $0.id == rule.id }) else {
                throw AviaryError(
                    .configInvalid,
                    message: "The MCP server rule \(rule.id) has the id of another rule. Rename "
                        + "the server or the rule.")
            }
            rules.append(rule)
        }
        let bypass = network.tlsPassthrough ?? []
        try BypassList.refuseRules(bypass, rules: rules + modeRules.allowlist + modeRules.open)
        var plan = RunNetworkPlan(
            mode: Self.gatewayMode(network.mode), rules: rules,
            deny: network.deny ?? [], allowPrivate: network.allowPrivate ?? [], slots: slots,
            modeRules: modeRules, blockAddresses: network.blockAddresses ?? [],
            blockCountries: network.blockCountries ?? [], bypass: bypass)
        plan.recordBodies = network.recordBodies ?? true
        return plan
    }
}

extension RunNetworkPlan {
    /// The gateway's mode for `run.network.mode`; absent is `allowlist`. `blocked` and
    /// `agent-mcp` are gateway modes of their own.
    static func gatewayMode(_ mode: ConfigNetworkMode?) -> GatewayMode {
        switch mode {
        case .open: .open
        case .blocked: .blocked
        case .agentMcp: .agentMcp
        case .allowlist, nil: .allowlist
        }
    }
}

/// The bypass list: a host on it is never ended by the gateway, so no credential
/// can be added to its traffic and no limit of a rule can hold there.
public enum BypassList {
    /// Refuses a pattern of one label after `*.`, and every rule whose host a
    /// bypass pattern may match and that carries a credential or a limit,
    /// with a message that names both. Such a rule would silently not take effect.
    public static func refuseRules(
        _ bypass: [String], rules: [GatewayRule]
    ) throws(AviaryError) {
        if let wide = bypass.first(where: GatewayBypass.isTooWide) {
            throw AviaryError(.configInvalid, message: GatewayBypass.tooWideMessage(wide))
        }
        for rule in rules {
            if let why = GatewayBypass.conflict(rule, bypass: bypass) {
                throw AviaryError(.configInvalid, message: why)
            }
        }
    }

    /// Whether a pattern is `*.` and one label, such as `*.com` (`GatewayBypass.isTooWide`).
    public static func isTooWide(_ pattern: String) -> Bool {
        GatewayBypass.isTooWide(pattern)
    }

    /// Whether two host patterns can match the same name (`GatewayBypass.overlaps`).
    public static func overlaps(_ a: String, _ b: String) -> Bool {
        GatewayBypass.overlaps(a, b)
    }
}

/// What the coordinator learns from the run's gateway. The handlers are called on a background
/// queue.
public struct RunGatewayHandlers: Sendable {
    /// The gateway ended on its own, with a message that starts with "network gateway stopped".
    public var stopped: @Sendable (String) -> Void
    /// A note for the run: an alert that blocked a request. It names the kind,
    /// the host and the slot, never a secret or a placeholder.
    public var alert: @Sendable (String) -> Void
    /// A notice of the daemon for the run's trace, such as a linked sign-in that ends soon.
    public var notice: @Sendable (RunHostNotice) -> Void
    /// The run asked for one more call to a model than `run.maxModelCalls`.
    public var modelCallLimit: @Sendable () -> Void
    /// The model gateway refused a call because of a ceiling of cost, with whose it is.
    public var modelGatewayCeiling: @Sendable (String) -> Void

    public init(
        stopped: @escaping @Sendable (String) -> Void,
        alert: @escaping @Sendable (String) -> Void,
        notice: @escaping @Sendable (RunHostNotice) -> Void = { _ in },
        modelCallLimit: @escaping @Sendable () -> Void = {},
        modelGatewayCeiling: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.stopped = stopped
        self.alert = alert
        self.notice = notice
        self.modelCallLimit = modelCallLimit
        self.modelGatewayCeiling = modelGatewayCeiling
    }
}

/// What the run's sign-in way adds to its start: the way's launch
/// arguments and, for a sign-in file way, the placeholder file in the agent's home. It holds no
/// secret.
public struct RunSignInStart: Sendable, Equatable {
    public var launchArgs: [String]
    public var homeFiles: [RunHomeFile]
    /// What the person should know about the keys of this run.
    public var notes: [String] = []

    public init(launchArgs: [String] = [], homeFiles: [RunHomeFile] = []) {
        self.launchArgs = launchArgs
        self.homeFiles = homeFiles
    }

    public static let none = RunSignInStart()
}

/// The network gateways of runs.
public protocol RunGateways: RunGatewayPushing {
    /// Reads the secrets of `plan.slots`, mints a placeholder for each and registers the plan,
    /// before the VM boots. Returns the variables that carry the placeholders. Throws
    /// `credentialMissing` naming the slot when a slot holds no secret. `signIn` is the run's
    /// `run.agent.signIn`: for a slot the agent's credentials name, the
    /// sign-in way whose slot is read (`RunSignIn.pick`); nil picks.
    func prepare(
        _ plan: RunNetworkPlan, run: RunID, agentCredentials: [RunAgentCredential],
        signIn: String?, handlers: RunGatewayHandlers
    ) async throws(AviaryError) -> [String: String]
    /// The run CA certificate in PEM once the VM booted. Nil when this setup has no gateway;
    /// throws when the run should have one and its certificate is missing.
    func caCertificate(run: RunID) throws(AviaryError) -> String?
    /// What the sign-in ways `prepare` picked add to the start. Empty before `prepare`.
    func signInStart(run: RunID) -> RunSignInStart
    /// The message of the run's gateway when it ended on its own.
    func stoppedMessage(run: RunID) -> String?
    /// Removes the plan, unbinds the records, releases the placeholders and stops the gateway
    /// if it still runs. Safe to repeat.
    func release(run: RunID) async
}

extension RunGateways {
    /// No way adds anything, for a setup that picks no way.
    public func signInStart(run: RunID) -> RunSignInStart { .none }

    /// `prepare` with no `run.agent.signIn`: the way is picked.
    public func prepare(
        _ plan: RunNetworkPlan, run: RunID, agentCredentials: [RunAgentCredential],
        handlers: RunGatewayHandlers
    ) async throws(AviaryError) -> [String: String] {
        try await prepare(
            plan, run: run, agentCredentials: agentCredentials, signIn: nil, handlers: handlers)
    }
}

/// No gateway of its own: the run VM gets the attacher's default, a closed network.
public struct NoRunGateways: RunGateways {
    /// Takes `set-browser-secret` pushes when set (tests); nil refuses them.
    public var onBrowserSecret: (@Sendable (GatewayBrowserSecret, RunID) -> Void)?

    /// Takes `browser-cookies` pushes when set (tests); nil refuses them.
    public var onBrowserCookies: (@Sendable ([GatewayBrowserCookies], RunID) -> Void)?
    /// Takes `clear-browser-scope` pushes when set (tests); nil refuses them.
    public var onClearBrowserScope: (@Sendable (GatewayBrowserClear, RunID) -> Void)?
    /// Takes the cookie sink of a run (tests).
    public var onCookieSink:
        (@Sendable (RunID, (@Sendable (GatewayBrowserCookieSeen) -> Void)?) -> Void)?

    public init(
        onBrowserSecret: (@Sendable (GatewayBrowserSecret, RunID) -> Void)? = nil,
        onBrowserCookies: (@Sendable ([GatewayBrowserCookies], RunID) -> Void)? = nil,
        onCookieSink: (
            @Sendable (RunID, (@Sendable (GatewayBrowserCookieSeen) -> Void)?) -> Void
        )? = nil,
        onClearBrowserScope: (@Sendable (GatewayBrowserClear, RunID) -> Void)? = nil
    ) {
        self.onBrowserSecret = onBrowserSecret
        self.onBrowserCookies = onBrowserCookies
        self.onCookieSink = onCookieSink
        self.onClearBrowserScope = onClearBrowserScope
    }

    public func push(clearBrowserScope: GatewayBrowserClear, run: RunID) async throws(AviaryError) {
        guard let onClearBrowserScope else {
            throw AviaryError(.invalidState, message: "The run has no network gateway.")
        }
        onClearBrowserScope(clearBrowserScope, run)
    }

    public func push(browserCookies: [GatewayBrowserCookies], run: RunID) async throws(AviaryError)
    {
        guard let onBrowserCookies else {
            throw AviaryError(.invalidState, message: "The run has no network gateway.")
        }
        onBrowserCookies(browserCookies, run)
    }

    public func setBrowserCookieSink(
        run: RunID, _ sink: (@Sendable (GatewayBrowserCookieSeen) -> Void)?
    ) {
        onCookieSink?(run, sink)
    }

    public func push(browserSecret: GatewayBrowserSecret, run: RunID) async throws(AviaryError) {
        guard let onBrowserSecret else {
            throw AviaryError(.invalidState, message: "The run has no network gateway.")
        }
        onBrowserSecret(browserSecret, run)
    }

    public func prepare(
        _ plan: RunNetworkPlan, run: RunID, agentCredentials: [RunAgentCredential],
        signIn: String?, handlers: RunGatewayHandlers
    ) async throws(AviaryError) -> [String: String] { [:] }

    public func caCertificate(run: RunID) throws(AviaryError) -> String? { nil }

    public func stoppedMessage(run: RunID) -> String? { nil }

    public func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {
        try await NoRunGateway().push(allowRule: allowRule, run: run)
    }

    public func release(run: RunID) async {}
}

// MARK: Images

/// The image version a run boots.
public struct RunImage: Sendable, Equatable {
    public var id: AnyImageID
    public var version: Int?
    public var digest: String?
    /// The sealed RAW disk to clone.
    public var disk: URL
    /// What the banner names instead of a whole-number version: a golden image's version text
    /// and tag. Nil for project and base images.
    public var label: String?

    public init(id: AnyImageID, version: Int?, digest: String?, disk: URL, label: String? = nil) {
        self.id = id
        self.version = version
        self.digest = digest
        self.disk = disk
        self.label = label
    }
}

/// What is decided at run start.
public enum RunImageDecision: Sendable, Equatable {
    /// Boot this image, with the warning for the shim when there is one.
    case boot(RunImage, warning: String?)
    /// The run is Queued. The daemon builds the image first when `startBuild` is true.
    case wait(startBuild: Bool, reason: String)
    /// The run cannot start. The message is the one for the user (exit 69).
    case fail(String)
}

public protocol RunImageSource: Sendable {
    func choose(
        projectId: String, agentId: String, settings: RunImageSettings
    ) async throws(AviaryError) -> RunImageDecision
    /// Builds the project's image when asked to, waits until a version is Ready, and returns it.
    /// Sends one line of progress at a time. Must stop when the task is cancelled.
    func buildAndWait(
        projectId: String, agentId: String, settings: RunImageSettings, startBuild: Bool,
        progress: @escaping @Sendable (String) -> Void
    ) async throws(AviaryError) -> RunImage
    /// False when `image` is gone or being deleted, so a run that chose it must choose again. A version that cannot be read counts as usable: the VM's
    /// clone then says what is wrong.
    func isUsable(_ image: RunImage) async -> Bool
    /// The image `id` as it is stored now, for a run that goes on from a disk made of it.
    /// Nil when it is gone.
    func stored(_ id: AnyImageID) async -> RunImage?
}

extension RunImageSource {
    public func isUsable(_ image: RunImage) async -> Bool { true }
    public func stored(_ id: AnyImageID) async -> RunImage? { nil }
}

// MARK: Records

public protocol RunRecords: Sendable {
    /// The next three name who caused the event (record contract, section 5): on the start
    /// marker always; on an end, a pause and a resume when a person or a rule of Aviary caused
    /// it, and nil when the program ended by itself.
    func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?, actor: EventActor?
    ) async throws(AviaryError)
    func moveToEnd(
        _ id: RunID, _ state: RunState, endedAt: EpochMicroseconds, task: RunTaskEnd?,
        actor: EventActor?
    ) async throws(AviaryError)
    func recordHostEvent(_ id: RunID, _ event: RunHostEvent, actor: EventActor?) async
    func insert(_ run: Run) async throws(AviaryError)
    func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?
    ) async throws(AviaryError)
    /// The recovery's move of a run a crash left live to Interrupted: in one
    /// transaction, the run's `batch` loss event, the move, and a lifecycle event with no end
    /// marker, since only the run's own writer writes `end`.
    func moveRecovered(_ id: RunID, endedAt: EpochMicroseconds) async throws(AviaryError)
    func setVM(_ id: RunID, vm: VMID) async throws(AviaryError)
    func setImage(_ id: RunID, image: RunImage) async throws(AviaryError)
    func setExit(_ id: RunID, code: Int, endedAt: EpochMicroseconds) async throws(AviaryError)
    /// Records why a run failed. The live conformance writes it
    /// into `runs.stats` as `{"failureReason": ...}`.
    func setFailure(_ id: RunID, reason: String) async throws(AviaryError)
    /// Why the run ended, in `runs.stats` as `{"endReason": ...}`.
    func setEndReason(_ id: RunID, _ reason: RunEndReason) async throws(AviaryError)
    /// Local log: records that the run's project fails open, in `runs.stats` as
    /// `{"failClosed": false}`, so the run's first lifecycle event can say so. Called before the
    /// move to Running.
    func setFailOpen(_ id: RunID) async throws(AviaryError)
    /// Records the policy the run starts with (`nil` for none) in `runs.stats`,
    /// so the run's start marker carries it, and writes an installation-log entry when the
    /// policy's digest differs from the last one recorded. Called before the move to Running.
    func setPolicy(_ id: RunID, _ stamp: PolicyStamp?) async throws(AviaryError)
    func touchProject(_ id: String, at time: EpochMicroseconds) async throws(AviaryError)
    func activeRuns() async throws(AviaryError) -> [Run]
    /// The stored row of a run, or nil when there is none.
    func storedRun(_ id: RunID) async throws(AviaryError) -> Run?
    /// Records the id of the agent's own session, already checked.
    func setAgentSession(_ id: RunID, sessionId: String) async throws(AviaryError)
    /// The move of a run to an end state. `task` is how a task ended: it is
    /// stored in the same transaction, so a daemon that dies leaves both or neither.
    func moveToEnd(
        _ id: RunID, _ state: RunState, endedAt: EpochMicroseconds, task: RunTaskEnd?
    ) async throws(AviaryError)
    /// Stores that the run reached its limit of `minutes`, before its move
    /// to an end state, so that the lifecycle row can say so. Never throws, as the others.
    func recordTimeLimit(_ id: RunID, minutes: Int) async
    /// The same for its limit of calls to a model.
    func recordModelCallLimit(_ id: RunID, calls: Int) async
    /// The same for a ceiling of its model gateway.
    func recordModelGatewayCeiling(_ id: RunID, of: String) async
    /// The six `record` functions never throw: a failed write is reported to the failure path
    /// by the store itself, so no caller can drop it.
    /// Records a host lifecycle event of a run, `standby` or `wake`, for the trace.
    func recordHostEvent(_ id: RunID, _ event: RunHostEvent) async
    /// True when a run of the same project and agent was created after `run`.
    func hasNewerRun(than run: Run) async throws(AviaryError) -> Bool
    /// The runs that resume `id`, oldest first: the next links of its chain of resumes.
    func resumes(of id: RunID) async throws(AviaryError) -> [Run]
    /// Records the notice that the Mac's copy of the run's folders changed.
    func recordMacCopyChange(_ id: RunID, _ change: MacCopyChange) async
    /// Records a state of a forwarded port, already checked. Nothing of a
    /// forwarded connection is ever recorded.
    func recordPortForwardState(_ id: RunID, _ state: PortForwardState) async
    /// Records a notice of the daemon about the run, for the trace.
    func recordHostNotice(_ id: RunID, _ notice: RunHostNotice) async
    /// Records one step of the run's browser as a `browser` event. A step that breaks a
    /// bound of `BrowserStep` is not recorded.
    func recordBrowserStep(_ id: RunID, _ step: BrowserStep) async
    /// Records that browser steps of the run may be missing, as a `gap` event
    /// whose summary is `reason`, the daemon's own words.
    func recordBrowserGap(_ id: RunID, reason: String) async
    /// The runs marked to keep running, live and ended, oldest first.
    func keptRuns() async throws(AviaryError) -> [Run]
    /// Counts one try to bring a kept run back.
    func setRestarts(
        _ id: RunID, count: Int, windowStart: EpochMicroseconds
    ) async throws(AviaryError)
    /// Records that the disk of the run's VM waits for a restart, or no longer does.
    func setDiskKept(_ id: RunID, _ kept: Bool) async throws(AviaryError)
    /// Stores the permission mode a live run has, for a restart: a raw value of
    /// `AgentLiveMode`, or `KeptRunLimits.unknownMode`.
    func setLiveMode(_ id: RunID, _ mode: String) async throws(AviaryError)
    /// Marks a live run to keep running, or takes the mark off. A nil rule keeps the stored one.
    func setKeepRunning(_ id: RunID, on: Bool, rule: RestartRule?) async throws(AviaryError)
    /// Takes the mark and the kept disk off a run. A run that is not there is not an error.
    func clearKept(_ id: RunID) async throws(AviaryError)
    /// Moves the mark to the run that continues `old`, in one transaction. Throws when `old`
    /// has no mark any more.
    func moveKept(from old: RunID, to new: RunID) async throws(AviaryError)
    /// The stopped VMs that served a run, newest first.
    func stoppedVMs(of id: RunID) async throws(AviaryError) -> [VMID]
    /// Records an event about a kept run that comes back, or does not. `text` is the daemon's.
    func recordRestart(_ id: RunID, _ text: String) async
    /// Adds Sift's sums of a run, in one transaction. Display data, not an event.
    func addSiftSums(_ id: RunID, _ sums: [SiftRuleSum]) async throws(AviaryError)
    /// The stored Sift sums of a run.
    func siftSums(_ id: RunID) async throws(AviaryError) -> [SiftRuleSum]
}

extension RunRecords {
    /// A store that keeps no history keeps no actor.
    public func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?, actor: EventActor?
    ) async throws(AviaryError) {
        try await move(id, to: state, startedAt: startedAt, endedAt: endedAt)
    }
    public func moveToEnd(
        _ id: RunID, _ state: RunState, endedAt: EpochMicroseconds, task: RunTaskEnd?,
        actor: EventActor?
    ) async throws(AviaryError) {
        try await moveToEnd(id, state, endedAt: endedAt, task: task)
    }
    public func recordHostEvent(
        _ id: RunID, _ event: RunHostEvent, actor: EventActor?
    ) async {
        await recordHostEvent(id, event)
    }
    /// A store that keeps no events: a plain move.
    public func moveRecovered(_ id: RunID, endedAt: EpochMicroseconds) async throws(AviaryError) {
        try await move(id, to: .interrupted, startedAt: nil, endedAt: endedAt)
    }
    public func setFailOpen(_ id: RunID) async throws(AviaryError) {}
    public func setEndReason(_ id: RunID, _ reason: RunEndReason) async throws(AviaryError) {}
    public func setPolicy(_ id: RunID, _ stamp: PolicyStamp?) async throws(AviaryError) {}
    /// A store that keeps no history knows no run, so no run can be resumed.
    public func storedRun(_ id: RunID) async throws(AviaryError) -> Run? { nil }
    public func setAgentSession(_ id: RunID, sessionId: String) async throws(AviaryError) {}
    /// A store that keeps no history keeps no result.
    public func moveToEnd(
        _ id: RunID, _ state: RunState, endedAt: EpochMicroseconds, task: RunTaskEnd?
    ) async throws(AviaryError) {
        try await move(id, to: state, startedAt: nil, endedAt: endedAt)
    }
    public func recordTimeLimit(_ id: RunID, minutes: Int) async {}
    public func recordModelCallLimit(_ id: RunID, calls: Int) async {}
    public func recordModelGatewayCeiling(_ id: RunID, of: String) async {}
    /// A store that keeps no history keeps no event.
    public func recordHostEvent(_ id: RunID, _ event: RunHostEvent) async {}
    /// A store that keeps no history keeps no browser step.
    public func recordBrowserStep(_ id: RunID, _ step: BrowserStep) async {}
    public func recordBrowserGap(_ id: RunID, reason: String) async {}
    /// Without a history nothing proves that `run` is the newest, so say there may be one.
    public func hasNewerRun(than run: Run) async throws(AviaryError) -> Bool { true }
    /// A store that keeps no history knows no resume.
    public func resumes(of id: RunID) async throws(AviaryError) -> [Run] { [] }
    /// A store that keeps no history keeps no notice.
    public func recordMacCopyChange(_ id: RunID, _ change: MacCopyChange) async {}
    /// A store that keeps no history keeps no port state.
    public func recordPortForwardState(_ id: RunID, _ state: PortForwardState) async {}
    /// A store that keeps no history keeps no notice.
    public func recordHostNotice(_ id: RunID, _ notice: RunHostNotice) async {}
    /// A store that keeps no history keeps no run running.
    public func keptRuns() async throws(AviaryError) -> [Run] { [] }
    public func setRestarts(
        _ id: RunID, count: Int, windowStart: EpochMicroseconds
    ) async throws(AviaryError) {}
    public func setDiskKept(_ id: RunID, _ kept: Bool) async throws(AviaryError) {}
    public func setLiveMode(_ id: RunID, _ mode: String) async throws(AviaryError) {}
    public func setKeepRunning(
        _ id: RunID, on: Bool, rule: RestartRule?
    ) async throws(AviaryError) {}
    public func clearKept(_ id: RunID) async throws(AviaryError) {}
    public func moveKept(from old: RunID, to new: RunID) async throws(AviaryError) {
        throw AviaryError(.invalidState, message: "This store keeps no run running.")
    }
    public func stoppedVMs(of id: RunID) async throws(AviaryError) -> [VMID] { [] }
    public func recordRestart(_ id: RunID, _ text: String) async {}
    /// A store that keeps no history keeps no Sift sums.
    public func addSiftSums(_ id: RunID, _ sums: [SiftRuleSum]) async throws(AviaryError) {}
    public func siftSums(_ id: RunID) async throws(AviaryError) -> [SiftRuleSum] { [] }
}

/// A notice of the daemon about a run, a `system` event of the trace. Its text is fixed by the
/// daemon and never holds a secret.
public enum RunHostNotice: Sendable, Equatable {
    /// The linked Claude Code sign-in of this Mac ends soon and could not be read anew.
    case signInEndsSoon
    /// The agent's hook reported a new permission mode. The value is
    /// one of a fixed list, so the summary holds no text of the agent's.
    case permissionMode(AgentLiveMode)
    /// The run reached `RunCoordinator.maxPermissionModeEvents`: further reported changes keep
    /// the live value but write no event.
    case permissionModeUnrecorded

    /// The value of the event's `note` attribute.
    public var note: String {
        switch self {
        case .signInEndsSoon: "sign-in-ends-soon"
        case .permissionMode: "permission-mode"
        case .permissionModeUnrecorded: "permission-mode-unrecorded"
        }
    }

    /// What a restart must know of a mode report, nil for any other notice. Once changes
    /// are no longer recorded, the mode is not known.
    var liveMode: String? {
        switch self {
        case .signInEndsSoon: nil
        case .permissionMode(let mode): mode.rawValue
        case .permissionModeUnrecorded: KeptRunLimits.unknownMode
        }
    }

    /// Who reported the fact. A permission mode comes from the agent's hook in the VM, which
    /// the daemon does not trust; the daemon's own notices are of the host.
    public var source: EventSource {
        switch self {
        case .signInEndsSoon: .hostVM
        case .permissionMode, .permissionModeUnrecorded: .agentHook
        }
    }

    /// The trust of the fact, as `source`.
    public var trust: Trust {
        switch self {
        case .signInEndsSoon: .host
        case .permissionMode, .permissionModeUnrecorded: .agent
        }
    }

    /// The trace's summary line.
    public var summary: String {
        switch self {
        case .signInEndsSoon:
            "The Claude Code sign-in on this Mac ends soon. Open Claude Code on this Mac once."
        case .permissionMode(let mode):
            "Permission mode: \(mode.label) (\(mode.rawValue)), as the agent reported it"
        case .permissionModeUnrecorded:
            "Further permission mode changes of this run are not recorded"
        }
    }
}

/// A host lifecycle event of a run, next to the moves between Running and Paused.
public enum RunHostEvent: Sendable, Equatable {
    /// The run went on standby: idle for the limit, or paused by hand.
    case standby(byHand: Bool)
    /// The run woke from standby, and why.
    case wake(RunWakeCause)
    /// The run is ending and its VM could not be woken from standby, twice: the agent's state
    /// was not saved. The reason is ours, never the guest's.
    case wakeFailed(String)

    /// The value of the event's `event` attribute.
    public var name: String {
        switch self {
        case .standby: "standby"
        case .wake, .wakeFailed: "wake"
        }
    }

    /// The event's status: `error` for a wake that failed.
    public var status: EventStatus {
        if case .wakeFailed = self { return .error }
        return .ok
    }

    /// The trace's summary line.
    public var summary: String {
        switch self {
        case .standby(let byHand):
            byHand ? "Standby: paused by hand" : "Standby: no terminal activity for a minute"
        case .wake(let cause):
            "Wake: \(cause.text)"
        case .wakeFailed(let reason):
            "Wake failed, so the agent's state was not saved: \(reason)"
        }
    }
}

/// What woke a run from standby.
public enum RunWakeCause: String, Sendable, Equatable {
    /// A terminal sent a frame (input, a resize or a signal).
    case input
    /// A terminal attached.
    case attach
    /// The run is being stopped.
    case stop
    /// The agent's turn began: a model request came from the VM.
    case turn
    /// A resume that passed its time limit took effect later.
    case lateResume
    /// The run was marked to keep running.
    case kept

    var text: String {
        switch self {
        case .input: "input from a terminal"
        case .attach: "a terminal attached"
        case .stop: "the run is being stopped"
        case .turn: "the agent's turn began"
        case .lateResume: "a resume that was late took effect"
        case .kept: "the run was set to keep running"
        }
    }
}

// MARK: Workspace

/// A project root that was opened and checked by identity. The VM manager calls
/// `verify()` again just before it makes the share.
public protocol RunProjectShare: VerifiedShareFolder {
    func close()
    /// The verified root by its resolved path, which a Direct mount shares. Nil
    /// when the share was not opened by Aviary's `ShareRoot`.
    var rootURL: URL? { get }
    /// The sensitive home folder the root is or lies in (`~/.ssh`, `~/Library`, ...), which a
    /// Direct mount refuses; nil when none or when the share was not opened by `ShareRoot`.
    var sensitiveHomeFolder: String? { get }
}

extension RunProjectShare {
    public var rootURL: URL? { nil }
    public var sensitiveHomeFolder: String? { nil }
}

/// The root rules of a Direct mount run.
public enum DirectRootRules {
    /// True when the folders are equal or one lies in the other, by whole components, ignoring case.
    public static func overlaps(_ a: String, _ b: String) -> Bool {
        let x = a.split(separator: "/").map { $0.lowercased() }
        let y = b.split(separator: "/").map { $0.lowercased() }
        let n = min(x.count, y.count)
        return Array(x.prefix(n)) == Array(y.prefix(n))
    }

    /// The root among `others` that `root` overlaps, or nil.
    public static func overlapping(_ root: String, with others: [String]) -> String? {
        others.first { overlaps(root, $0) }
    }
}

/// What a workspace build tells the banner.
public struct RunWorkspaceOutcome: Sendable, Equatable {
    /// Paths of dependency folders that stay empty in the workspace and live on the VM's disk.
    public var vmLocalFolders: [String]
    /// The number of secret files left out of the workspace.
    public var excludedCount: Int
    /// True when `.git` was a file, so the workspace has no git data.
    public var gitDataRemoved: Bool
    /// The warning about tracked files that match an excluded pattern, or nil. It holds only the printable form of each path.
    public var trackedExcludedWarning: String?
    /// The further folders cloned into the share, for the run message.
    public var volumes: [RunVolume]
    /// The bytes the workspace build copied because the disk could not clone them, 0 when it
    /// cloned. The further folders share the copy limit with it.
    public var copiedBytes: Int64 = 0

    public init(
        vmLocalFolders: [String] = [], excludedCount: Int = 0, gitDataRemoved: Bool = false,
        trackedExcludedWarning: String? = nil, volumes: [RunVolume] = []
    ) {
        self.volumes = volumes
        self.vmLocalFolders = vmLocalFolders
        self.excludedCount = excludedCount
        self.gitDataRemoved = gitDataRemoved
        self.trackedExcludedWarning = trackedExcludedWarning
    }
}

public protocol RunWorkspaces: Sendable {
    /// Opens the project root by identity and verifies it. Throws `shareRefused`.
    func openProject(path: String) throws(AviaryError) -> any RunProjectShare
    /// Opens and verifies the Mac folders of a Direct mount run of several roots: all of them or none. Throws `shareRefused` naming the folder.
    func openDirectRoots(paths: [String]) throws(AviaryError) -> any RunDirectRootsShare
    /// Lists secret-looking files and git remotes with credentials below a
    /// Direct mount root, without following a link. A record only; never a refusal.
    func scanSecrets(project: any RunProjectShare, exclude: [String]) async -> SecretScan.Result
    /// Opens `vms/<vm-id>/share/` and builds the workspace into it.
    func buildWorkspace(
        project: any RunProjectShare, run: RunID, vm: VMID, config: FrozenRunConfig
    ) async throws(AviaryError) -> RunWorkspaceOutcome
    /// Builds the workspace of `run` from the saved copies of `carry.source`, a run whose
    /// Changes are not decided (migration 11). The project folder must be the one the source
    /// was started on.
    func buildCarriedWorkspace(
        _ carry: WorkspaceCarry, project: any RunProjectShare, run: RunID, vm: VMID,
        config: FrozenRunConfig
    ) async throws(AviaryError) -> RunWorkspaceOutcome
    /// Why the run `source` cannot carry its undecided Changes into a resumed run, or nil.
    func carryProblem(source: RunID) -> String?
    /// Moves the workspace from the stopped VM's share to `runs/<run-id>/workspace/`. Safe to
    /// repeat: when the move was done already it returns the moved folder.
    func finishWorkspace(run: RunID, vm: VMID) async throws(AviaryError) -> URL
    /// The folder `runs/<run-id>/workspace/` when a workspace was already moved there, else nil.
    /// A run folder that holds one is never deleted.
    func movedWorkspace(run: RunID) -> URL?
    /// Deletes `vms/<vm-id>/`, the share included. A folder that is gone is fine.
    func discardVMFolder(_ vm: VMID) async throws(AviaryError)
    /// Deletes `runs/<run-id>/`. A folder that is gone is fine.
    func discardRunFolder(_ run: RunID) async throws(AviaryError)
    /// The store of saved agent state, or nil when runs keep no state.
    var agentStates: AgentStateStore? { get }
    /// Checks the further folders `paths` before the VM boots: the rules of the
    /// project folder, the guest's refused mount roots, and no overlap with the project folder
    /// (`mountPath` in the guest) or each other. Throws `shareRefused` naming the folder.
    func checkVolumes(
        _ paths: [String], project: any RunProjectShare, mountPath: String
    ) throws(AviaryError)
    /// Checks the further folders again and clones them into `vms/<vm-id>/share/volumes/<n>`.
    /// `copiedBytes` is what the workspace build copied: one copy limit covers both. On a
    /// failure nothing of them is left behind.
    func buildVolumes(
        _ paths: [String], project: any RunProjectShare, mountPath: String, run: RunID, vm: VMID,
        config: FrozenRunConfig, copiedBytes: Int64
    ) async throws(AviaryError) -> [RunVolume]
    /// Deletes `vms/<vm-id>/share/volumes/` of a stopped VM whose folder is kept.
    /// A folder that is gone is fine.
    func discardVolumes(vm: VMID) async throws(AviaryError)
    /// The Mac folders of a run and their baseline copies, for the watcher: the
    /// project folder with `runs/<run-id>/baseline`, each further folder with its clone.
    func macCopyFolders(run: RunID, vm: VMID, projectPath: String, volumes: [RunVolume])
        -> [MacCopyFolder]
}

/// The roots of a Direct mount run of several folders, opened and checked by identity. The VM
/// manager calls `verify()` again just before it makes the share.
public protocol RunDirectRootsShare: VerifiedShareFolder {
    func close()
    /// The verified roots by their resolved paths, in order.
    var urls: [URL] { get }
}

extension RunWorkspaces {
    /// A store that can't open several roots refuses them.
    public func openDirectRoots(paths: [String]) throws(AviaryError) -> any RunDirectRootsShare {
        throw AviaryError(
            .invalidState, message: "This build can't share several folders with Direct mount.")
    }

    /// The secret list of a Direct mount root. The default finds nothing.
    public func scanSecrets(
        project: any RunProjectShare, exclude: [String]
    ) async -> SecretScan.Result {
        SecretScan.Result()
    }

    public var agentStates: AgentStateStore? { nil }

    /// A store that can't carry a run's Changes refuses the resume that needs it.
    public func buildCarriedWorkspace(
        _ carry: WorkspaceCarry, project: any RunProjectShare, run: RunID, vm: VMID,
        config: FrozenRunConfig
    ) async throws(AviaryError) -> RunWorkspaceOutcome {
        throw AviaryError(
            .invalidState, message: "This build can't resume a run with undecided changes.")
    }

    public func carryProblem(source: RunID) -> String? {
        "its changes are not decided yet"
    }

    /// A store that can't share further folders refuses them; none is fine.
    public func checkVolumes(
        _ paths: [String], project: any RunProjectShare, mountPath: String
    ) throws(AviaryError) {
        if !paths.isEmpty { throw Self.noVolumes }
    }

    public func buildVolumes(
        _ paths: [String], project: any RunProjectShare, mountPath: String, run: RunID, vm: VMID,
        config: FrozenRunConfig, copiedBytes: Int64
    ) async throws(AviaryError) -> [RunVolume] {
        if !paths.isEmpty { throw Self.noVolumes }
        return []
    }

    /// A store that can't share further folders has none to delete.
    public func discardVolumes(vm: VMID) async throws(AviaryError) {}

    /// A store that keeps no baseline gives the watcher nothing to compare.
    public func macCopyFolders(run: RunID, vm: VMID, projectPath: String, volumes: [RunVolume])
        -> [MacCopyFolder]
    { [] }

    private static var noVolumes: AviaryError {
        AviaryError(.invalidState, message: "This build of Aviary can't share further folders.")
    }
}

// MARK: VM and channels

/// The guest channels of one VM, as the coordinator uses them. `GuestChannels` conforms.
public protocol RunGuestChannels: TerminalGuestLink, PortForwardOpening {
    var inbound: AsyncStream<GuestControlMessage> { get }
    func waitForHello() async throws(AviaryError) -> GuestHello
    func send(_ message: HostControlMessage) async throws(AviaryError)
    func attachTerminal(_ receiver: any TerminalReceiver) async
    /// Opens the bulk channel for one restore or save.
    func openBulk(_ direction: GuestBulkDirection, persist: [String]) async throws(AviaryError)
    /// Sends `restoreState` or `collectState`; only while the matching transfer is open.
    func sendStateRequest(_ request: AgentStateRequest) async throws(AviaryError)
    /// Writes one restore frame to the guest.
    func writeBulk(_ frame: BulkFrame) async throws(AviaryError)
    /// The next checked save frame from the guest, or nil after the end frame and close.
    func readBulk() async throws(AviaryError) -> BulkFrame?
    /// Raw bytes of a browser profile tar to the guest.
    func writeBulkRaw(_ bytes: [UInt8]) async throws(AviaryError)
    /// Raw bytes of a browser profile tar from the guest; empty at its end.
    func readBulkRaw() async throws(AviaryError) -> [UInt8]
    /// Ends the open transfer, if any.
    func closeBulk() async
}

extension RunGuestChannels {
    /// Channels without a browser profile transfer refuse it.
    public func writeBulkRaw(_ bytes: [UInt8]) async throws(AviaryError) {
        throw AviaryError(.invalidState, message: "The bulk channel is not open.")
    }

    public func readBulkRaw() async throws(AviaryError) -> [UInt8] {
        throw AviaryError(.invalidState, message: "The bulk channel is not open.")
    }

    /// Channels that know no forward port forward nothing.
    public func openPortForward(guestPort: Int) async throws(AviaryError) -> any GuestConnection {
        throw AviaryError(.invalidState, message: GuestProtocol.noPortForwardMessage)
    }
    public func openBulk(
        _ direction: GuestBulkDirection, persist: [String]
    ) async throws(AviaryError) {
        throw AviaryError(.invalidState, message: "These channels carry no saved agent state.")
    }
    public func sendStateRequest(_ request: AgentStateRequest) async throws(AviaryError) {
        throw AviaryError(.invalidState, message: "These channels carry no saved agent state.")
    }
    public func writeBulk(_ frame: BulkFrame) async throws(AviaryError) {
        throw AviaryError(.invalidState, message: "These channels carry no saved agent state.")
    }
    public func readBulk() async throws(AviaryError) -> BulkFrame? {
        throw AviaryError(.invalidState, message: "These channels carry no saved agent state.")
    }
    public func closeBulk() async {}
}

public struct RunVMStart: Sendable {
    public var runId: RunID
    public var image: RunImage
    public var cpus: Int
    public var memoryBytes: UInt64
    /// `image.rosetta` as the run's configuration was frozen. It has no default here, so no way
    /// to start a run's VM can leave it out.
    public var rosetta: Bool
    /// The verified project root. The VM manager verifies it once more before it boots.
    public var share: any VerifiedShareFolder
    /// Direct mount: the project root `share` verified, shared as `workspace`. Nil
    /// for an Isolated workspace run.
    public var directRoot: URL?
    /// Direct mount of several folders: the roots `share` verified,
    /// shared as `root0`, `root1`, ... Empty for any other run; never with `directRoot`.
    public var directRoots: [URL]
    /// Told once when the start waits for memory. Must return at once.
    public var waitingForMemory: (@Sendable () -> Void)?
    /// Local log: the project's `failClosed` is off, so the VM is
    /// exempt from the log pause from its first moment.
    public var failOpen: Bool
    /// The disk of an earlier run's VM to boot from instead of the image.
    public var takeOver: KeptDisk?

    public init(
        runId: RunID, image: RunImage, cpus: Int, memoryBytes: UInt64, rosetta: Bool,
        share: any VerifiedShareFolder, directRoot: URL? = nil, directRoots: [URL] = [],
        waitingForMemory: (@Sendable () -> Void)? = nil, failOpen: Bool = false,
        takeOver: KeptDisk? = nil
    ) {
        self.takeOver = takeOver
        self.failOpen = failOpen
        self.directRoots = directRoots
        self.directRoot = directRoot
        self.runId = runId
        self.image = image
        self.cpus = cpus
        self.memoryBytes = memoryBytes
        self.rosetta = rosetta
        self.share = share
        self.waitingForMemory = waitingForMemory
    }
}

public struct RunVMHandle: Sendable {
    public var id: VMID
    public var channels: any RunGuestChannels

    public init(id: VMID, channels: any RunGuestChannels) {
        self.id = id
        self.channels = channels
    }
}

public protocol RunVMHost: Sendable {
    /// Refuses, with the reason and what to do, when this Mac has no Rosetta for Linux VMs. It
    /// never installs Rosetta.
    func checkRosetta() throws(AviaryError)
    /// Starts a run VM with the share. The VM's folder must stay on disk after the VM stops, so
    /// the coordinator can move the workspace out of it first. The coordinator deletes it
    /// through `RunWorkspaces.discardVMFolder`.
    func start(_ request: RunVMStart) async throws(AviaryError) -> RunVMHandle
    /// Asks the guest to power off, waits 10 seconds, then stops it.
    func stop(_ id: VMID) async throws(AviaryError) -> VMStopReason
    /// Returns when the VM has stopped. Has no time limit.
    func waitUntilStopped(_ id: VMID) async
    /// Cleans up the VMs a dead daemon left. The VMs of the runs in `keeping` keep their
    /// folder for 24 hours, so a new VM can take the disk over.
    func recoverAfterRestart(keeping: Set<RunID>) async throws(AviaryError) -> [VMID]
    /// True when a VM that does not run still has its disk.
    func hasStoppedDisk(_ id: VMID) async -> Bool
    /// Pauses the VM with the reason `standby`. A VM paused for another reason only gains
    /// it. Throws, with the VM running on, when the pause did not happen.
    func pauseStandby(_ id: VMID) async throws(AviaryError)
    /// Takes `standby` away. Returns true when the VM runs now, false when another reason
    /// (sleep, disk) keeps it paused. Throws, with the VM still on standby, when the resume
    /// failed.
    func resumeStandby(_ id: VMID) async throws(AviaryError) -> Bool
    /// The paused VMs with their reasons and the number of the last pause turn.
    /// Nil for a host that cannot tell.
    func pauseSnapshot() async -> VMPauseSnapshot?
}

extension RunVMHost {
    public func pauseSnapshot() async -> VMPauseSnapshot? { nil }

    /// A host that keeps no disk has none.
    public func hasStoppedDisk(_ id: VMID) async -> Bool { false }

    /// A host with no standby refuses it, so the run stays awake.
    public func pauseStandby(_ id: VMID) async throws(AviaryError) {
        throw AviaryError(.invalidState, message: "This VM host has no standby.")
    }

    public func resumeStandby(_ id: VMID) async throws(AviaryError) -> Bool { true }
}

// MARK: Terminal relay

/// The relay between the clients' terminals and the guest's terminal channel.
/// `TerminalFanOut` conforms.
public protocol RunRelay: TerminalReceiver {
    func start()
    func close()
    func fail(_ reason: String)
    /// One more terminal: the client's end of a new socket pair. Throws `capacity` at the
    /// terminal limit and `invalidState` once the terminal has ended.
    func attach() throws(AviaryError) -> FileHandle
    /// The terminals attached now.
    var terminalCount: Int { get }
    /// The daemon types `frames` into the agent's terminal, with the check of
    /// `TerminalFanOut.type`. Nil when typed, else the plain reason.
    func typeCommand(_ frames: [[UInt8]]) async -> String?
    /// The daemon's typing that `typeCommand` sent started no model request: the turn it
    /// opened closes and the apply gate's claim is given back.
    func releaseTyping()
}

extension RunRelay {
    /// A relay that does not count its terminals says it has one, so it is never named as a
    /// run with no terminal.
    public var terminalCount: Int { 1 }

    /// A relay that cannot keep the person's input apart never takes the daemon's typing.
    public func typeCommand(_ frames: [[UInt8]]) async -> String? {
        "The run's terminal cannot take a typed command."
    }

    /// A relay that never takes the daemon's typing has nothing to release.
    public func releaseTyping() {}
}

extension TerminalFanOut: RunRelay {
    public func typeCommand(_ frames: [[UInt8]]) async -> String? {
        await type(frames)
    }
}

/// A relay and the client's end of its socket pair.
public struct RunTerminal: Sendable {
    public var relay: any RunRelay
    /// The client's end of the socket pair. The coordinator hands it over in `RunLaunch` and
    /// clears it here, so the relay holds the only other end and sees the client's close.
    public var client: FileHandle?

    public init(relay: any RunRelay, client: FileHandle?) {
        self.relay = relay
        self.client = client
    }
}

/// What a relay needs to know of its run: the run folder holds the recording, and
/// the first terminal size is the recording's first size.
public struct RunRelayContext: Sendable, Equatable {
    public var runId: RunID
    public var columns: Int
    public var rows: Int
    /// The run's standby gate. Nil: the terminal never wakes a VM.
    public var standby: (any TerminalStandbyGate)?

    public init(
        runId: RunID, columns: Int, rows: Int, standby: (any TerminalStandbyGate)? = nil
    ) {
        self.runId = runId
        self.columns = columns
        self.rows = rows
        self.standby = standby
    }

    /// The gate is not compared.
    public static func == (a: RunRelayContext, b: RunRelayContext) -> Bool {
        a.runId == b.runId && a.columns == b.columns && a.rows == b.rows
    }
}

public protocol RunRelayFactory: Sendable {
    /// The relay of a run with its first terminal attached.
    func makeRelay(
        guest: any TerminalGuestLink, handlers: TerminalRelayHandlers, run: RunRelayContext
    ) throws(AviaryError) -> RunTerminal
}

// MARK: Times

/// The waits of the run path. A test passes short ones.
public struct RunTimings: Sendable, Equatable {
    /// After this long without `hello`, the coordinator reports "No response
    /// from the VM." It keeps waiting.
    public var helloReport: Duration
    /// How long the guest has to answer `configureRun`. The run fails after it.
    public var readyWait: Duration
    /// The wait after `signal TERM` before the VM is stopped.
    public var stopGrace: Duration
    /// The longest a save may take. A restore gets the
    /// same limit.
    public var stateTransfer: Duration
    /// How long a run is idle before it goes on standby.
    public var standbyIdle: Duration
    /// How long the Desktop run lives after its last SSH connection
    /// closed. 30 minutes; a parameter so that a test need not wait.
    public var desktopIdle: Duration
    /// While the person holds the browser, the lock is sent to the
    /// guest again this often. The guest gives the lock back after 10 s with no message from
    /// the host. 3 s, so two heartbeats may be lost before the guest lets go.
    public var browserHeartbeat: Duration

    public init(
        helloReport: Duration = .seconds(60), readyWait: Duration = .seconds(60),
        stopGrace: Duration = .seconds(10), stateTransfer: Duration = .seconds(60),
        standbyIdle: Duration = StandbyClock.idleLimit,
        desktopIdle: Duration = .seconds(30 * 60), browserHeartbeat: Duration = .seconds(3)
    ) {
        self.browserHeartbeat = browserHeartbeat
        self.desktopIdle = desktopIdle
        self.standbyIdle = standbyIdle
        self.helloReport = helloReport
        self.readyWait = readyWait
        self.stopGrace = stopGrace
        self.stateTransfer = stateTransfer
    }
}
