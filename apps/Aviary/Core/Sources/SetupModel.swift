import AviaryKit
import Foundation
import Observation

/// The steps of the first-launch setup (plan M6b, ruling P6; owner's review of 6 December 2026,
/// B2): what a drag-and-drop install cannot do by itself.
public enum SetupStepID: String, Sendable, CaseIterable, Equatable {
    /// The background service is registered and answers.
    case service
    /// The `aviary` command in the terminal: the shims and the PATH block.
    case command
    /// The Linux base image, with the picker of B3.
    case baseImage
    /// Sign in to an agent; may be skipped.
    case signIn
}

/// Where a step stands.
public enum SetupStepState: Sendable, Equatable {
    case done
    /// Aviary is working on it.
    case doing
    /// It failed; the text is the reason.
    case failed(String)
    /// It waits for the person.
    case toDo
    /// The person skipped it; Settings or Setup can do it later.
    case skipped
}

/// What completes a step.
public enum SetupAction: Sendable, Equatable {
    /// Nothing to do but wait; the text of the step says so.
    case none
    /// Ask the background service again.
    case retryService
    /// Write the shims and the block (only after the person presses the button).
    case installCommand
    /// Build the base image chosen in the picker.
    case buildBaseImage
    /// The sign-in ways of the chosen agent.
    case signIn
}

/// One step: a state, one sentence and the action.
public struct SetupStep: Sendable, Equatable, Identifiable {
    public var id: SetupStepID
    public var title: String
    public var state: SetupStepState
    public var sentence: String
    public var action: SetupAction
    /// True when the step may be skipped.
    public var canSkip = false
    /// True when the step could not be checked (a failed call).
    public var couldNotCheck = false

    /// Done or skipped: the step does not hold the setup open.
    public var done: Bool { state == .done || state == .skipped }
}

/// An agent the person can pick in Setup: the `id`, `name`, credential slots and pinned
/// version of a definition.
public struct SetupAgent: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    /// The `slot` of each entry of the definition's `credentials`, in order. A stored secret in
    /// one of them completes the sign-in step when the daemon cannot list ways.
    public var slots: [String]
    /// The definition's `install.version`, nil when it has none.
    public var version: String?
    public init(id: String, title: String, slots: [String] = [], version: String? = nil) {
        self.id = id
        self.title = title
        self.slots = slots
        self.version = version
    }
}

/// The command step's inputs.
public struct CommandStepInput: Sendable, Equatable {
    /// False when the app has no wrapper to point the shims at.
    public var available: Bool
    public var installed: Bool
    public var installing = false
    public var error: String?
    public var skipped = false
    /// The startup file, with `~`, such as `~/.zshrc`.
    public var startupFile: String
    public init(
        available: Bool, installed: Bool, installing: Bool = false, error: String? = nil,
        skipped: Bool = false, startupFile: String = "~/.zshrc"
    ) {
        self.available = available
        self.installed = installed
        self.installing = installing
        self.error = error
        self.skipped = skipped
        self.startupFile = startupFile
    }
}

/// The steps a new Mac needs before the first run (ruling P6, B2). `steps(...)` is pure over its
/// inputs. The model reads the app model for the service and the base image, asks the daemon
/// for the credentials, and asks `CommandSetup` about the command. Every path comes in through
/// the initialiser, so tests use a temporary folder.
@MainActor @Observable
public final class SetupModel {
    /// The default agent of the catalog. Every other default agent id of the app
    /// (`AppModel.baseFallbackAgent`, `CredentialsModel`) comes from here.
    nonisolated public static let agentId = "claude-code"

    /// The UserDefaults key of the chosen agent's id. Spec is silent: the app has no setting
    /// for a default agent of new runs and the daemon has no call for one, so the choice
    /// lives in the app's own preferences.
    nonisolated public static let chosenAgentKey = "aviary.setup.agent"
    /// The UserDefaults key of the "Do not show at launch" choice. A Bool, not a secret.
    nonisolated public static let hideAtLaunchKey = "aviary.setup.hideAtLaunch"
    /// Set once every step was done or skipped (`LaunchRule`). A Bool.
    nonisolated public static let finishedKey = "aviary.setup.finished"
    /// The person skipped the command step. A Bool.
    nonisolated public static let commandSkippedKey = "aviary.setup.commandSkipped"
    /// The person skipped the sign-in step. A Bool.
    nonisolated public static let signInSkippedKey = "aviary.setup.signInSkipped"

    /// The agents Setup lists. Never empty.
    public let agents: [SetupAgent]
    /// The agent the person chose, or nil before a choice.
    public private(set) var chosenAgentId: String?
    /// The agent the picker shows as selected: the choice, else the recommended one.
    public var selectedAgentId: String

    /// Whether the shims and the block are in place, from the last `refresh`.
    public private(set) var commandInstalled = false
    /// True while the installer writes.
    public private(set) var commandInstalling = false
    /// The installer's reason when it failed last.
    public private(set) var commandError: String?
    /// The installer's plan: which file gets which lines. Nil before it was read.
    public private(set) var commandPlan: [CommandSetup.Change]?
    public private(set) var commandSkipped: Bool
    public private(set) var signInSkipped: Bool
    /// The slots from the last good `refresh`; nil before one.
    public private(set) var credentials: [CredentialSummary]?
    /// The agent's sign-in ways from the last good `refresh`; nil before one, and nil when the
    /// client cannot list ways.
    public private(set) var ways: SignInWaysReply?
    /// True when the last credential call failed.
    public private(set) var credentialCheckFailed = false
    /// True while `refresh` runs (premium plan ruling G9: a check shows that it is working).
    public private(set) var isChecking = false
    @ObservationIgnored private var runningChecks = 0

    @ObservationIgnored public let app: AppModel
    @ObservationIgnored private let client: (any CredentialsClient)?
    @ObservationIgnored private let waysClient: (any SignInWaysClient)?
    @ObservationIgnored public let command: CommandSetup?
    @ObservationIgnored private let defaults: UserDefaults

    /// - Parameters:
    ///   - app: the model that knows the service and the images.
    ///   - client: the credential calls, or nil when the app has no daemon to ask.
    ///   - command: the command step's installer, or nil when the app has no wrapper.
    ///   - agents: the agents to list; the built-in definitions by default.
    ///   - defaults: where the choices are kept.
    public init(
        app: AppModel, client: (any CredentialsClient)?, command: CommandSetup?,
        agents: [SetupAgent] = SetupModel.builtInAgents(), defaults: UserDefaults = .standard
    ) {
        self.agents = agents.isEmpty ? Self.fallbackAgents : agents
        self.defaults = defaults
        let kept = defaults.string(forKey: Self.chosenAgentKey)
        let known = self.agents.contains { $0.id == kept } ? kept : nil
        self.chosenAgentId = known
        self.selectedAgentId =
            known ?? BaseImageChoice.defaultId(
                BaseImageChoice.choices(agents: self.agents, recommendedId: nil))
            ?? self.agents[0].id
        self.commandSkipped = defaults.bool(forKey: Self.commandSkippedKey)
        self.signInSkipped = defaults.bool(forKey: Self.signInSkippedKey)
        self.app = app
        if let known { app.agentId = known }
        self.client = client
        self.waysClient = client as? any SignInWaysClient
        self.command = command
    }

    /// The agent steps after the choice work for: the choice, else the built-in default.
    public var activeAgentId: String { chosenAgentId ?? Self.agentId }

    /// The base images the picker offers, the chosen agent's recommended.
    public var baseChoices: [BaseImageChoice] {
        BaseImageChoice.choices(agents: agents, recommendedId: chosenAgentId)
    }

    /// Keeps the selected agent as the choice.
    public func useSelectedAgent() {
        guard agents.contains(where: { $0.id == selectedAgentId }) else { return }
        chosenAgentId = selectedAgentId
        defaults.set(selectedAgentId, forKey: Self.chosenAgentKey)
        app.agentId = selectedAgentId
        ways = nil
    }

    /// Step 3: keeps the selected agent and builds its base image.
    public func buildSelectedBase() async {
        useSelectedAgent()
        await app.buildBase(agentId: selectedAgentId)
        await refresh()
    }

    /// Step 1: asks the background service again.
    public func retryService() async {
        await app.retryService()
        await refresh()
    }

    /// Step 2: writes the shims and the block, through the app's own installer.
    public func installCommand() async {
        guard let command, !commandInstalling else { return }
        commandInstalling = true
        commandError = nil
        do {
            try await command.install()
            commandSkipped = false
            defaults.set(false, forKey: Self.commandSkippedKey)
        } catch {
            commandError = (error as? CommandSetupError)?.sentence ?? "\(error)"
        }
        commandInstalling = false
        await refresh()
    }

    public func skipCommand() {
        commandSkipped = true
        defaults.set(true, forKey: Self.commandSkippedKey)
        noteFinished()
    }

    public func skipSignIn() {
        signInSkipped = true
        defaults.set(true, forKey: Self.signInSkippedKey)
        noteFinished()
    }

    /// The steps now.
    public var steps: [SetupStep] {
        Self.steps(
            agent: agents.first { $0.id == activeAgentId },
            service: app.service, baseImage: app.baseImage, isBuilding: app.isBuilding,
            buildError: app.baseBuildError,
            command: CommandStepInput(
                available: command != nil, installed: commandInstalled,
                installing: commandInstalling, error: commandError, skipped: commandSkipped,
                startupFile: command?.startupFileShown ?? "~/.zshrc"),
            credentials: credentials, credentialCheckFailed: credentialCheckFailed,
            signInSkipped: signInSkipped, ways: ways)
    }

    /// The credential model of the sign-in step: the same client and agent as the step's own
    /// check.
    public func makeCredentialsModel() -> CredentialsModel {
        CredentialsModel(client: client, agentId: activeAgentId)
    }

    /// Whether every step is done or skipped.
    public var allDone: Bool { steps.allSatisfy(\.done) }

    /// Reads the choices again, looks at the command, and asks the daemon for the slots.
    public func refresh() async {
        // A count, so a check that ends while another one runs does not clear the flag.
        runningChecks += 1
        isChecking = true
        defer {
            runningChecks -= 1
            isChecking = runningChecks > 0
            noteFinished()
        }
        // The Images page may have kept a choice meanwhile.
        if let kept = defaults.string(forKey: Self.chosenAgentKey), kept != chosenAgentId,
            agents.contains(where: { $0.id == kept })
        {
            chosenAgentId = kept
            selectedAgentId = kept
        }
        if let command {
            commandInstalled = command.isInstalled()
            if !commandInstalled, commandPlan == nil {
                commandPlan = try? await command.plan()
            }
        }
        guard let client, app.service.isRunning else { return }
        do {
            credentials = try await client.listCredentials()
            if let waysClient {
                ways = try await waysClient.signInWays(SignInWaysRequest(agentId: activeAgentId))
            }
            credentialCheckFailed = false
        } catch {
            credentialCheckFailed = true
        }
    }

    /// Keeps "finished" once every step is done or skipped, for the launch rule.
    private func noteFinished() {
        if allDone { defaults.set(true, forKey: Self.finishedKey) }
    }

    // MARK: Pure parts

    /// The steps for the given inputs, in the order of `SetupStepID`. `agent` is the agent the
    /// sign-in step is for.
    nonisolated public static func steps(
        agent: SetupAgent? = nil, service: ServiceState, baseImage: ImageSummary?,
        isBuilding: Bool = false, buildError: String? = nil, command: CommandStepInput,
        credentials: [CredentialSummary]?, credentialCheckFailed: Bool = false,
        signInSkipped: Bool = false, ways: SignInWaysReply? = nil
    ) -> [SetupStep] {
        [
            serviceStep(service),
            commandStep(command),
            baseImageStep(baseImage, isBuilding: isBuilding, buildError: buildError),
            signInStep(
                agent: agent, credentials: credentials, failed: credentialCheckFailed,
                skipped: signInSkipped, ways: ways),
        ]
    }

    nonisolated static func serviceStep(_ service: ServiceState) -> SetupStep {
        let title = "Background service"
        switch service {
        case .running:
            return SetupStep(
                id: .service, title: title, state: .done,
                sentence: "Aviary's background service answers.", action: .none)
        case .starting, .building:
            return SetupStep(
                id: .service, title: title, state: .doing,
                sentence: "Starting Aviary's background service.", action: .none)
        case .unreachable(let why):
            // From a disk image there is nothing to try again: the app must move first.
            let moving = why == InstallLocation.dragSentence
            return SetupStep(
                id: .service, title: title, state: .failed(why),
                sentence: moving ? why : "The background service does not answer.",
                action: moving ? .none : .retryService)
        }
    }

    nonisolated static func commandStep(_ input: CommandStepInput) -> SetupStep {
        let title = "The aviary command in Terminal"
        if input.installed {
            return SetupStep(
                id: .command, title: title, state: .done,
                sentence: "Open a new Terminal window to use aviary.", action: .none)
        }
        if input.installing {
            return SetupStep(
                id: .command, title: title, state: .doing,
                sentence: "Adding the aviary command.", action: .none)
        }
        if !input.available {
            return SetupStep(
                id: .command, title: title, state: input.skipped ? .skipped : .toDo,
                sentence: "This copy of Aviary cannot add the command.", action: .none,
                canSkip: !input.skipped)
        }
        if let error = input.error {
            return SetupStep(
                id: .command, title: title, state: .failed(error),
                sentence: "Aviary could not add the command.", action: .installCommand,
                canSkip: true)
        }
        return SetupStep(
            id: .command, title: title, state: input.skipped ? .skipped : .toDo,
            sentence: "Aviary adds a short block to \(input.startupFile) that puts the folder "
                + "~/.aviary/bin on your PATH, and puts the aviary command in that folder.",
            action: .installCommand, canSkip: !input.skipped)
    }

    nonisolated static func baseImageStep(
        _ base: ImageSummary?, isBuilding: Bool, buildError: String?
    ) -> SetupStep {
        let title = "Linux base image"
        if isBuilding || base?.status == .building {
            return SetupStep(
                id: .baseImage, title: title, state: .doing,
                sentence: "The base image is building. This takes a few minutes.", action: .none)
        }
        switch base?.status {
        case .ready, .outdated, .inUse:
            return SetupStep(
                id: .baseImage, title: title, state: .done,
                sentence: "Runs can start from the base image.", action: .none)
        default:
            break
        }
        if let buildError {
            return SetupStep(
                id: .baseImage, title: title, state: .failed(buildError),
                sentence: "The base image was not built.", action: .buildBaseImage)
        }
        if base?.status == .buildFailed {
            return SetupStep(
                id: .baseImage, title: title, state: .failed("The last build failed."),
                sentence: "The base image was not built.", action: .buildBaseImage)
        }
        return SetupStep(
            id: .baseImage, title: title, state: .toDo,
            sentence: "Runs start from a Linux base image. Choose one and build it.",
            action: .buildBaseImage)
    }

    nonisolated static func signInStep(
        agent: SetupAgent?, credentials: [CredentialSummary]?, failed: Bool, skipped: Bool,
        ways: SignInWaysReply?
    ) -> SetupStep {
        // With the daemon's ways, the step is done when a run has a way it can take (ruling N7).
        // Without them (a client that cannot list ways) a bare slot of the agent counts.
        let slots = Set(agent?.slots ?? fallbackAgents[0].slots)
        let bareSlotStored =
            credentials?.contains { slots.contains($0.slot) && $0.hasSecret } ?? false
        let stored = ways.map { $0.current != nil } ?? bareSlotStored
        let name = agent?.title ?? fallbackAgents[0].title
        let title = "Sign in to \(name)"
        if stored {
            let current = ways.flatMap { reply in
                reply.ways.first { $0.id == reply.current }?.title
            }
            return SetupStep(
                id: .signIn, title: title, state: .done,
                sentence: current.map { "You can sign in with \($0)." }
                    ?? "A credential is stored.",
                action: .none)
        }
        if skipped {
            return SetupStep(
                id: .signIn, title: title, state: .skipped,
                sentence: "Skipped. You can sign in later in Settings.", action: .signIn)
        }
        if failed {
            return SetupStep(
                id: .signIn, title: title,
                state: .failed("The background service did not answer the question."),
                sentence: "Could not check the sign-in.", action: .signIn, canSkip: true,
                couldNotCheck: true)
        }
        let titles = ways.map { $0.ways.map(\.title) } ?? []
        let named = titles.isEmpty ? "a way to sign in" : joined(titles)
        return SetupStep(
            id: .signIn, title: title, state: .toDo,
            sentence: "Set up \(named) so runs can use \(name).", action: .signIn, canSkip: true)
    }

    nonisolated private static let fallbackAgents = [
        SetupAgent(id: agentId, title: "Claude Code", slots: ["anthropic"])
    ]

    /// The agent new windows start with: the kept choice when the catalog knows it, else the
    /// catalog's default agent.
    nonisolated public static func defaultAgentId(
        defaults: UserDefaults = .standard, agents: [SetupAgent] = builtInAgents()
    ) -> String {
        let kept = defaults.string(forKey: chosenAgentKey)
        return agents.contains { $0.id == kept } ? (kept ?? agentId) : agentId
    }

    /// The agents of the definitions in the app's bundle (`Contents/Resources/agents`), by file
    /// name, each with its credential slots and pinned version; the Claude Code entry when the
    /// folder cannot be read.
    nonisolated public static func builtInAgents(
        folder: URL? = Bundle.main.resourceURL?.appendingPathComponent("agents")
    ) -> [SetupAgent] {
        guard let folder,
            let files = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)
        else { return fallbackAgents }
        let found: [SetupAgent] =
            files
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { file in
                guard let data = try? Data(contentsOf: file),
                    let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                    let id = top["id"] as? String, let name = top["name"] as? String
                else { return nil }
                let entries = top["credentials"] as? [Any] ?? []
                let slots = entries.compactMap { ($0 as? [String: Any])?["slot"] as? String }
                let version = (top["install"] as? [String: Any])?["version"] as? String
                return SetupAgent(id: id, title: name, slots: slots, version: version)
            }
        return found.isEmpty ? fallbackAgents : found
    }

    /// "A", "A or B", "A, B or C".
    nonisolated static func joined(_ titles: [String]) -> String {
        guard let last = titles.last, titles.count > 1 else { return titles.first ?? "" }
        return titles.dropLast().joined(separator: ", ") + " or " + last
    }
}
