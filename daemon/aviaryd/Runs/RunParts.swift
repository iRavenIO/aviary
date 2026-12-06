import AviaryChanges
import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Foundation

// The outside parts of the run coordinator (M2 plan task 13). The coordinator talks to each
// of them through one of these protocols, so a test can replace every one with a fake. The
// live conformances are in `LiveRunParts.swift`.

// MARK: Configuration

/// The configuration of one run, frozen when the run starts (spec 13.3, CF-11, CF-12). The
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
    /// `run.agent.skipPermissions`: the run adds the agent's `skipPermissionsArgs` (C18).
    public var skipPermissions: Bool
    /// `run.agent.model` and `run.agent.effort` as the file holds them (amendment C33). They are
    /// checked again against the agent's definition at launch; a value that fails is not passed.
    public var agentModel: String?
    public var agentEffort: String?
    /// `run.context.size` as the effective configuration holds it (amendment C45): `auto` or a
    /// decimal number of tokens. Nil means `auto`. It is checked again at launch against the
    /// configuration's range and the agent definition's `context.sizeRange`.
    public var contextSize: String?
    /// `run.agent.mcp.allow` as resolved (amendment C46): the MCP server names the run keeps.
    /// Nil: not set, Aviary adds nothing. Empty: no MCP server at all.
    public var mcpAllow: [String]?
    /// `mcp.servers.<name>.way` as resolved (amendment C71): the way of each Mac MCP server.
    /// A server not named here is `off`.
    public var mcpWays: [String: McpWay] = [:]
    /// `run.agent.signIn` as resolved (wave 14, ruling N6): the id of the sign-in way the run
    /// uses. Nil: the daemon picks by ruling N7 at the start.
    public var agentSignIn: String?
    /// `run.agent.hookSet` as resolved (stage 3, ruling S4): the name of the hook set to add,
    /// nil for `none` or not set. Not used yet.
    public var agentHookSet: String?
    /// `agents.<id>.enabled` of the run's agent as resolved (spec 5.16, review F7a S2). A run of
    /// an agent that is not enabled is refused before a run exists.
    public var agentEnabled: Bool
    /// `run.filesystem.vmLocal`: the folder names that stay on the VM's disk (spec 9.4).
    public var vmLocalNames: [String]
    /// `run.security.exclude`: extra patterns of files that never enter the workspace.
    public var exclude: [String]
    /// `run.filesystem.volumes`: further Mac folders, read-only in the VM (ruling L5).
    public var volumes: [String]
    /// The image section, `images.maxAgeDays` and the run's pin, frozen with the rest (CF-11).
    public var image: RunImageSettings
    /// The stored `effectiveConfig`, `configOrigins` and `configHash` columns.
    public var effectiveConfig: RecordJSON
    public var configOrigins: RecordJSON
    public var configHash: String
    /// `run.network` as resolved: the rules, `deny` and `allowPrivate` the run's gateway gets.
    public var network: ConfigRun.Network
    /// `run.ports` as parsed: the Mac port the daemon listens on and the guest port it reaches
    /// (ruling M1). Not part of the frozen hash beyond what `effectiveConfig` holds.
    public var ports: [PortForwardEntry]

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
        ports: [PortForwardEntry] = [], contextSize: String? = nil, mcpAllow: [String]? = nil,
        agentSignIn: String? = nil, agentHookSet: String? = nil, agentEnabled: Bool = true,
        mcpWays: [String: McpWay] = [:]
    ) {
        self.mcpWays = mcpWays
        self.agentEnabled = agentEnabled
        self.mcpAllow = mcpAllow
        self.agentSignIn = agentSignIn
        self.agentHookSet = agentHookSet
        self.contextSize = contextSize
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
    /// The version the run asks for (spec 8.8 step 1, "the run's pin"), when it asks for one.
    public var pinnedVersion: Int?
    /// `images.autoRebuild`: when false, an out of date base is used as it is (ruling K2). A
    /// missing base is built either way.
    public var autoRebuild: Bool
    /// The golden image tag the run asks for (premium plan, phase E, 1.13 step 1), when it asks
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

/// Resolves the effective configuration with the run-level overrides of the request (spec 13.3)
/// and freezes it. Throws `configInvalid` with the file, line and message.
public protocol RunConfigResolving: Sendable {
    func resolve(
        _ request: StartRunRequest, projectFolder: String
    ) async throws(AviaryError) -> FrozenRunConfig
}

/// Finds or creates the project of a folder (spec 3.2). `ProjectCreation` conforms.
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
    /// `run.agent.skipPermissions` is true (amendment C18).
    public var skipPermissionsArgs: [String]
    /// Variables the definition sets for the agent.
    public var environment: [String: String]
    /// The definition's `persist` entries (plan ruling T15): the `~/...` paths kept between
    /// runs. Empty for an agent that keeps nothing.
    public var persist: [String]
    /// The definition's `credentials`: how the agent reads the placeholder of each slot.
    public var credentials: [RunAgentCredential]
    /// The definition's own network rules, which every run of the agent gets (spec 12.1).
    public var rules: [GatewayRule]
    /// The definition's `launch.resumeArgs` (ruling E81), with `{session}` still in place.
    public var resumeArgs: [String]?
    /// The definition's `launch.continueArgs` (ruling E81).
    public var continueArgs: [String]?
    /// How the agent takes a model and an effort level (amendment C33).
    public var modelOptions: AgentModelOptions
    /// The definition's `context` block (amendment C45); nil when it has none.
    public var context: AgentDefinition.Context?
    /// Where the agent keeps its session files, from `launch.sessionLayout` (amendment C59).
    public var sessionLayout: AgentSessionFinder.Layout
    /// The definition's `launch.promptArgs` (amendment C69), with `{prompt}` still in place.
    /// Nil when the agent takes no task text this way.
    public var promptArgs: [String]?

    public init(
        displayName: String, argv: [String], environment: [String: String] = [:],
        persist: [String] = [], credentials: [RunAgentCredential] = [],
        rules: [GatewayRule] = [], skipPermissionsArgs: [String] = [],
        resumeArgs: [String]? = nil, continueArgs: [String]? = nil,
        modelOptions: AgentModelOptions = .none, context: AgentDefinition.Context? = nil,
        sessionLayout: AgentSessionFinder.Layout = .claudeProjects, promptArgs: [String]? = nil
    ) {
        self.promptArgs = promptArgs
        self.sessionLayout = sessionLayout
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
    /// The arguments that pass `prompt` (amendment C69): the definition's `promptArgs` with the
    /// text as the last element, right after `--`, through `AgentDefinition.Launch`'s own check.
    /// Nil when the definition names no `promptArgs` or the form or the text fails the check.
    public func promptArguments(_ prompt: RunPrompt) -> [String]? {
        guard let promptArgs else { return nil }
        return AgentDefinition.Launch(argv: [], promptArgs: promptArgs).promptArguments(prompt)
    }

    /// The arguments for `run.agent.model` and `run.agent.effort` (amendment C33), and one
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

extension RunAgentLaunch {
    /// What a run starts with for `run.context.size` (amendment C45).
    public struct ContextStart: Sendable, Equatable {
        /// The arguments that set the size; empty for `auto`.
        public var arguments: [String]
        /// The size the run started with: `auto` or the decimal number.
        public var size: String
        /// The tokens at which the agent compacts: the number, or for `auto` the definition's
        /// `autoCompact` for the run's model when it can be known. Nil when not known.
        public var compactAt: Int?
        /// A plain note when a size from the Global or Project level was not passed.
        public var note: String?
    }

    /// The arguments for the resolved `run.context.size`. `auto` (or nil) adds none. A number
    /// must pass the configuration's check (`ContextChecks.sizeProblem`) and lie in the
    /// definition's `context.sizeRange`; only the integer, formatted here, reaches the list.
    ///
    /// A number the agent cannot take (no `sizeArgs`, or outside its `sizeRange`) is refused
    /// when `fromRun` is true: the person asked for it for this run. From the Global or Project
    /// level it is a preference across agents, so it is not passed, the run starts with `auto`
    /// and says so in `note`, as amendment C33 does for the model.
    public func contextStart(size: String?, model: String?, fromRun: Bool) throws(AviaryError)
        -> ContextStart
    {
        let text = size ?? ContextChecks.auto
        if text == ContextChecks.auto { return autoContext(model: model, note: nil) }
        guard ContextChecks.sizeProblem(text) == nil, let tokens = ContextChecks.tokens(text) else {
            throw AviaryError(
                .configInvalid,
                message: "run.context.size must be auto or a number of tokens from "
                    + "\(ContextChecks.minimumSize) to \(ContextChecks.maximumSize).")
        }
        guard let context, context.sizeArgs != nil, let range = context.sizeRange else {
            if !fromRun {
                return autoContext(
                    model: model,
                    note: "\(displayName) takes no context size setting, so run.context.size is "
                        + "not passed.")
            }
            throw AviaryError(
                .invalidState,
                message: "\(displayName) has no context size setting, so run.context.size "
                    + "\(tokens) cannot be used. Set run.context.size to auto, or remove it.")
        }
        guard range.contains(tokens) else {
            if !fromRun {
                return autoContext(
                    model: model,
                    note: "\(displayName) takes a context size from \(range.lowerBound) to "
                        + "\(range.upperBound) tokens, so run.context.size \(tokens) is not "
                        + "passed.")
            }
            throw AviaryError(
                .invalidState,
                message: "\(displayName) takes a context size from \(range.lowerBound) to "
                    + "\(range.upperBound) tokens, so run.context.size \(tokens) cannot be used.")
        }
        guard let arguments = context.sizeArguments(tokens) else {
            throw AviaryError(
                .internal,
                message: "The definition of \(displayName) has a sizeArgs entry that is not "
                    + "safe to pass, so the run was not started.")
        }
        return ContextStart(arguments: arguments, size: String(tokens), compactAt: tokens)
    }

    private func autoContext(model: String?, note: String?) -> ContextStart {
        ContextStart(
            arguments: [], size: ContextChecks.auto,
            compactAt: context?.window(forModel: model)?.autoCompact, note: note)
    }
}

extension RunAgentLaunch {
    /// What a run starts with for `run.agent.mcp.allow` (amendment C46).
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
    /// filtered (`McpConfig.render`). An agent without `mcpArgs` refuses the start (review N5).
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
        // Review N5: fail closed. An agent that cannot be told its servers would load all of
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
    /// The JSON object of hook set `set` of agent `agentId`, from the app's resources
    /// (context plan, stage 3, ruling S4).
    func hookSet(agentId: String, set: String) throws(AviaryError) -> Data
}

extension RunAgentCatalog {
    /// A catalog that reads no hook set refuses every one.
    public func hookSet(agentId: String, set: String) throws(AviaryError) -> Data {
        throw AviaryError(
            .notFound, message: "The hook set \(set) of agent \(agentId) is not there.")
    }
}

/// One `credentials` entry of an agent definition (spec 12.1): the slot, and the variable that
/// carries its placeholder for each header form (survey G20).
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

        public init(
            id: String = "", title: String = "", environment: String, header: String,
            format: String, setup: AgentDefinition.SignInSetup = .paste, hint: String? = nil
        ) {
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
                hint: choice.hint)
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

    /// What the definition's `credentials` block gives (wave 14 ruling N1).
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

/// The network rules an agent definition names in `rules` (spec 12.1, plan ruling G23).
public enum AgentRules {
    /// Spec is silent on the size of a model API request. The model API takes requests of up
    /// to 32 MB, so the agent's own rules allow that much.
    public static let modelRequestBytes: Int64 = 32 * 1024 * 1024

    /// The rules of each rule id a definition may name (amendment C59). The table names
    /// providers, not agents. The request schema names one endpoint, so each endpoint has its
    /// own rule: `anthropic-messages` brings `anthropic-count-tokens` with it. Every rule is
    /// POST only, on port 443, with no WebSocket, a credential slot and a request schema.
    public static let table: [String: [GatewayRule]] = [
        "anthropic-messages": [
            model(
                id: "anthropic-messages", host: "api.anthropic.com", path: "/v1/messages",
                credential: "anthropic"),
            model(
                id: "anthropic-count-tokens", host: "api.anthropic.com",
                path: "/v1/messages/count_tokens", credential: "anthropic"),
        ],
        "openai-responses": [
            model(
                id: "openai-responses", host: "api.openai.com", path: "/v1/responses",
                credential: "openai")
        ],
    ]

    /// The decoder the gateway uses for each request schema that has one (amendment C59). A
    /// schema not listed here is checked but not decoded.
    public static let schemaDecoders: [String: String] = [
        "anthropic-messages": "anthropic-messages",
        "openai-responses": "openai-responses",
    ]

    /// The rules of the ids a definition names, in the order given. An id Aviary has no rule
    /// for is left out: `anthropic-account` waits for spike 3 (amendment B13).
    public static func builtIn(_ ids: [String]) -> [GatewayRule] {
        var rules: [GatewayRule] = []
        for id in ids where !rules.contains(where: { $0.id == id }) {
            guard let rows = table[id] else { continue }
            rules.append(contentsOf: rows.filter { row in !rules.contains { $0.id == row.id } })
        }
        return rules
    }

    /// Nil when `decoder` (a definition's `decoder`) names the decoder of every rule among
    /// `ids` whose schema has one, else the reason it does not (amendment C59). The gateway
    /// picks the decoder by schema, so a definition that names another one is a fault of the
    /// definition.
    public static func decoderProblem(decoder: String?, ruleIds ids: [String]) -> String? {
        for rule in builtIn(ids) {
            guard let schema = rule.schema, let wanted = schemaDecoders[schema] else { continue }
            guard decoder == wanted else {
                return "the rule \(rule.id) needs the decoder \(wanted), but the definition names "
                    + (decoder ?? "none")
            }
        }
        return nil
    }

    /// Refuses a definition whose `decoder` does not match its schema rules (amendment C59).
    public static func checkDecoder(_ definition: AgentDefinition) throws(AviaryError) {
        if let problem = decoderProblem(decoder: definition.decoder, ruleIds: definition.rules) {
            throw AviaryError(
                .internal,
                message: "The agent definition \(definition.id) is not valid: \(problem).")
        }
    }

    /// The credential slots whose key may ride only on a rule with this request schema (review
    /// F7a, S1; amendment C59). Without the schema the OpenAI key would open the whole API of
    /// the key's project to the VM: stored files, vector stores, server-side tools.
    public static let credentialSchemas: [String: String] = [
        "openai": "openai-responses"
    ]

    /// Refuses a rule that would attach a slot of `credentialSchemas` without that slot's
    /// schema (review F7a, S1). `where` names the rule for the message.
    static func checkCredentialSchema(
        _ rule: GatewayRule, where place: String
    ) throws(AviaryError) {
        guard let slot = rule.credential, let wanted = credentialSchemas[slot],
            rule.schema != wanted
        else { return }
        throw AviaryError(
            .configInvalid,
            message: "\(place) puts the \(slot) credential on a rule without the request schema "
                + "\(wanted). The \(slot) key may ride only on a rule with that schema. Remove "
                + "the credential from the rule, or add schema: \(wanted).")
    }

    /// The methods an opened rule names. A rule with no method takes only the default ones.
    static let everyMethod = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]

    /// The agent's own rules for `run.network.mode: open` (amendment C12, temporary). Each rule
    /// that names a schema or a credential is opened by itself and keeps its id: every method,
    /// every path, no request schema. It keeps the credential, so the secret is still put in by
    /// the gateway and never enters the VM. Nothing is folded, so the open set and the plain
    /// set always hold the same ids in the same order, which a live switch depends on (ruling
    /// E44).
    ///
    /// A rule whose credential slot needs a schema (`credentialSchemas`) is kept as it is: its
    /// key rides only on the schema's endpoint, also in open mode (review F7a, S1). The rest of
    /// that host is then reached like any other host in open mode, with no credential.
    public static func opened(_ rules: [GatewayRule]) -> [GatewayRule] {
        rules.map { rule in
            guard rule.schema != nil || rule.credential != nil else { return rule }
            if let slot = rule.credential, credentialSchemas[slot] != nil { return rule }
            var open = rule
            open.methods = everyMethod
            open.paths = []
            open.schema = nil
            return open
        }
    }

    private static func model(id: String, host: String, path: String, credential: String)
        -> GatewayRule
    {
        GatewayRule(
            id: id, host: host, port: 443, methods: ["POST"], paths: [path],
            credential: credential, maxRequestBytes: modelRequestBytes, websocket: false,
            schema: id)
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

/// What the run's gateway enforces, from the frozen `run.network` (spec 10.3, 10.4). It holds
/// the slot names the rules use, and only the secrets of `mcpCredentials`.
public struct RunNetworkPlan: Sendable, Equatable {
    public var mode: GatewayMode
    public var rules: [GatewayRule]
    public var deny: [String]
    public var allowPrivate: [String]
    /// The slots the rules name, each once, in the order of the rules.
    public var slots: [String]
    /// The agent's own rules for each mode, for a live switch (ruling E44).
    public var modeRules: GatewayModeRules
    /// `run.network.blockAddresses`, folded (amendment C42). The gateway's firewall blocks them.
    public var blockAddresses: [String]
    /// `run.network.blockCountries`, folded with its built-in default (amendment C42).
    public var blockCountries: [String]
    /// `run.network.tlsPassthrough`, folded: the bypass list (ruling M7). The gateway relays TLS
    /// to these hosts on port 443 unread.
    public var bypass: [String]
    /// The header credentials of the run's copied MCP servers (amendment C71). They hold
    /// secrets read from the Mac's files at the start; the gateway gets them at `prepare`.
    public var mcpCredentials = RunMcpCredentials()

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

    /// The plan of `network`. Ruling G1: the resolver has already dropped the rules `disable`
    /// names, and Allow adds a rule even when `disable` names its id, so `disable` is not read
    /// again here. A rule the gateway cannot take is refused with `configInvalid`.
    ///
    /// `agentRules` are the agent definition's own rules. They come first, `disable` cannot
    /// drop them, and a configuration rule may not take one of their ids.
    ///
    /// `mcp` holds the rules of the run's copied MCP servers and the Mac loopback ports of the
    /// connected ones (amendment C71, `HostMcpPlanner`). Its rules join the run's rules; mode
    /// `agent-mcp` lets only them, the agent's own rules and the ports through. With no MCP
    /// server the plan is as before.
    public static func make(
        _ network: ConfigRun.Network, agentRules: [GatewayRule] = [],
        mcp: (rules: [GatewayRule], loopbackPorts: [Int]) = ([], [])
    ) throws(AviaryError) -> RunNetworkPlan {
        // Amendment C12 (temporary): in open mode the agent's own rules are opened too.
        let modeRules = GatewayModeRules(
            allowlist: agentRules, open: AgentRules.opened(agentRules),
            mcp: GatewayMcp(ruleIds: mcp.rules.map(\.id), loopbackPorts: mcp.loopbackPorts))
        // Review F7a, S1: the agent's own rules of both modes, not only the one in force, since
        // a live switch (ruling E44) may put the other set in place.
        for rule in modeRules.allowlist + modeRules.open {
            try AgentRules.checkCredentialSchema(rule, where: "The agent's rule \(rule.id ?? "")")
        }
        let agentRules = network.mode == .open ? modeRules.open : modeRules.allowlist
        var rules: [GatewayRule] = agentRules
        var slots: [String] = []
        for slot in agentRules.compactMap(\.credential) where !slots.contains(slot) {
            slots.append(slot)
        }
        for (index, rule) in (network.allow ?? []).enumerated() {
            var plain = rule
            // Spec is silent: a configuration rule without an id gets `allow-<n>`, n from 1.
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
                    made, where: "Rule \(index + 1) of run.network.allow")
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
        return RunNetworkPlan(
            mode: Self.gatewayMode(network.mode), rules: rules,
            deny: network.deny ?? [], allowPrivate: network.allowPrivate ?? [], slots: slots,
            modeRules: modeRules, blockAddresses: network.blockAddresses ?? [],
            blockCountries: network.blockCountries ?? [], bypass: bypass)
    }
}

extension RunNetworkPlan {
    /// The gateway's mode for `run.network.mode`; absent is `allowlist`. `blocked` is amendment
    /// C65, `agent-mcp` amendment C71.
    static func gatewayMode(_ mode: ConfigNetworkMode?) -> GatewayMode {
        switch mode {
        case .open: .open
        case .blocked: .blocked
        case .agentMcp: .agentMcp
        case .allowlist, nil: .allowlist
        }
    }
}

/// The bypass list (ruling M7): a host on it is never ended by the gateway, so no credential
/// can be added to its traffic and no limit of a rule can hold there.
public enum BypassList {
    /// Refuses a pattern of one label after `*.` (review 3, A-L4), and every rule whose host a
    /// bypass pattern may match and that carries a credential or a limit (review 3, A-M1),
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
    /// A note for the run: an alert that blocked a request (ruling G5, C8). It names the kind,
    /// the host and the slot, never a secret or a placeholder.
    public var alert: @Sendable (String) -> Void
    /// A notice of the daemon for the run's trace, such as a linked sign-in that ends soon.
    public var notice: @Sendable (RunHostNotice) -> Void

    public init(
        stopped: @escaping @Sendable (String) -> Void,
        alert: @escaping @Sendable (String) -> Void,
        notice: @escaping @Sendable (RunHostNotice) -> Void = { _ in }
    ) {
        self.stopped = stopped
        self.alert = alert
        self.notice = notice
    }
}

/// The network gateways of runs (M3 plan task 15).
public protocol RunGateways: RunGatewayPushing {
    /// Reads the secrets of `plan.slots`, mints a placeholder for each and registers the plan,
    /// before the VM boots. Returns the variables that carry the placeholders. Throws
    /// `credentialMissing` naming the slot when a slot holds no secret. `signIn` is the run's
    /// `run.agent.signIn` (wave 14, ruling N6): for a slot the agent's credentials name, the
    /// sign-in way whose slot is read (`RunSignIn.pick`); nil picks by ruling N7.
    func prepare(
        _ plan: RunNetworkPlan, run: RunID, agentCredentials: [RunAgentCredential],
        signIn: String?, handlers: RunGatewayHandlers
    ) async throws(AviaryError) -> [String: String]
    /// The run CA certificate in PEM once the VM booted. Nil when this setup has no gateway;
    /// throws when the run should have one and its certificate is missing.
    func caCertificate(run: RunID) throws(AviaryError) -> String?
    /// The message of the run's gateway when it ended on its own.
    func stoppedMessage(run: RunID) -> String?
    /// Removes the plan, unbinds the records, releases the placeholders and stops the gateway
    /// if it still runs. Safe to repeat.
    func release(run: RunID) async
}

extension RunGateways {
    /// `prepare` with no `run.agent.signIn`: the way is picked by ruling N7.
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
    public init() {}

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

/// The image version a run boots (MC-13).
public struct RunImage: Sendable, Equatable {
    public var id: AnyImageID
    public var version: Int?
    public var digest: String?
    /// The sealed RAW disk to clone.
    public var disk: URL
    /// What the banner names instead of a whole-number version: a golden image's version text
    /// and tag (premium plan E4e). Nil for project and base images.
    public var label: String?

    public init(id: AnyImageID, version: Int?, digest: String?, disk: URL, label: String? = nil) {
        self.id = id
        self.version = version
        self.digest = digest
        self.disk = disk
        self.label = label
    }
}

/// What spec 8.8 step 1 and ruling R13 decide at run start.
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
    /// False when `image` is gone or being deleted, so a run that chose it must choose again
    /// (review 1 of W11-DAEMON-1, M1). A version that cannot be read counts as usable: the VM's
    /// clone then says what is wrong.
    func isUsable(_ image: RunImage) async -> Bool
}

extension RunImageSource {
    public func isUsable(_ image: RunImage) async -> Bool { true }
}

// MARK: Records

public protocol RunRecords: Sendable {
    func insert(_ run: Run) async throws(AviaryError)
    func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?
    ) async throws(AviaryError)
    func setVM(_ id: RunID, vm: VMID) async throws(AviaryError)
    func setImage(_ id: RunID, image: RunImage) async throws(AviaryError)
    func setExit(_ id: RunID, code: Int, endedAt: EpochMicroseconds) async throws(AviaryError)
    /// Records why a run failed. Spec is silent on the column: the live conformance writes it
    /// into `runs.stats` as `{"failureReason": ...}`.
    func setFailure(_ id: RunID, reason: String) async throws(AviaryError)
    func touchProject(_ id: String, at time: EpochMicroseconds) async throws(AviaryError)
    func activeRuns() async throws(AviaryError) -> [Run]
    /// The stored row of a run, or nil when there is none (ruling E81).
    func storedRun(_ id: RunID) async throws(AviaryError) -> Run?
    /// Records the id of the agent's own session, already checked (ruling E81).
    func setAgentSession(_ id: RunID, sessionId: String) async throws(AviaryError)
    /// Records a host lifecycle event of a run, `standby` or `wake` (E82), for the trace.
    func recordHostEvent(_ id: RunID, _ event: RunHostEvent) async throws(AviaryError)
    /// True when a run of the same project and agent was created after `run` (review M3).
    func hasNewerRun(than run: Run) async throws(AviaryError) -> Bool
    /// Records the notice that the Mac's copy of the run's folders changed (ruling L7).
    func recordMacCopyChange(_ id: RunID, _ change: MacCopyChange) async throws(AviaryError)
    /// Records a state of a forwarded port (ruling M1), already checked. Nothing of a
    /// forwarded connection is ever recorded.
    func recordPortForwardState(_ id: RunID, _ state: PortForwardState) async throws(AviaryError)
    /// Records a notice of the daemon about the run, for the trace.
    func recordHostNotice(_ id: RunID, _ notice: RunHostNotice) async throws(AviaryError)
}

extension RunRecords {
    /// A store that keeps no history knows no run, so no run can be resumed.
    public func storedRun(_ id: RunID) async throws(AviaryError) -> Run? { nil }
    public func setAgentSession(_ id: RunID, sessionId: String) async throws(AviaryError) {}
    /// A store that keeps no history keeps no event.
    public func recordHostEvent(_ id: RunID, _ event: RunHostEvent) async throws(AviaryError) {}
    /// Without a history nothing proves that `run` is the newest, so say there may be one.
    public func hasNewerRun(than run: Run) async throws(AviaryError) -> Bool { true }
    /// A store that keeps no history keeps no notice.
    public func recordMacCopyChange(_ id: RunID, _ change: MacCopyChange) async throws(AviaryError)
    {}
    /// A store that keeps no history keeps no port state.
    public func recordPortForwardState(_ id: RunID, _ state: PortForwardState)
        async throws(AviaryError)
    {}
    /// A store that keeps no history keeps no notice.
    public func recordHostNotice(_ id: RunID, _ notice: RunHostNotice) async throws(AviaryError) {}
}

/// A notice of the daemon about a run, a `system` event of the trace. Its text is fixed by the
/// daemon and never holds a secret.
public enum RunHostNotice: Sendable, Equatable {
    /// The linked Claude Code sign-in of this Mac ends soon and could not be read anew
    /// (premium plan ruling G5).
    case signInEndsSoon
    /// The agent's hook reported a new permission mode (amendment C66, tier 2). The value is
    /// one of a fixed list, so the summary holds no text of the agent's.
    case permissionMode(AgentLiveMode)
    /// The run reached `RunCoordinator.maxPermissionModeEvents`: further reported changes keep
    /// the live value but write no event (amendment C66, tier 2).
    case permissionModeUnrecorded

    /// The value of the event's `note` attribute.
    public var note: String {
        switch self {
        case .signInEndsSoon: "sign-in-ends-soon"
        case .permissionMode: "permission-mode"
        case .permissionModeUnrecorded: "permission-mode-unrecorded"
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

/// A host lifecycle event of a run (E82), next to the moves between Running and Paused.
public enum RunHostEvent: Sendable, Equatable {
    /// The run went on standby: idle for the limit, or paused by hand.
    case standby(byHand: Bool)
    /// The run went on standby because its context passed the act mark and `atAct` is
    /// `pause` (amendment C47).
    case standbyAtActMark
    /// The run woke from standby, and why.
    case wake(RunWakeCause)
    /// The run is ending and its VM could not be woken from standby, twice: the agent's state
    /// was not saved (W6-D8 review L2). The reason is ours, never the guest's.
    case wakeFailed(String)

    /// The value of the event's `event` attribute.
    public var name: String {
        switch self {
        case .standby, .standbyAtActMark: "standby"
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
        case .standbyAtActMark:
            "Standby: paused when the context passed the act mark"
        case .wake(let cause):
            "Wake: \(cause.text)"
        case .wakeFailed(let reason):
            "Wake failed, so the agent's state was not saved: \(reason)"
        }
    }
}

/// What woke a run from standby (E82).
public enum RunWakeCause: String, Sendable, Equatable {
    /// A terminal sent a frame (input, a resize or a signal).
    case input
    /// A terminal attached.
    case attach
    /// The run is being stopped.
    case stop
    /// The agent's turn began: a model request came from the VM (W6-D8 review M1).
    case turn
    /// A resume that passed its time limit took effect later (W6-D8 review L1).
    case lateResume

    var text: String {
        switch self {
        case .input: "input from a terminal"
        case .attach: "a terminal attached"
        case .stop: "the run is being stopped"
        case .turn: "the agent's turn began"
        case .lateResume: "a resume that was late took effect"
        }
    }
}

// MARK: Workspace

/// A project root that was opened and checked by identity (amendment A8). The VM manager calls
/// `verify()` again just before it makes the share.
public protocol RunProjectShare: VerifiedShareFolder {
    func close()
}

/// What a workspace build tells the banner.
public struct RunWorkspaceOutcome: Sendable, Equatable {
    /// Paths of dependency folders that stay empty in the workspace and live on the VM's disk.
    public var vmLocalFolders: [String]
    /// The number of secret files left out of the workspace.
    public var excludedCount: Int
    /// True when `.git` was a file, so the workspace has no git data (R11).
    public var gitDataRemoved: Bool
    /// The warning about tracked files that match an excluded pattern (amendment A5, plan
    /// ruling T7), or nil. It holds only the printable form of each path.
    public var trackedExcludedWarning: String?
    /// The further folders cloned into the share (ruling L5), for the run message.
    public var volumes: [RunVolume]
    /// The bytes the workspace build copied because the disk could not clone them, 0 when it
    /// cloned. The further folders share the copy limit with it (review M2).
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
    /// Opens the project root by identity and verifies it (A8, R9). Throws `shareRefused`.
    func openProject(path: String) throws(AviaryError) -> any RunProjectShare
    /// Opens `vms/<vm-id>/share/` and builds the workspace into it (spec 9.3, R10).
    func buildWorkspace(
        project: any RunProjectShare, run: RunID, vm: VMID, config: FrozenRunConfig
    ) async throws(AviaryError) -> RunWorkspaceOutcome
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
    /// The store of saved agent state (plan ruling T15), or nil when runs keep no state.
    var agentStates: AgentStateStore? { get }
    /// Checks the further folders `paths` (ruling L5) before the VM boots: the rules of the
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
    /// Deletes `vms/<vm-id>/share/volumes/` of a stopped VM whose folder is kept (review L6).
    /// A folder that is gone is fine.
    func discardVolumes(vm: VMID) async throws(AviaryError)
    /// The Mac folders of a run and their baseline copies, for the watcher of ruling L7: the
    /// project folder with `runs/<run-id>/baseline`, each further folder with its clone.
    func macCopyFolders(run: RunID, vm: VMID, projectPath: String, volumes: [RunVolume])
        -> [MacCopyFolder]
}

extension RunWorkspaces {
    public var agentStates: AgentStateStore? { nil }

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
    /// Opens the bulk channel for one restore or save (plan ruling T15).
    func openBulk(_ direction: GuestBulkDirection, persist: [String]) async throws(AviaryError)
    /// Sends `restoreState` or `collectState`; only while the matching transfer is open.
    func sendStateRequest(_ request: AgentStateRequest) async throws(AviaryError)
    /// Writes one restore frame to the guest.
    func writeBulk(_ frame: BulkFrame) async throws(AviaryError)
    /// The next checked save frame from the guest, or nil after the end frame and close.
    func readBulk() async throws(AviaryError) -> BulkFrame?
    /// Ends the open transfer, if any.
    func closeBulk() async
}

extension RunGuestChannels {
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
    /// The verified project root. The VM manager verifies it once more before it boots.
    public var share: any VerifiedShareFolder
    /// Told once when the start waits for memory (W6-D8 review M3). Must return at once.
    public var waitingForMemory: (@Sendable () -> Void)?

    public init(
        runId: RunID, image: RunImage, cpus: Int, memoryBytes: UInt64,
        share: any VerifiedShareFolder, waitingForMemory: (@Sendable () -> Void)? = nil
    ) {
        self.runId = runId
        self.image = image
        self.cpus = cpus
        self.memoryBytes = memoryBytes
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
    /// Starts a run VM with the share. The VM's folder must stay on disk after the VM stops, so
    /// the coordinator can move the workspace out of it first. The coordinator deletes it
    /// through `RunWorkspaces.discardVMFolder`.
    func start(_ request: RunVMStart) async throws(AviaryError) -> RunVMHandle
    /// Asks the guest to power off, waits 10 seconds, then stops it (spec 8.8 step 10).
    func stop(_ id: VMID) async throws(AviaryError) -> VMStopReason
    /// Returns when the VM has stopped. Has no time limit (B18).
    func waitUntilStopped(_ id: VMID) async
    /// Cleans up the VMs a dead daemon left (R12).
    func recoverAfterRestart() async throws(AviaryError) -> [VMID]
    /// E82: pauses the VM with the reason `standby`. A VM paused for another reason only gains
    /// it. Throws, with the VM running on, when the pause did not happen.
    func pauseStandby(_ id: VMID) async throws(AviaryError)
    /// E82: takes `standby` away. Returns true when the VM runs now, false when another reason
    /// (sleep, disk) keeps it paused. Throws, with the VM still on standby, when the resume
    /// failed.
    func resumeStandby(_ id: VMID) async throws(AviaryError) -> Bool
    /// The paused VMs with their reasons and the number of the last pause turn (W6-D8 review
    /// M2). Nil for a host that cannot tell.
    func pauseSnapshot() async -> VMPauseSnapshot?
}

extension RunVMHost {
    public func pauseSnapshot() async -> VMPauseSnapshot? { nil }

    /// A host with no standby refuses it, so the run stays awake.
    public func pauseStandby(_ id: VMID) async throws(AviaryError) {
        throw AviaryError(.invalidState, message: "This VM host has no standby.")
    }

    public func resumeStandby(_ id: VMID) async throws(AviaryError) -> Bool { true }
}

// MARK: Terminal relay

/// The relay between the clients' terminals and the guest's terminal channel (plan ruling T3).
/// `TerminalFanOut` conforms.
public protocol RunRelay: TerminalReceiver {
    func start()
    func close()
    func fail(_ reason: String)
    /// One more terminal: the client's end of a new socket pair. Throws `capacity` at the
    /// terminal limit and `invalidState` once the terminal has ended.
    func attach() throws(AviaryError) -> FileHandle
    /// The terminals attached now (review M2 of step 4).
    var terminalCount: Int { get }
    /// Amendment C47: the daemon types `frames` into the agent's terminal, with the check of
    /// `TerminalFanOut.type`. Nil when typed, else the plain reason.
    func typeCommand(_ frames: [[UInt8]]) async -> String?
    /// The daemon's typing that `typeCommand` sent started no model request: the turn it
    /// opened closes and the apply gate's claim is given back (review N7, amendment C66).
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

/// What a relay needs to know of its run: the run folder holds the recording (ruling T4), and
/// the first terminal size is the recording's first size.
public struct RunRelayContext: Sendable, Equatable {
    public var runId: RunID
    public var columns: Int
    public var rows: Int
    /// The run's standby gate (E82). Nil: the terminal never wakes a VM.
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
    /// Spec 8.8 step 7: after this long without `hello`, the coordinator reports "No response
    /// from the VM." It keeps waiting (B18).
    public var helloReport: Duration
    /// Spec is silent: how long the guest has to answer `configureRun`. The run fails after it.
    public var readyWait: Duration
    /// Spec 3.4: the wait after `signal TERM` before the VM is stopped.
    public var stopGrace: Duration
    /// Plan ruling T15: the longest a save may take. Spec is silent on a restore; it gets the
    /// same limit.
    public var stateTransfer: Duration
    /// E82: how long a run is idle before it goes on standby.
    public var standbyIdle: Duration

    public init(
        helloReport: Duration = .seconds(60), readyWait: Duration = .seconds(60),
        stopGrace: Duration = .seconds(10), stateTransfer: Duration = .seconds(60),
        standbyIdle: Duration = StandbyClock.idleLimit
    ) {
        self.standbyIdle = standbyIdle
        self.helloReport = helloReport
        self.readyWait = readyWait
        self.stopGrace = stopGrace
        self.stateTransfer = stateTransfer
    }
}

// MARK: Model Auto

/// The model the daemon picked at the start of a run with model `auto` (amendment C69), and
/// how. It names a model and a reason only, never task text.
public struct RunModelPick: Sendable, Equatable {
    /// One of the definition's models.
    public var model: String
    public var reason: ModelPickReason
    /// `localModel` only when the model on this Mac made the pick that is used.
    public var provider: AdviceProvider
    /// The local model's version when `provider` is `localModel`.
    public var modelVersion: String?
    /// The bytes sent to the local model, 0 for the rules.
    public var inputBytes: Int64
    public var durationMs: Int64

    public init(
        model: String, reason: ModelPickReason, provider: AdviceProvider = .rules,
        modelVersion: String? = nil, inputBytes: Int64 = 0, durationMs: Int64 = 0
    ) {
        self.model = model
        self.reason = reason
        self.provider = provider
        self.modelVersion = modelVersion
        self.inputBytes = inputBytes
        self.durationMs = durationMs
    }

    /// The `advisor` step of the pick: domain `model`, result `applied`.
    public var step: AdvisorStep {
        AdvisorStep(
            domain: .model, provider: provider,
            modelVersion: provider == .localModel ? modelVersion : nil, inputBytes: inputBytes,
            durationMs: durationMs, suggestionId: .modelAtStart, result: .applied, model: model,
            reason: reason)
    }
}

/// The daemon's part of model Auto: the pick from the project's history and the task text,
/// and the record of the pick. The live conformance reads the database and asks the model on
/// this Mac.
public protocol RunModelPicking: Sendable {
    /// The pick among `models`, the definition's list in its order, for a new run of
    /// `projectId` and `agentId`. `prompt` is given only when the run may ask the model on this
    /// Mac (`auto.provider = local-model`). Never throws: any failure gives the rule pick. A
    /// pick outside `models` is not used; the coordinator then takes the first model.
    /// `askModel` is false when only the rules may read the task text (`auto.provider =
    /// rules`); the design words of amendment C78 are a rule and read it either way.
    func pick(
        projectId: String, agentId: String, models: [String], prompt: RunPrompt?, askModel: Bool
    ) async -> RunModelPick?
    /// Writes the one `advisor` event of the pick in `run`. A failure is not thrown.
    func recordApplied(_ pick: RunModelPick, run: RunID) async
}

/// Model Auto at start (amendment C69): when to pick, and what the run records.
public enum ModelAuto {
    /// True when the run asks for the pick: `run.agent.model` is `auto`, or no level names a
    /// model and `auto.model` is `apply`. Spec is silent on `apply` without `auto`: it is read
    /// as the context domain's apply level, which acts only when no level sets a value.
    public static func asksForPick(model: String?, effectiveConfig: RecordJSON) -> Bool {
        if model == AutoModelChecks.autoValue { return true }
        return model == nil && level(of: effectiveConfig) == .apply
    }

    /// `auto.model` of a frozen configuration; `off` when absent or unknown.
    public static func level(of effectiveConfig: RecordJSON) -> AdviceLevel {
        guard case .object(let root) = effectiveConfig, case .object(let auto)? = root["auto"],
            case .string(let text)? = auto["model"]
        else { return .off }
        return AdviceLevel(rawValue: text) ?? .off
    }

    /// `auto.provider` of a frozen configuration; `rules` when absent or unknown.
    public static func provider(of effectiveConfig: RecordJSON) -> AdviceProvider {
        guard case .object(let root) = effectiveConfig, case .object(let auto)? = root["auto"],
            case .string(let text)? = auto["provider"]
        else { return .rules }
        return AdviceProvider(rawValue: text) ?? .rules
    }

    /// The tree `AutoModelChecks.refusals` reads: `run.agent.model` and `auto.model` only.
    public static func checkTree(model: String?, effectiveConfig: RecordJSON) -> ConfigNode {
        let mark = SourceMark(file: "", line: 1, column: 1)
        func node(_ entries: [(String, ConfigNode)]) -> ConfigNode {
            ConfigNode(
                .mapping(entries.map { ConfigNode.Entry(key: $0.0, keyMark: mark, value: $0.1) }),
                mark: mark)
        }
        func text(_ value: String) -> ConfigNode { ConfigNode(.string(value), mark: mark) }
        var top: [(String, ConfigNode)] = []
        if let model { top.append(("run", node([("agent", node([("model", text(model))]))]))) }
        if case .object(let root) = effectiveConfig, case .object(let auto)? = root["auto"],
            case .string(let level)? = auto["model"]
        {
            top.append(("auto", node([("model", text(level))])))
        }
        return node(top)
    }

    /// The model a stored run ran with: the pick in `runs.stats.model`, else `run.agent.model`
    /// of its frozen configuration when that names a model. Nil when neither is known or the
    /// value fails the model check.
    public static func recordedModel(of run: Run) -> String? {
        if case .object(let stats)? = run.stats, case .object(let model)? = stats["model"],
            case .string(let name)? = model["name"]
        {
            return AgentModelValue.isValid(name) ? name : nil
        }
        guard case .object(let root)? = run.effectiveConfig,
            case .object(let section)? = root["run"], case .object(let agent)? = section["agent"],
            case .string(let name)? = agent["model"], name != AutoModelChecks.autoValue,
            AgentModelValue.isValid(name)
        else { return nil }
        return name
    }

    /// `runs.stats.model`: the model picked and why.
    public static func stats(_ pick: RunModelPick) -> RecordJSON {
        .object(["name": .string(pick.model), "reason": .string(pick.reason.rawValue)])
    }
}
