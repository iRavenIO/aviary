import AviaryConfig
import AviaryImages
import AviaryKit
import Foundation

/// The start of a run as one function without side effects: the agent's
/// definition, the frozen configuration and the choices of this start give the message that the
/// guest is configured with. It holds the arguments, the environment, the managed settings, the
/// home files and the rest of the guest's configuration.
///
/// Nothing here reads a clock, a random number, a file or the Keychain: the run's id, the
/// placeholders and the text of every file come in as values. `tests/fixtures/start-plan/` holds
/// its inputs and outputs, for the port of this function to another language.
public struct RunStartPlan: Sendable {
    /// What of the frozen configuration a start is made from.
    public struct Config: Codable, Sendable, Equatable {
        public var filesystemMode: FilesystemMode
        public var networkMode: NetworkMode
        public var environment: [String: String]
        public var agentArguments: [String]
        public var skipPermissions: Bool
        public var agentModel: String?
        public var agentEffort: String?
        public var agentHookSet: String?
        public var contextSift: String?
        public var agentSubagents: Bool
        public var agentFold: String
        public var containers: Bool
        public var browser: Bool
        public var cpus: Int
        public var memoryBytes: UInt64
        public var syncFromMac: Bool
        public var forwardPorts: [Int]

        public init(_ config: FrozenRunConfig) {
            filesystemMode = config.filesystemMode
            networkMode = config.networkMode
            environment = config.environment
            agentArguments = config.agentArguments
            skipPermissions = config.skipPermissions
            agentModel = config.agentModel
            agentEffort = config.agentEffort
            agentHookSet = config.agentHookSet
            contextSift = config.contextSift?.rawValue
            agentSubagents = config.agentSubagents
            agentFold = config.agentFold
            containers = config.features.isOn(.containers)
            browser = config.features.isOn(.browser)
            cpus = config.cpus
            memoryBytes = config.memoryBytes
            syncFromMac = config.syncFromMac
            var seen = Set<Int>()
            forwardPorts = config.ports.map(\.guestPort).filter { seen.insert($0).inserted }
        }

        var sift: ConfigRun.Context.Sift? {
            contextSift.flatMap(ConfigRun.Context.Sift.init(rawValue:))
        }
    }

    /// A file of the guest as text. Every file a start makes is text.
    public struct File: Codable, Sendable, Equatable {
        public var path: String
        public var mode: String
        public var text: String

        public init(path: String, mode: String, text: String) {
            self.path = path
            self.mode = mode
            self.text = text
        }

        init(_ file: RunHomeFile) {
            self.init(
                path: file.path, mode: file.mode, text: String(decoding: file.data, as: UTF8.self))
        }

        var home: RunHomeFile { RunHomeFile(path: path, mode: mode, data: Array(text.utf8)) }
    }

    /// A further folder of the workspace, and a root of a Desktop run.
    public struct Mount: Codable, Sendable, Equatable {
        public var subpath: String
        public var mountPath: String
        public var writable: [String]?

        public init(subpath: String, mountPath: String, writable: [String]? = nil) {
            self.subpath = subpath
            self.mountPath = mountPath
            self.writable = writable
        }
    }

    /// Everything else of this start: the request, what the place offers and what was made
    /// before (ids, placeholders, texts of files).
    public struct Choices: Codable, Sendable, Equatable {
        public var runId = ""
        /// The first run of the chain; the task text's folder is named after it.
        public var taskRoot = ""
        public var projectPath = ""
        public var workingFolder = ""
        /// The variables of the client, its terminal and its arguments after `--`.
        public var requestEnvironment: [String: String] = [:]
        public var term = ""
        public var requestArguments: [String] = []
        public var prompt: String?
        public var isDesktop = false
        public var isHeadless = false
        public var keepsState = false
        /// Nil before the guest said hello.
        public var guestProtocol: Int?
        /// True for Aviary's own base image.
        public var ownImage = false
        public var resumeArguments: [String] = []
        /// The arguments and the file of the run's MCP servers, and the names the file keeps.
        public var mcpArguments: [String] = []
        public var mcpFile: File?
        public var mcpKept: [String] = []
        public var mcpAllow: [String]?
        /// The settings part of the run's hook set, and the values the policy pins.
        public var hookSetSettings: String?
        public var pins = ManagedRunSettings.PolicyPins.none
        /// The gateway's variables (placeholders, addresses); they win over every other one.
        public var gatewayEnvironment: [String: String] = [:]
        public var signInArguments: [String] = []
        public var signInFiles: [File] = []
        public var notebook: String?
        public var notebookIsCut = false
        /// The CA of this run's gateway, which the guest trusts, as PEM.
        public var caCertificate = ""
        public var volumes: [Mount] = []
        /// The folders of the workspace that stay in the VM.
        public var vmLocalFolders: [String] = []
        public var directRoots: [Mount] = []
        /// The paths of the project the person allowed the agent to change in a Direct run.
        public var allowedPaths: [String] = []
        /// The key of the SSH gate of a Desktop run.
        public var sshAuthorizedKey: String?
        /// True when the run has the Mac's SSH agent relay.
        public var hasSSHAgent = false

        public init() {}
    }

    public struct Result: Sendable, Equatable {
        public var configure: ConfigureRun
        /// What to tell the person about the copy of the shared memory, or nil.
        public var memoryNote: String?
    }

    public let launch: RunAgentLaunch
    public let config: Config
    public let choices: Choices

    public init(definition launch: RunAgentLaunch, config: Config, choices: Choices) {
        self.launch = launch
        self.config = config
        self.choices = choices
    }

    public static func make(
        definition: RunAgentLaunch, config: Config, choices: Choices
    ) -> Result {
        RunStartPlan(definition: definition, config: config, choices: choices).result()
    }

    private func result() -> Result {
        let folders = choices.volumes.map(\.mountPath)
        let copy = memoryCopy(folders: folders)
        let isDirect = config.filesystemMode == .direct
        let browser = browserPlan()
        let split = promptSplit()
        let proto = choices.guestProtocol ?? 0
        let configure = ConfigureRun(
            runId: choices.runId, filesystemMode: isDirect ? .direct : .isolated,
            mountPath: choices.projectPath,
            // The guest user's gid and home. `agent` is uid and gid 1000.
            guestUser: RunGuestUser(name: "agent", uid: 1000, gid: 1000, home: "/home/agent"),
            workingFolder: choices.workingFolder,
            // The placeholders come last, so no other variable can replace one.
            environment: environment().merging(choices.gatewayEnvironment) { _, new in new },
            argv: arguments(browser: browser, split: split),
            caCertificate: choices.caCertificate, vmLocalFolders: choices.vmLocalFolders,
            // The MCP allowlist's file, only when the list is set.
            homeFiles: homeFiles(browser: browser, copy: copy.home)
                + (split?.homeFile.map { [$0] } ?? []),
            persist: choices.keepsState ? launch.persist : [],
            volumes: choices.volumes.map {
                RunVolume(subpath: $0.subpath, mountPath: $0.mountPath)
            },
            // A guest before protocol 5 gets none.
            forwardPorts: proto >= GuestProtocol.firstPortForwardProtocol
                ? config.forwardPorts : [],
            // A guest before protocol 6 gets neither field; the other limits still hold.
            systemFiles: sendsSystemFiles
                ? (managedFile().map { [$0] } ?? []) + (wrapSift().file.map { [$0] } ?? [])
                    + copy.system : [],
            contextFiles: proto >= GuestProtocol.firstContextFilesProtocol
                ? ManagedRunSettings.contextFiles(launch.context) : [],
            protectedPaths: isDirect
                ? ProjectAllowedPaths.sent(
                    all: RunCoordinator.directProtectedPaths, allowed: choices.allowedPaths)
                : [],
            // Only for a guest that has the gate.
            ssh: choices.sshAuthorizedKey.map { ConfigureRunSSH(authorizedKey: $0) },
            directRoots: choices.directRoots.map {
                DirectRootMount(
                    subpath: $0.subpath, mountPath: $0.mountPath, writable: $0.writable)
            },
            containersOff: RunCoordinator.sendsContainersOff(
                on: config.containers, guestProtocol: choices.guestProtocol),
            sshAgent: choices.hasSSHAgent,
            agentForm: proto >= GuestProtocol.firstAgentFormProtocol
                ? GuestAgentForm(files: launch.files, hooks: launch.hooks, home: launch.home)
                    .data() : [])
        return Result(configure: configure, memoryNote: copy.note)
    }

    // MARK: Arguments and environment

    private func arguments(browser: BrowserMcp.Plan, split: PromptSplit?) -> [String] {
        // The Desktop run's program takes none of them.
        if choices.isDesktop { return launch.argv }
        // A run with nobody there starts with the definition's `headless.argv`.
        var out = (choices.isHeadless ? launch.headless?.argv : nil) ?? launch.argv
        // The sign-in way's own arguments come right after the agent's.
        out += choices.signInArguments
        if config.skipPermissions {
            out +=
                (choices.isHeadless ? launch.headless?.skipPermissionsArgs : nil)
                ?? launch.skipPermissionsArgs
        }
        // The model and effort; the context size; the MCP allowlist.
        out +=
            launch.modelArguments(model: config.agentModel, effort: config.agentEffort)
            .arguments
        out += choices.mcpArguments + browser.extraArguments
        // The resume arguments come after the agent's own, before the person's.
        out += choices.resumeArguments + config.agentArguments + choices.requestArguments
        // The task text comes last, as the definition's `promptArgs` say.
        if let split, let prompt = RunPrompt(split.argument) {
            out += launch.promptArguments(prompt) ?? []
        }
        return out
    }

    /// The task text, split when the definition can take it.
    func promptSplit() -> PromptSplit? {
        guard let text = choices.prompt, let prompt = RunPrompt(text),
            launch.promptArguments(prompt) != nil
        else { return nil }
        return PromptSplit.make(prompt.text, task: choices.taskRoot, run: choices.runId)
    }

    func environment() -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in choices.requestEnvironment
        where RunCoordinator.passedVariables.contains(key) || key.hasPrefix("LC_") {
            out[key] = value
        }
        out["TERM"] = choices.term
        out.merge(launch.defaultEnvironment) { _, new in new }
        // Aviary no longer forces one
        // subagent model, since that variable overrides the model the agent names per call.
        // The agent chooses each subagent's model and effort by its task (`AgentGuide`).
        out.merge(config.environment) { _, new in new }
        out.merge(launch.environment) { _, new in new }
        return out
    }

    // MARK: Files

    private var sendsSystemFiles: Bool {
        (choices.guestProtocol ?? 0) >= GuestProtocol.firstSystemFilesProtocol
    }

    /// The home files except the task text's file.
    func homeFilesBeforePrompt() -> [RunHomeFile] {
        homeFiles(
            browser: browserPlan(),
            copy: memoryCopy(folders: choices.volumes.map(\.mountPath)).home)
    }

    private func homeFiles(browser: BrowserMcp.Plan, copy: [RunHomeFile]) -> [RunHomeFile] {
        (browser.file.map { [$0] } ?? []) + (browser.ownFile.map { [$0] } ?? [])
            + browser.desktopFiles + copy + choices.signInFiles.map(\.home)
    }

    /// The `aviary-browser` server, for a guest that has the browser.
    /// `features.browser` off plans no server, as for an older guest.
    private func browserPlan() -> BrowserMcp.Plan {
        BrowserMcp.plan(
            context: launch.context, file: choices.mcpFile?.home, kept: choices.mcpKept,
            servers: launch.files.servers,
            guestProtocol: config.browser ? choices.guestProtocol : nil,
            isDesktop: choices.isDesktop)
    }

    /// The managed settings file the guest gets. A guest of protocol 8 or
    /// later gets the file with the `report-mode` hook; an older guest has no such command (it
    /// would exit 2, and a prompt hook that exits 2 blocks every prompt), so it gets the file
    /// without it.
    ///
    /// It is made at configure and not at start, and that changes nothing of what a run gets:
    /// the configuration and the policy's pins (`session.config`, `managedPins`), the definition
    /// (`session.launch`), the hook set's text and the MCP allowlist are all values the start
    /// kept. Only the guest's protocol is new here, as it was before.
    func managedFile() -> RunSystemFile? {
        let load = { (_: String) throws(AviaryError) -> Data in
            guard let text = choices.hookSetSettings else {
                throw AviaryError(.notFound, message: "There is no such hook set.")
            }
            return Data(text.utf8)
        }
        let plain =
            (try? launch.managedSettingsStart(
                hookSet: config.agentHookSet, allow: choices.mcpAllow, pins: choices.pins,
                sift: config.sift, loadHookSet: load)) ?? nil
        let guestProtocol = choices.guestProtocol ?? 0
        var file = plain
        if guestProtocol >= GuestProtocol.firstPermissionModeProtocol, plain != nil {
            file =
                launch.managedSettingsWithReport(
                    hookSet: config.agentHookSet, allow: choices.mcpAllow, pins: choices.pins,
                    sift: config.sift, loadHookSet: load
                ).file ?? plain
        }
        if guestProtocol >= GuestProtocol.firstSiftProtocol,
            let withSift = launch.managedSettingsWithSift(
                hookSet: config.agentHookSet, allow: choices.mcpAllow, pins: choices.pins,
                sift: config.sift, loadHookSet: load
            ).file
        {
            file = withSift
        }
        return ManagedRunSettings.forGuest(file, guestProtocol: guestProtocol, names: launch.hooks)
    }

    /// The hooks file of a `wrap` agent of this run, or why it has none.
    func wrapSift() -> (file: RunSystemFile?, note: String?) {
        launch.wrapSift(
            config.sift, skipPermissions: config.skipPermissions,
            guestProtocol: choices.guestProtocol ?? 0, ownImage: choices.ownImage)
    }

    /// The copy of the shared memory, with the guide and the subagents.
    private func memoryCopy(
        folders: [String]
    ) -> (system: [RunSystemFile], home: [RunHomeFile], note: String?, subagentsSent: Bool) {
        let proto = choices.guestProtocol
        let hasKey = choices.hasSSHAgent
        return RunMemoryCopy.filesDecidingSubagents(
            places: launch.files,
            notebook: choices.notebook.map { ($0, choices.notebookIsCut) },
            managed: managedFile(), systemFiles: sendsSystemFiles, ownImage: choices.ownImage,
            guidePath: launch.guidePath,
            guestProtocol: proto ?? GuestProtocol.firstSystemFilesProtocol,
            subagents: SubagentFiles.systemFiles(
                guideFacts(folders: folders, guestProtocol: proto, hasSSHKey: hasKey),
                places: launch.files),
            enabled: config.agentSubagents,
            guide: {
                guide(
                    folders: folders, guestProtocol: proto, hasSubagents: $0, hasSSHKey: hasKey)
            })
    }

    // MARK: The guide

    /// The guide of the run, filled in from what the run knows. Nil when the
    /// agent's definition names no `guidePath`.
    ///
    /// The guide names `aviary-request` only for a guest of protocol 9 or later
    /// (`guestProtocol`); an older guest has no such command.
    func guide(
        folders: [String] = [], guestProtocol: Int? = nil, hasSubagents: Bool = false,
        hasSSHKey: Bool = false
    ) -> String? {
        guard launch.guidePath != nil else { return nil }
        return AgentGuide.text(
            guideFacts(
                folders: folders, guestProtocol: guestProtocol, hasSubagents: hasSubagents,
                hasSSHKey: hasSSHKey))
    }

    /// The facts the guide and the subagent definitions are made from. `hasSubagents` is true
    /// only when the six definitions are really sent with the guide.
    func guideFacts(
        folders: [String] = [], guestProtocol: Int? = nil, hasSubagents: Bool = false,
        hasSSHKey: Bool = false
    ) -> AgentGuide.Facts {
        let proto = guestProtocol ?? 0
        return AgentGuide.Facts(
            network: AgentGuide.Network(config.networkMode),
            workspaceIsCopy: config.filesystemMode == .isolated,
            projectPath: choices.projectPath, forwardedPorts: config.forwardPorts,
            furtherFolders: folders,
            hasRequestCommand: proto >= GuestProtocol.firstAccessRequestProtocol,
            filesSyncFromMac: config.syncFromMac && config.filesystemMode == .isolated,
            hasContainers: proto >= GuestProtocol.firstContainersProtocol && config.containers,
            isDirect: config.filesystemMode == .direct,
            hasBrowser: proto >= GuestProtocol.firstBrowserProtocol
                && (launch.context?.mcpArgs != nil || launch.files.servers != nil)
                && config.browser,
            skipPermissions: config.skipPermissions,
            cpus: config.cpus, memoryBytes: config.memoryBytes,
            hasSubagents: hasSubagents,
            savesOutput: leanHooks(guestProtocol: proto) && launch.siftLevel(config.sift) == nil,
            hasReadGate: leanHooks(guestProtocol: proto),
            // The gateway folds only this schema, so no other agent is asked for summaries.
            foldMode: ModelSchemas.folds(decoder: launch.decoder) ? config.agentFold : "off",
            taskFolder: "~/" + PromptSplit.folder(task: choices.taskRoot),
            hasSSHKey: hasSSHKey)
    }

    /// True when the guest runs the hooks of `aviary-context` that save output and gate reads: the hook set is chosen and the guest is protocol 16 or more. With Sift
    /// `off` the output hook is taken out; with `cap` or `smart` Sift handles Bash.
    private func leanHooks(guestProtocol: Int) -> Bool {
        config.agentHookSet == "aviary-context"
            && guestProtocol >= GuestProtocol.firstLargeSystemFilesProtocol
    }
}
