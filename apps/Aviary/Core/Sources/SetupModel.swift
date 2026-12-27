import AviaryKit
import Foundation
import Observation

/// The steps of the first-launch setup: what a drag-and-drop install cannot do by itself. Setup builds no image (first test
/// fixes): the first run of an agent builds that agent's image.
public enum SetupStepID: String, Sendable, CaseIterable, Equatable {
    /// The background service is registered and answers.
    case service
    /// The `aviary` command in the terminal: the shims and the PATH block.
    case command
    /// Connect agents: one, several or none; may be skipped.
    case signIn
    /// The offer of an account at the server; may be skipped. Always last.
    case account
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
    /// The list of agents to connect, each with its sign-in ways.
    case signIn
    /// The account page in the browser, and signing in where the app can.
    case account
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
    /// Why the step is there, when that depends on what the app knows; else the window's words.
    public var why: String? = nil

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
    public var error: String? {
        didSet { AppLog.showed(error, on: "SetupModel") }
    }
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

/// The account step's inputs.
public struct AccountStepInput: Sendable, Equatable {
    public var invite: AccountInvite
    public var signedInName: String?
    /// The person opened the account page from this Setup.
    public var pageOpened: Bool
    public var skipped: Bool
    public init(
        invite: AccountInvite = AccountInvite(server: nil, problem: nil, required: false),
        signedInName: String? = nil, pageOpened: Bool = false, skipped: Bool = false
    ) {
        self.invite = invite
        self.signedInName = signedInName
        self.pageOpened = pageOpened
        self.skipped = skipped
    }
}

/// The steps a new Mac needs before the first run. `steps(...)` is pure over its
/// inputs. The model reads the app model for the service, asks the daemon
/// for the credentials, and asks `CommandSetup` about the command. Every path comes in through
/// the initialiser, so tests use a temporary folder.
@MainActor @Observable
public final class SetupModel {
    /// The default agent of the catalog. Every other default agent id of the app
    /// (`AppModel.baseFallbackAgent`, `CredentialsModel`) comes from here.
    nonisolated public static let agentId = "claude-code"

    /// The UserDefaults key of the chosen agent's id. The app has no setting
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
    /// The person skipped the account step. A Bool.
    nonisolated public static let accountSkippedKey = "aviary.setup.accountSkipped"

    /// The agents Setup lists. Never empty.
    public let agents: [SetupAgent]
    /// The agent new runs use, or nil before a choice.
    public private(set) var chosenAgentId: String?
    /// The agent `useSelectedAgent` keeps: the choice, else the recommended one.
    public var selectedAgentId: String
    /// The agent whose sign-in ways the "Connect agents" step shows. Nil until
    /// the person picks one (no agent is selected at first),
    /// and separate from the agent new runs use: connecting an agent does not pick it.
    public private(set) var signInAgentId: String?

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
    public private(set) var accountSkipped: Bool
    /// Set when the account page was opened; not kept beyond this launch.
    public private(set) var accountPageOpened = false
    /// The slots from the last good `refresh`; nil before one.
    public private(set) var credentials: [CredentialSummary]?
    /// Each agent's sign-in ways from the last good `refresh`, by agent id; empty before one and
    /// when the client cannot list ways.
    public private(set) var waysByAgent: [String: SignInWaysReply] = [:]
    /// True when the last credential call failed.
    public private(set) var credentialCheckFailed = false
    /// True while `refresh` runs (a check shows that it is working).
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
        self.accountSkipped = defaults.bool(forKey: Self.accountSkippedKey)
        self.app = app
        self.signInAgentId = nil
        if let known { app.agentId = known }
        self.client = client
        self.waysClient = client as? any SignInWaysClient
        self.command = command
    }

    /// The agent steps after the choice work for: the choice, else the built-in default.
    public var activeAgentId: String { chosenAgentId ?? Self.agentId }

    /// Keeps the selected agent as the agent new runs use.
    public func useSelectedAgent() {
        guard agents.contains(where: { $0.id == selectedAgentId }) else { return }
        chosenAgentId = selectedAgentId
        defaults.set(selectedAgentId, forKey: Self.chosenAgentKey)
        app.agentId = selectedAgentId
    }

    /// The "Connect agents" step shows the sign-in ways of `agentId`. An unknown id does nothing.
    public func pickSignInAgent(_ agentId: String) {
        guard agents.contains(where: { $0.id == agentId }) else { return }
        signInAgentId = agentId
    }

    /// The sign-in ways of the agent the step shows, from the last good `refresh`; nil while no
    /// agent is picked.
    public var ways: SignInWaysReply? { signInAgentId.flatMap { waysByAgent[$0] } }

    /// Whether the agent has a way a run can take: the daemon's current way, else (a client that
    /// cannot list ways) a stored secret in one of the agent's slots.
    public func isConnected(_ agentId: String) -> Bool {
        Self.isConnected(
            agents.first { $0.id == agentId }, credentials: credentials,
            ways: waysByAgent[agentId])
    }

    /// The connected agents, in catalog order: each shows a done mark.
    public var connectedAgentIds: [String] { agents.map(\.id).filter(isConnected) }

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
            commandError = (error as? CommandSetupError)?.sentence ?? ErrorText.plain(error)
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
            agents: agents, service: app.service,
            command: CommandStepInput(
                available: command != nil, installed: commandInstalled,
                installing: commandInstalling, error: commandError, skipped: commandSkipped,
                startupFile: command?.startupFileShown ?? "~/.zshrc"),
            credentials: credentials, credentialCheckFailed: credentialCheckFailed,
            signInSkipped: signInSkipped, ways: waysByAgent,
            account: AccountStepInput(
                invite: accountInvite, signedInName: app.account?.signedInName,
                pageOpened: accountPageOpened, skipped: accountSkipped))
    }

    public var accountInvite: AccountInvite {
        app.account?.invite
            ?? AccountInvite(
                server: nil, problem: "Aviary's background service is not available.",
                required: false)
    }

    public func skipAccount() {
        accountSkipped = true
        defaults.set(true, forKey: Self.accountSkippedKey)
        noteFinished()
    }

    public func openedAccountPage() {
        accountPageOpened = true
        noteFinished()
    }

    /// The credential model of the "Connect agents" step: the same client as the step's own
    /// check, for the agent the step shows. While no agent is picked it is made for the agent
    /// new runs use, but the step does not show its ways.
    public func makeCredentialsModel() -> CredentialsModel {
        CredentialsModel(client: client, agentId: signInAgentId ?? activeAgentId)
    }

    /// The model of the "Use Aviary from Claude Desktop" step. `home` is the
    /// folder whose `.ssh` and `.aviary` it changes; `executable` is the `aviary` program.
    public func makeDesktopStepModel(home: String, executable: String?) -> DesktopStepModel {
        DesktopStepModel(
            setup: DesktopSSHSetup(home: home), client: client as? any DesktopClient,
            executable: executable)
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
        defer { chooseAConnectedAgent() }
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
                var read: [String: SignInWaysReply] = [:]
                for agent in agents {
                    read[agent.id] = try await waysClient.signInWays(
                        SignInWaysRequest(agentId: agent.id))
                }
                waysByAgent = read
            }
            credentialCheckFailed = false
        } catch {
            credentialCheckFailed = true
        }
    }

    /// Before any choice, when the default agent is not connected but another
    /// one is, new runs use the first connected agent, so a first run does not start an agent
    /// that cannot sign in. A kept choice is never changed.
    private func chooseAConnectedAgent() {
        guard chosenAgentId == nil, !isConnected(activeAgentId),
            let first = connectedAgentIds.first
        else { return }
        selectedAgentId = first
        useSelectedAgent()
    }

    /// Keeps "finished" once every step is done or skipped, for the launch rule.
    private func noteFinished() {
        if allDone { defaults.set(true, forKey: Self.finishedKey) }
    }

    // MARK: Pure parts

    /// The steps for the given inputs, in the order of `SetupStepID`. `agents` are the agents
    /// the "Connect agents" step lists (the catalog's default agent when nil or empty); `ways`
    /// holds each agent's sign-in ways by agent id.
    nonisolated public static func steps(
        agents: [SetupAgent]? = nil, service: ServiceState, command: CommandStepInput,
        credentials: [CredentialSummary]?, credentialCheckFailed: Bool = false,
        signInSkipped: Bool = false, ways: [String: SignInWaysReply] = [:],
        account: AccountStepInput = AccountStepInput()
    ) -> [SetupStep] {
        [
            serviceStep(service),
            commandStep(command),
            connectStep(
                agents: agents ?? [], credentials: credentials, failed: credentialCheckFailed,
                skipped: signInSkipped, ways: ways),
            accountStep(account),
        ]
    }

    nonisolated static func accountStep(_ input: AccountStepInput) -> SetupStep {
        let required = input.invite.required
        let state: SetupStepState
        var sentence: String
        if let name = input.signedInName {
            state = .done
            sentence = name.isEmpty ? "You are signed in." : "Signed in as \(name)."
        } else if input.pageOpened {
            state = .done
            sentence = AccountInvite.pageOpened
        } else if input.skipped, !required {
            state = .skipped
            sentence = "Skipped. You can make an account later in Settings, Account."
        } else {
            state = .toDo
            sentence = "You make the account in your browser."
        }
        if required, input.signedInName == nil {
            sentence = AccountText.signInRequired + (input.pageOpened ? " " + sentence : "")
        }
        return SetupStep(
            id: .account, title: input.invite.title, state: state, sentence: sentence,
            action: input.signedInName == nil ? .account : .none,
            canSkip: !required && state == .toDo, why: input.invite.about)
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

    /// The line that says where the image is built now that Setup builds none.
    nonisolated public static let imageLine =
        "The first run of an agent builds its Linux image. This takes a few minutes."

    /// Whether `agent` has a way a run can take. With the daemon's ways, a current way counts; without them a stored secret in one of the agent's slots counts.
    nonisolated static func isConnected(
        _ agent: SetupAgent?, credentials: [CredentialSummary]?, ways: SignInWaysReply?
    ) -> Bool {
        if let ways { return ways.current != nil }
        let slots = Set(agent?.slots ?? fallbackAgents[0].slots)
        return credentials?.contains { slots.contains($0.slot) && $0.hasSecret } ?? false
    }

    /// "Connect agents": done once one agent is connected; the person may connect
    /// more, or go on with none.
    nonisolated static func connectStep(
        agents: [SetupAgent], credentials: [CredentialSummary]?, failed: Bool, skipped: Bool,
        ways: [String: SignInWaysReply]
    ) -> SetupStep {
        let listed = agents.isEmpty ? fallbackAgents : agents
        let connected = listed.filter {
            isConnected($0, credentials: credentials, ways: ways[$0.id])
        }
        let title = "Connect agents"
        if !connected.isEmpty {
            return SetupStep(
                id: .signIn, title: title, state: .done,
                sentence: "Connected: \(joinedAll(connected.map(\.title))). \(imageLine)",
                action: .signIn)
        }
        if skipped {
            return SetupStep(
                id: .signIn, title: title, state: .skipped,
                sentence: "Skipped. You can connect agents later in Settings.", action: .signIn)
        }
        if failed {
            return SetupStep(
                id: .signIn, title: title,
                state: .failed("The background service did not answer the question."),
                sentence: "Could not check which agents are connected.", action: .signIn,
                canSkip: true, couldNotCheck: true)
        }
        return SetupStep(
            id: .signIn, title: title, state: .toDo,
            sentence: "Connect the agents you want to use, or skip and do it later in Settings. "
                + imageLine,
            action: .signIn, canSkip: true)
    }

    nonisolated static let fallbackAgents = [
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

    /// "A", "A and B", "A, B and C".
    nonisolated static func joinedAll(_ titles: [String]) -> String {
        guard let last = titles.last, titles.count > 1 else { return titles.first ?? "" }
        return titles.dropLast().joined(separator: ", ") + " and " + last
    }

}
