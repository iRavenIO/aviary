import AviaryKit
import Foundation
import Observation

/// The steps of the Setup window (plan M6b, ruling P6; the agent step first, premium plan G6).
public enum SetupStepID: String, Sendable, CaseIterable, Equatable {
    case agent
    case service
    case baseImage
    case credential
    case command
}

/// What completes a step.
public enum SetupAction: Sendable, Equatable {
    /// Nothing to do but wait; the text of the step says so.
    case none
    /// Open the Images page.
    case openImages
    /// Open Settings, where the Credentials section is.
    case openCredentials
    /// Pick the agent; the window shows the list and the "Use <agent>" button.
    case chooseAgent
    /// A shell command to copy and run.
    case command(String)
}

/// One row of the window: a state mark, one sentence and the action.
public struct SetupStep: Sendable, Equatable, Identifiable {
    public var id: SetupStepID
    public var title: String
    public var done: Bool
    public var sentence: String
    public var action: SetupAction
    /// True when the step could not be checked (a failed call). It is not done, and it does not
    /// open Setup by itself at launch.
    public var couldNotCheck = false
    /// True when the step cannot start yet because no agent is chosen. The window disables its
    /// buttons and shows `SetupModel.chooseFirstSentence`.
    public var blocked = false
}

/// An agent the person can pick in Setup: the `id`, `name` and credential slots of a
/// definition.
public struct SetupAgent: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    /// The `slot` of each entry of the definition's `credentials`, in order. A stored secret in
    /// one of them completes the credential step when the daemon cannot list ways.
    public var slots: [String]
    public init(id: String, title: String, slots: [String] = []) {
        self.id = id
        self.title = title
        self.slots = slots
    }
}

/// The steps a new Mac needs before the first run (ruling P6). `steps(...)` is pure over its
/// inputs. The model reads the app model for the service and the base image, asks the daemon
/// for the credentials, and looks at the command link on disk. Every path comes in through the
/// initialiser, so tests use a temporary folder.
@MainActor @Observable
public final class SetupModel {
    /// The default agent of the catalog: the one whose sign-in ways the credential step checks
    /// before a choice, and the agent of the built-in fallback entry. Every other default agent
    /// id of the app (`AppModel.baseFallbackAgent`, `CredentialsModel`) comes from here.
    nonisolated public static let agentId = "claude-code"

    /// The UserDefaults key of the chosen agent's id. Spec is silent: the app has no setting
    /// for a default agent of new runs and the daemon has no call for one, so the choice
    /// lives in the app's own preferences.
    nonisolated public static let chosenAgentKey = "aviary.setup.agent"
    /// The one line shown on the steps that wait for the choice.
    nonisolated public static let chooseFirstSentence = "Choose your agent first."

    /// The agents Setup lists. Never empty.
    public let agents: [SetupAgent]
    /// The agent the person chose, or nil before a choice.
    public private(set) var chosenAgentId: String?
    /// The agent the list shows as selected: the choice, else the first agent.
    public var selectedAgentId: String

    /// Whether `~/.local/bin/aviary` resolves to the wrapper, from the last `refresh`.
    public private(set) var commandLinked = false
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
    /// Set once the launch decision was taken, so Setup opens by itself at most once per launch.
    public var launchHandled = false

    /// The UserDefaults key of the "Do not show at launch" choice. A Bool, not a secret.
    nonisolated public static let hideAtLaunchKey = "aviary.setup.hideAtLaunch"

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private let client: (any CredentialsClient)?
    @ObservationIgnored private let waysClient: (any SignInWaysClient)?
    @ObservationIgnored private let wrapper: URL?
    @ObservationIgnored private let link: URL
    @ObservationIgnored private let defaults: UserDefaults

    /// - Parameters:
    ///   - app: the model that knows the service and the images.
    ///   - client: the credential calls, or nil when the app has no daemon to ask.
    ///   - wrapper: the wrapper script's path, or nil when the roots were refused.
    ///   - link: the place of the command link, `~/.local/bin/aviary`.
    ///   - agents: the agents to list; the built-in definitions by default.
    ///   - defaults: where the choice is kept.
    public init(
        app: AppModel, client: (any CredentialsClient)?, wrapper: URL?, link: URL,
        agents: [SetupAgent] = SetupModel.builtInAgents(), defaults: UserDefaults = .standard
    ) {
        self.agents = agents.isEmpty ? Self.fallbackAgents : agents
        self.defaults = defaults
        let kept = defaults.string(forKey: Self.chosenAgentKey)
        let known = self.agents.contains { $0.id == kept } ? kept : nil
        self.chosenAgentId = known
        self.selectedAgentId = known ?? self.agents[0].id
        self.app = app
        if let known { app.agentId = known }
        self.client = client
        self.waysClient = client as? any SignInWaysClient
        self.wrapper = wrapper
        self.link = link
    }

    /// The agent steps after the choice work for: the choice, else the built-in default.
    public var activeAgentId: String { chosenAgentId ?? Self.agentId }

    /// Keeps the selected agent as the choice.
    public func useSelectedAgent() {
        guard agents.contains(where: { $0.id == selectedAgentId }) else { return }
        chosenAgentId = selectedAgentId
        defaults.set(selectedAgentId, forKey: Self.chosenAgentKey)
        app.agentId = selectedAgentId
        ways = nil
    }

    /// The steps now.
    public var steps: [SetupStep] {
        Self.steps(
            agent: agents.first { $0.id == chosenAgentId },
            service: app.service, baseImage: app.baseImage, credentials: credentials,
            commandLinked: commandLinked, commandText: linkCommand,
            credentialCheckFailed: credentialCheckFailed, ways: ways)
    }

    /// The credential model of the Setup window's credential step: the same client and agent as
    /// the step's own check.
    public func makeCredentialsModel() -> CredentialsModel {
        CredentialsModel(client: client, agentId: activeAgentId)
    }

    /// Whether every step is done.
    public var allDone: Bool { steps.allSatisfy(\.done) }

    /// The command that links the wrapper, or nil when there is no wrapper.
    public var linkCommand: String? {
        guard let wrapper else { return nil }
        return Self.linkCommand(wrapper: wrapper.path, link: link.path)
    }

    /// Asks the daemon for the slots and looks at the link.
    public func refresh() async {
        // A count, so a check that ends while another one runs does not clear the flag.
        runningChecks += 1
        isChecking = true
        defer {
            runningChecks -= 1
            isChecking = runningChecks > 0
        }
        commandLinked = Self.resolves(link: link, to: wrapper)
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

    /// Whether Setup opens by itself at launch. The command step alone never opens it, and a step
    /// that could not be checked does not either. Never when the person chose not to see it, and
    /// never a second time in the same launch.
    nonisolated public static func shouldOpenAtLaunch(
        steps: [SetupStep], hideAtLaunch: Bool, alreadyHandled: Bool
    ) -> Bool {
        guard !hideAtLaunch, !alreadyHandled else { return false }
        return steps.contains { $0.id != .command && !$0.done && !$0.couldNotCheck }
    }

    // MARK: Pure parts

    /// The rows for the given inputs. `agent` is the chosen agent, nil before a choice.
    nonisolated public static func steps(
        agent: SetupAgent? = nil, service: ServiceState, baseImage: ImageSummary?,
        credentials: [CredentialSummary]?,
        commandLinked: Bool, commandText: String?, credentialCheckFailed: Bool = false,
        ways: SignInWaysReply? = nil
    ) -> [SetupStep] {
        let serviceDone = service.isRunning
        let serviceSentence: String
        switch service {
        case .running: serviceSentence = "The Aviary service answers."
        case .starting: serviceSentence = "The Aviary service is starting. Wait a moment."
        case .building: serviceSentence = "The service is out while the base image builds."
        case .unreachable(let why): serviceSentence = "The service does not answer: \(why)"
        }

        let imageDone: Bool
        switch baseImage?.status {
        case .ready, .outdated, .inUse: imageDone = true
        case .building, .buildFailed, .missing, nil: imageDone = false
        }
        let imageSentence: String
        switch baseImage?.status {
        case .ready, .outdated, .inUse: imageSentence = "A base image exists."
        case .building: imageSentence = "The base image is building."
        case .buildFailed: imageSentence = "The last base image build failed. Build it again."
        case .missing, nil: imageSentence = "No base image yet. Build one on the Images page."
        }

        // With the daemon's ways, the step is done when a run has a way it can take (ruling N7).
        // Without them (a client that cannot list ways) a bare slot of the agent counts: one of
        // the chosen agent's slots, before a choice those of the catalog's default agent.
        let slots = Set(agent?.slots ?? fallbackAgents[0].slots)
        let bareSlotStored =
            credentials?.contains { slots.contains($0.slot) && $0.hasSecret } ?? false
        let stored = ways.map { $0.current != nil } ?? bareSlotStored
        let unchecked = !stored && credentialCheckFailed
        let titles = ways.map { $0.ways.map(\.title) } ?? []
        let named = titles.isEmpty ? "a way to sign in" : joined(titles)
        let currentTitle = ways.flatMap { reply in
            reply.ways.first { $0.id == reply.current }?.title
        }
        let credentialSentence =
            stored
            ? (currentTitle.map { "You can sign in with \($0)." } ?? "A credential is stored.")
            : unchecked
                ? "Could not check the credentials. The service did not answer the question."
                : "Set up \(named) in Settings."

        let commandSentence =
            commandLinked
            ? "The command aviary is on your PATH folder ~/.local/bin."
            : commandText == nil
                ? "The command wrapper is not available."
                : "Run this in a terminal to put aviary in ~/.local/bin."

        let blocked = agent == nil
        return [
            SetupStep(
                id: .agent, title: "Choose your agent", done: agent != nil,
                sentence: "Aviary builds the base image for this agent.",
                action: agent == nil ? .chooseAgent : .none),
            SetupStep(
                id: .service, title: "Service", done: serviceDone, sentence: serviceSentence,
                action: .none),
            SetupStep(
                id: .baseImage, title: "Base image", done: imageDone, sentence: imageSentence,
                action: imageDone ? .none : .openImages,
                blocked: blocked),
            SetupStep(
                id: .credential, title: "Credential", done: stored, sentence: credentialSentence,
                action: stored ? .none : .openCredentials, couldNotCheck: unchecked,
                blocked: blocked),
            SetupStep(
                id: .command, title: "Command", done: commandLinked, sentence: commandSentence,
                action: commandLinked || commandText == nil ? .none : .command(commandText ?? "")),
        ]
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
    /// name, each with its credential slots; the Claude Code entry when the folder cannot be
    /// read.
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
                return SetupAgent(id: id, title: name, slots: slots)
            }
        return found.isEmpty ? fallbackAgents : found
    }

    /// "A", "A or B", "A, B or C".
    nonisolated static func joined(_ titles: [String]) -> String {
        guard let last = titles.last, titles.count > 1 else { return titles.first ?? "" }
        return titles.dropLast().joined(separator: ", ") + " or " + last
    }

    /// `mkdir -p <dir> && ln -sf <wrapper> <link>`, each path quoted for `sh`. The home folder
    /// is kept as `~` when the link is inside it, so the sentence reads the same on any Mac.
    nonisolated public static func linkCommand(wrapper: String, link: String) -> String {
        let dir = (link as NSString).deletingLastPathComponent
        return "mkdir -p \(CommandWrapper.quoted(dir)) && ln -sf "
            + "\(CommandWrapper.quoted(wrapper)) \(CommandWrapper.quoted(link))"
    }

    /// Whether `link` is a symbolic link whose target is the wrapper. A copy or another target
    /// does not count.
    nonisolated public static func resolves(link: URL, to wrapper: URL?) -> Bool {
        guard let wrapper else { return false }
        let fm = FileManager.default
        guard let target = try? fm.destinationOfSymbolicLink(atPath: link.path) else {
            return false
        }
        let absolute =
            target.hasPrefix("/")
            ? URL(fileURLWithPath: target)
            : link.deletingLastPathComponent().appendingPathComponent(target)
        return absolute.resolvingSymlinksInPath().path
            == wrapper.resolvingSymlinksInPath().path
    }
}
