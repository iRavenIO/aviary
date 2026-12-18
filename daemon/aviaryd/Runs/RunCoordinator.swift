import AviaryChanges
import AviaryConfig
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Foundation

/// Everything the coordinator needs from outside, so a test can pass fakes.
public struct RunCoordinatorParts: Sendable {
    public var records: any RunRecords
    public var projects: any RunProjectResolving
    public var config: any RunConfigResolving
    public var agents: any RunAgentCatalog
    public var images: any RunImageSource
    public var workspaces: any RunWorkspaces
    public var vms: any RunVMHost
    public var relays: any RunRelayFactory
    /// The free bytes of the volume of the data folder (ADR 0007).
    public var freeBytes: @Sendable () throws(AviaryError) -> UInt64
    public var now: @Sendable () -> EpochMicroseconds
    public var newRunID: @Sendable () -> RunID
    /// Waits for a time. Throws when the task is cancelled.
    public var sleep: @Sendable (Duration) async throws -> Void
    public var timings: RunTimings
    /// The network a run VM really has in this build; the banner says it (M4 of the review).
    public var network: RunBanner.Network
    /// The runs' network gateways (M3 plan task 15).
    public var gateways: any RunGateways
    /// Writes one line to the daemon's log, for example a note about the agent's state (C-16).
    public var log: @Sendable (String) -> Void
    /// The final checkpoint and its change set (M4 plan task 10). Nil: runs take none.
    public var checkpoints: (any RunCheckpointing)?
    /// The file history of the run's workspace (ruling E70). Nil: runs keep none.
    public var history: (any RunHistoryWatching)?
    /// The clean-up and the measure at the end of a run (ruling E92). Nil: runs are not
    /// cleaned up.
    public var cleanup: (any RunCleaning)?
    /// The clock of the runs' standby (E82). Nil is the daemon's clock, which stands still while
    /// the Mac sleeps.
    public var standbyClock: (any TelemetryClock)?
    /// The standby clocks of the running runs, shared with the gateway's records and the live
    /// change sets (E82).
    public var standby = StandbyClocks()
    /// The watcher of the Mac's copy of each active run's folders (ruling L7). Nil: none. It
    /// starts only for a run whose workspaces name folders (`RunWorkspaces.macCopyFolders`).
    public var macCopy: (any RunMacCopyWatching)? = LiveMacCopyWatchers()
    /// The carry of a resumed run's undecided Changes (migration 11). Nil: such a run is not
    /// resumed.
    public var carrier: (any RunChangeCarrying)?
    /// The folder whose `.mcp.json` a run reads for `run.agent.mcp.allow` (amendment C46),
    /// given the project's root. The live value is the root itself; a test points it at a
    /// temporary folder, so the real reader still runs.
    public var mcpFolder: @Sendable (String) -> String = { $0 }
    /// The Mac's MCP files (amendment C71): the live value reads the person's Claude Code and
    /// Codex files; a test passes fixtures. The default reads nothing.
    public var hostMcpRead: @Sendable () -> HostMcpRead = { HostMcpRead() }
    /// The notebook text of the memory links of a project and agent (design C72), capped at
    /// `MemoryLimits.maxNotebookCopyBytes`, and a note when it could not be read. The default
    /// has no link.
    public var memoryNotebook:
        @Sendable (_ projectId: String, _ agentId: String) async -> (
            notebook: (text: String, cut: Bool)?, note: String?
        ) = { _, _ in (nil, nil) }
    /// Offers the memory of a run's just-saved state as proposals to the notebooks of the
    /// pair's links (design C72). Nothing reaches a notebook without the person's approval.
    /// Returns the notes for the run's summary; it never throws, so a failure cannot fail the
    /// run's end. The default has no link and offers nothing.
    public var memoryOffer:
        @Sendable (_ runId: RunID, _ projectId: String, _ agentId: String) async -> [String] = {
            _, _, _ in []
        }
    /// The protected paths the person allowed for a project (shared folder plan, W4). The
    /// default allows none.
    public var allowedPaths: @Sendable (_ projectId: String) -> [String] = { _ in [] }
    /// The public key line of the person's SSH key pair, made on first use (desktop SSH plan,
    /// D3b). The default has no key, so a run that asks for the gate starts without it.
    public var sshPublicKey: @Sendable () throws(AviaryError) -> String = {
        throw AviaryError(.invalidState, message: "This build has no SSH key.")
    }
    /// Where the Desktop run finds the person's folders (task D3c). Nil: this build has no
    /// Desktop run, and `ensureDesktopRun` refuses.
    public var desktop: DesktopRunSetup?
    /// The agent's own access request (next version plan, C6): raised in the daemon's request
    /// book with `source: agent`, then waited for. The person's answer once, session or
    /// project; every other end (refused, dropped, denied, expired, the run not Running) is
    /// `deny`. The default allows nothing.
    public var accessAsk:
        @Sendable (_ run: RunID, _ request: GuestAccessRequest) async -> AccessAnswer = {
            _, _ in .deny
        }
    public init(
        records: any RunRecords, projects: any RunProjectResolving,
        config: any RunConfigResolving, agents: any RunAgentCatalog, images: any RunImageSource,
        workspaces: any RunWorkspaces, vms: any RunVMHost, relays: any RunRelayFactory,
        freeBytes: @escaping @Sendable () throws(AviaryError) -> UInt64,
        now: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        newRunID: @escaping @Sendable () -> RunID = {
            RunID(generator: RunCoordinator.idGenerator)
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
        timings: RunTimings = RunTimings(),
        network: RunBanner.Network = RunBanner.Network.thisBuild,
        gateways: any RunGateways = NoRunGateways(),
        log: @escaping @Sendable (String) -> Void = { _ in },
        checkpoints: (any RunCheckpointing)? = nil,
        history: (any RunHistoryWatching)? = nil,
        cleanup: (any RunCleaning)? = nil
    ) {
        self.cleanup = cleanup
        self.checkpoints = checkpoints
        self.history = history
        self.gateways = gateways
        self.records = records
        self.projects = projects
        self.config = config
        self.agents = agents
        self.images = images
        self.workspaces = workspaces
        self.vms = vms
        self.relays = relays
        self.freeBytes = freeBytes
        self.now = now
        self.newRunID = newRunID
        self.sleep = sleep
        self.timings = timings
        self.network = network
        self.log = log
    }
}

/// The watcher of a run's shared workspace, as the coordinator calls it (ruling E70).
/// `FileHistoryService` of AviaryChanges meets it. It never fails a run: a watcher that can't
/// start returns a note.
public protocol RunHistoryWatching: Sendable {
    /// Starts watching `vms/<vm>/share/workspace`. Returns a note when it can't.
    func startWatching(run: RunID, vm: VMID, exclude: [String]) -> String?
    /// Stops the watcher and waits until what it passed on is recorded. Safe to repeat.
    func stopWatching(run: RunID) async
    /// Removes the run's versions and their blobs, for a run whose folder was discarded.
    func removeHistory(run: RunID) async
}

extension RunHistoryWatching {
    public func removeHistory(run: RunID) async {}
}

/// The watcher of the Mac's copy of a run's folders (ruling L7), as the coordinator calls it.
/// `LiveMacCopyWatchers` meets it. It never fails a run: a watcher that can't start returns a
/// note. It runs from the end of the workspace build to the run's end, standby included.
public protocol RunMacCopyWatching: Sendable {
    /// Starts watching `folders`; `send` gets each notice. Returns a note when it can't.
    func startWatching(
        run: RunID, folders: [MacCopyFolder], exclude: [String], vmLocalNames: [String],
        send: @escaping @Sendable (MacCopyChange) -> Void
    ) -> String?
    /// Stops the watcher; no notice is sent once this returns. Safe to repeat.
    func stopWatching(run: RunID)
}

/// The clean-up of a run once it has ended (rulings E88 to E92), as the coordinator calls it.
/// `ChangeService` of AviaryChanges meets it. No call throws.
public protocol RunCleaning: Sendable {
    /// After the run's state moved to its end: the clean-up when its Changes are final, else
    /// the measure of its size. Returns lines for the daemon's log.
    func runEnded(run: RunID) async -> [String]
    /// After the state of a run that kept no work moved to its end (no output folder, or one
    /// being deleted): only what does not touch its Changes, such as base retention (review 1
    /// of W11-DAEMON-1, H1). Returns lines for the daemon's log.
    func runEndedWithoutWork(run: RunID) async -> [String]
}

extension RunCleaning {
    public func runEndedWithoutWork(run: RunID) async -> [String] { [] }
}

/// The carry of the undecided Changes of a run into the run that resumes it (migration 11), as
/// the coordinator calls it. `ChangeService` of AviaryChanges meets it.
public protocol RunChangeCarrying: Sendable {
    /// Marks the change set of `source` carried into `run`; returns how the new workspace follows
    /// the decisions already made. Throws when `source`'s Changes are no longer undecided.
    func carry(source: RunID, into run: RunID) async throws(AviaryError) -> WorkspaceCarry
    /// The workspace of `run` is made from the source's copies: the source may be deleted.
    func carryBuilt(into run: RunID) async
    /// Gives the source back its Changes after a workspace build that failed.
    func releaseCarry(into run: RunID) async
    /// Why `source`'s undecided changes can't be carried (a file name that is not valid text),
    /// before a run exists; nil when they can.
    func carryProblem(source: RunID) async -> String?
    /// At the end of `run`: a run that has no change set gives the source back its Changes.
    func settleCarry(run: RunID) async -> [String]
}

/// The final checkpoint of a run, as the coordinator calls it (M4 plan rulings H2 to H4, H24,
/// H31). `FinalCheckpoints` of AviaryChanges meets it. No call throws: each records what went
/// wrong and returns notes for the run's report.
public protocol RunCheckpointing: Sendable {
    /// Before the VM stops: `flush`, the wait for `flushed`, pause, clone (H3). `messages`
    /// carries the guest's control messages and ends when the VM stops.
    func capture(
        run: RunID, vm: VMID, stopped: Bool, vmStopped: Bool, cause: String?,
        guestProtocol: Int?,
        send: @escaping @Sendable (HostControlMessage) async throws(AviaryError) -> Void,
        messages: AsyncStream<GuestControlMessage>
    ) async -> [String]
    /// After the VM stopped: the diff and the change set (H24).
    func makeChangeSet(run: RunID) async -> [String]
    /// After a restart, once the workspace was moved out of the VM (H4).
    func recover(run: RunID) async -> [String]
    /// Spec 9.12 step 4, before a Direct mount VM starts: the start snapshot. A note when it
    /// was skipped, nil otherwise.
    func directSnapshot(run: RunID, projectRoot: URL, limit: Int64) async -> String?
    /// Spec 9.12, after a Direct mount VM stopped: the list of changed files, the change status
    /// and the lines for the summary.
    func directEnd(run: RunID, projectRoot: URL) async -> [String]
    /// A run of several Direct roots: starts the live change record over them. A note when the
    /// folders could not be watched.
    func directRootsStart(run: RunID, roots: [URL]) async -> String?
    /// Stops the live record. With `report` it builds, stores and returns the run-end list
    /// (no undo for this run).
    func directRootsEnd(run: RunID, report: Bool) async -> [String]
}

extension RunCheckpointing {
    public func directSnapshot(run: RunID, projectRoot: URL, limit: Int64) async -> String? { nil }
    public func directEnd(run: RunID, projectRoot: URL) async -> [String] { [] }
    public func directRootsStart(run: RunID, roots: [URL]) async -> String? { nil }
    public func directRootsEnd(run: RunID, report: Bool) async -> [String] { [] }
}

/// Spec 9.12: a Direct mount start snapshot above this many bytes is skipped.
enum DirectSnapshotLimit { static let bytes: Int64 = 5 * 1024 * 1024 * 1024 }

/// The run coordinator (spec 3.3, 3.4, 8.8; M2 plan task 13). It takes a run from the request to
/// the end: configuration, image, disk check, share, workspace, VM, hello, `configureRun`,
/// `startAgent`, the terminal relay, and the end by exit, Stop, a closed terminal or a failure.
/// Every failure point cleans up and leaves the run recorded Failed with its reason.
public actor RunCoordinator {
    public static let idGenerator = ULIDGenerator()
    /// Amendment C81: the Auto choices of a run start.

    /// What the CLI and the app read after a run ended.
    private struct Report {
        var end: RunEnd
        var banner: String
        var seconds: Int
        var folder: String?
        /// Lines about the end, for example a save of the agent's state that failed.
        var notes: [String] = []
    }

    private let parts: RunCoordinatorParts
    private var sessions: [RunID: RunSession] = [:]
    /// Direct mount runs between their check and their entry in `sessions`, by project id
    /// (spec 3.13), so two starts that wait at the same time can't both pass.
    private var directStarts: [String: RunSession] = [:]
    /// The project roots this coordinator put on `ProtectedRoots`, by run.
    private var protectedRoots: [RunID: String] = [:]
    /// The roots of the runs of several folders (task D3c), by run.
    private var protectedMultiRoots: [RunID: [String]] = [:]
    private var reports: [RunID: Report] = [:]
    private var reportOrder: [RunID] = []
    /// The runs recorded Paused now (ADR 0007, plan ruling T5).
    private var pausedRuns: Set<RunID> = []
    /// The notices of each run's Mac copy watcher, written one after the other (ruling L7).
    private var macCopyNotices: [RunID: AsyncStream<MacCopyChange>.Continuation] = [:]
    /// The VMs paused now, for any reason, as the VM manager last said.
    private var pausedVMs: Set<VMID> = []
    /// The number of the VM manager's pause snapshot applied last (W6-D8 review M2).
    private var pauseGeneration: UInt64 = 0
    /// The runs whose Stop has begun, the Stop grace included (plan ruling T13, B-7).
    private var stoppingRuns: Set<RunID> = []
    /// Answers to a restore the coordinator gave up waiting for. The guest may still send them;
    /// they are dropped when they come.
    private var lateStateAnswers: [RunID: Int] = [:]
    /// Finds the agent's session id while a run restores and saves its state (ruling E81).
    private var sessionFinders: [RunID: AgentSessionFinder] = [:]
    /// Lines about the restore and the save of the agent's state, kept for the run's report.
    private var stateNotes: [RunID: [String]] = [:]
    /// The resumes between their check and their session, keyed by the first run of their
    /// chain, with the new run's id (owner's rule of 11 December 2026): a second resume of the
    /// same chain meets this one and starts nothing.
    private var chainStarts: [RunID: RunID] = [:]
    /// The runs whose restore was tried and did not end with `stateRestored` (ruling T16, C-4).
    /// Their save is skipped, so the earlier state is kept.
    private var failedRestores: Set<RunID> = []
    /// The runs whose stored state was set aside as `state.bad` after the guest answered that
    /// it could not restore it (ruling T17, D-1).
    private var setAsideRestores: Set<RunID> = []
    /// The runs whose end work (the save of the agent's state, then `finish`) has begun.
    private var endWorkRuns: Set<RunID> = []
    /// The end-of-run clean-ups in progress (ruling E92; review M2, M3), each in a task of its
    /// own so a run's end never waits for one. `stopCleanups` cancels and awaits them.
    private var cleanupTasks: [UInt64: Task<Void, Never>] = [:]
    private var nextCleanupTask: UInt64 = 0
    private var cleanupsStopped = false
    /// The protocol number of each run's guest, from its `hello` (H33: protocol 1 has no flush).
    private var guestProtocols: [RunID: Int] = [:]
    /// The ids of each run's access requests (C6) that wait for their answer. An id the guest
    /// sends again while it waits is dropped, so one id gets one answer.
    private var accessInFlight: [RunID: Set<String>] = [:]
    /// Ruling M1: the listeners of each run's forwarded ports, and the stream that writes their
    /// states in order.
    private var portRelays: [RunID: PortRelay] = [:]
    private var portStates: [RunID: AsyncStream<PortForwardState>.Continuation] = [:]
    /// The shell terminals of each run (ruling J2), from its first shell to its end.
    private var shellSlotsByRun: [RunID: ShellSlots<ShellRelay>] = [:]
    /// The runs whose `configureRun` carried the SSH gate (desktop SSH plan, D3b), and the open
    /// connections to each run's gate.
    private var sshKeys: [RunID: String] = [:]
    /// The Direct mount roots of a run of several folders (desktop SSH plan, D5a), set before
    /// the guest is configured; none for any other run.
    private var directRootMounts: [RunID: [DirectRootMount]] = [:]
    private var sshSlotsByRun: [RunID: ShellSlots<any GuestConnection>] = [:]
    /// The per-user Desktop run (task D3c): its id, the start under way, and the timer that ends
    /// it after the last SSH connection closed.
    private var desktopRunID: RunID?
    private var desktopStart: Task<RunID, any Error>?
    private var desktopTimer: Task<Void, Never>?
    /// The Desktop run that is ending (idle end), awaited before a new one starts.
    private var desktopStopping: Task<Void, Never>?
    /// The roots opened for the Desktop run's start, taken by its `openDirectRoots`.
    private var desktopPreopened: CombinedRootsShare?
    /// The roots the last Desktop run start left out, with the reasons.
    private var desktopSkipped: [DesktopSkippedRoot] = []
    /// The roots the last Desktop run start opened.
    private var desktopOpenedRoots: [String] = []
    /// Rulings S6, S7: the context request of each run and the call that waits for it.
    private struct ContextReads {
        var gate = ContextReadGate()
        var waiter: CheckedContinuation<Result<GuestControlMessage, AviaryError>, Never>?
        /// The request number `waiter` waits for.
        var waiterRequest = 0
        var timer: Task<Void, Never>?
        var dropsLogged = 0
    }
    private var contextReads: [RunID: ContextReads] = [:]
    /// Spec is silent: how many finished runs the coordinator remembers for `banner` and
    /// `resultLine`.
    private static let reportLimit = 256

    public init(parts: RunCoordinatorParts) {
        self.parts = parts
    }

    /// The runs that have not ended.
    public var activeRuns: [RunID] { sessions.keys.sorted() }

    // MARK: Start

    /// E77: the terminal size of a run started with `detached`.
    static let detachedColumns = 120
    static let detachedRows = 40

    /// Starts a run and returns when it is Running, with the terminal. A run that must wait for
    /// an image build is Queued meanwhile and `progress` gets lines. Throws before a run exists
    /// for a request that is refused (configuration, image, working folder); throws after, with
    /// the reason, for a run that failed (it is recorded Failed).
    public func start(
        _ requested: StartRunRequest,
        progress: @escaping @Sendable (RunProgress) -> Void = { _ in }
    ) async throws(AviaryError) -> RunLaunch {
        try await start(requested, desktop: false, progress: progress)
    }

    /// `desktop` is the daemon's own choice for the Desktop run (task D3c) and never comes from
    /// a client: only `startDesktopRun` passes true. A request from a client always starts an
    /// agent, whatever else it carries.
    func start(
        _ requested: StartRunRequest, desktop: Bool,
        progress: @escaping @Sendable (RunProgress) -> Void
    ) async throws(AviaryError) -> RunLaunch {
        var request = requested
        if let roots = request.directRoots {
            // Task D3c: a run of several roots is a Direct run, its project the first root, with
            // no volumes. The roots themselves are opened and checked when the VM starts; the
            // first is checked here as for any project.
            guard !roots.isEmpty, roots.count <= ConfigureRun.maxDirectRoots,
                roots[0] == request.projectRoot, request.volumes == nil
            else {
                throw AviaryError(
                    .configInvalid,
                    message: "directRoots must list 1 to \(ConfigureRun.maxDirectRoots) folders, "
                        + "the first the project folder, and cannot go with volumes.")
            }
            request.filesystemMode = .direct
        }
        if request.detached == true {
            // E77: no client terminal, so the size is fixed whatever the request said. The agent
            // still runs on a terminal of its own; a client attaches later.
            request.columns = Self.detachedColumns
            request.rows = Self.detachedRows
            request.stdin = .tty
            request.stdout = .tty
            request.stderr = .tty
        }
        try Self.refuseUnsupported(request)
        // A root the share check refuses (`/`, the home folder, a volume root) is refused here,
        // before a project file or a database row exists for it.
        try parts.workspaces.openProject(path: request.projectRoot).close()
        let project = try await parts.projects.project(forFolder: request.projectRoot)
        var config = try await parts.config.resolve(request, projectFolder: project.path)
        try Self.refuseUnsupported(config)
        // Task D3c: roots are shared only by a Direct run; never an Isolated copy with roots.
        if request.directRoots != nil, config.filesystemMode != .direct {
            throw AviaryError(
                .configInvalid, message: "A run of several folders must use Direct mount.")
        }
        // Spec 5.16, review F7a S2: `agents.<id>.enabled: false` stops the agent. Refused
        // before a run exists and before any VM or image work.
        guard config.agentEnabled else {
            throw AviaryError(
                .configInvalid,
                message: "The agent \(request.agentId) is not enabled: agents.\(request.agentId)"
                    + ".enabled is false in the settings. Set it to true to run this agent.")
        }
        let workingFolder = try Self.workingFolder(request, mount: project.path)
        var launch = try parts.agents.launch(agentId: request.agentId)
        // Task D3c: the Desktop run's program only waits; no credential, no task text.
        if desktop { launch = DesktopRun.launch(from: launch) }
        // Amendment C69: the task text goes only as the definition's `promptArgs` say, after
        // `--`. An agent without them takes none. The message never quotes the text.
        if let prompt = request.prompt, launch.promptArguments(prompt) == nil {
            throw AviaryError(
                .configInvalid,
                message: "\(launch.displayName) takes no task text: its definition has no valid "
                    + "launch.promptArgs. Start it without a prompt.")
        }
        // Auto is no longer known: a request or setting that still says `auto` means no model.
        var retiredAuto: [String] = []
        if config.agentModel == "auto" {
            config.agentModel = nil
            retiredAuto = ["Auto is no longer available; the agent uses its own default model."]
        }
        // Wave 14 ruling N6: the run's sign-in way, from any level, must be a way of the
        // agent's definition. Refused before a run exists.
        try RunSignIn.check(config.agentSignIn, credentials: launch.credentials)
        // Amendment C46: the person's own arguments are checked against the MCP switches and
        // the project's `.mcp.json` is read now, so a refusal comes before a run exists.
        // Amendment C71: the Mac's servers whose way is connect or copy join the same file.
        let readHost = parts.hostMcpRead
        let host = HostMcpStart.make(
            ways: config.mcpWays, mode: config.network.mode, read: { readHost() })
        let (mcp, mcpAllow, hostAdded) = try launch.mcpStart(
            allow: config.mcpAllow, personArguments: config.agentArguments + request.arguments,
            projectRoot: parts.mcpFolder(project.path), host: host.members)
        // Only the servers the file holds reach the gateway.
        let hostNetwork = host.network(added: hostAdded)
        // Context plan, rulings S2, S3, S10: the per-run managed settings file, with the hook
        // set read now, so a set the agent does not name is refused before a run exists.
        let agents = parts.agents
        let agentId = request.agentId
        let managedFile = try launch.managedSettingsStart(
            hookSet: config.agentHookSet, allow: mcpAllow,
            loadHookSet: { (set: String) throws(AviaryError) -> Data in
                try agents.hookSet(agentId: agentId, set: set)
            })
        // Amendment C66, tier 2: the same file with the report-mode hook, for a guest that has
        // the command. Never a refusal.
        let managedReport =
            managedFile == nil
            ? (file: nil, note: nil)
            : launch.managedSettingsWithReport(
                hookSet: config.agentHookSet, allow: mcpAllow,
                loadHookSet: { (set: String) throws(AviaryError) -> Data in
                    try agents.hookSet(agentId: agentId, set: set)
                })
        // E81: every refusal comes before a run exists.
        let resume: ResumePlan?
        switch try await resumeCheck(request, project: project, launch: launch) {
        case nil: resume = nil
        case .live(let live)?:
            // Owner's rule of 11 December 2026: a chain has at most one live run. Nothing
            // starts; the client attaches to it.
            return RunLaunch(
                runId: live, banner: "", warnings: [], terminal: nil, liveRun: true)
        case .plan(let plan)?: resume = plan
        }
        // The reservation holds until the session is known, or the start refused.
        defer { if let resume { releaseChain(resume.chainRoot, resume.newRun) } }
        // A rule the gateway cannot take is refused before a run exists.
        _ = try RunNetworkPlan.make(
            config.network, agentRules: launch.rules,
            mcp: (hostNetwork.rules, hostNetwork.loopbackPorts))
        let decision = try await parts.images.choose(
            projectId: project.id, agentId: request.agentId, settings: config.image)

        var image: RunImage?
        var warnings: [String] = []
        var phase = RunSession.Phase.starting
        switch decision {
        case .fail(let message):
            throw AviaryError(.imageMissing, message: message)
        case .boot(let chosen, let warning):
            image = chosen
            if let warning { warnings.append(warning) }
        case .wait:
            phase = .queued
        }

        let id = resume?.newRun ?? parts.newRunID()
        let session = RunSession(
            id: id, request: request,
            project: ProjectRecordSnapshot(id: project.id, path: project.path, name: project.name),
            config: config, launch: launch, workingFolder: workingFolder, phase: phase,
            progress: progress)
        session.isDesktop = desktop
        session.image = image
        session.pendingDecision = decision
        session.warnings = warnings
        session.resumeArgs = resume?.arguments ?? []
        // Spec 9.12: a Direct mount run works in the project, so it takes no Changes along.
        if config.filesystemMode != .direct, let source = resume?.source,
            source.changeStatus == .pending || source.changeStatus == .partial
        {
            session.carrySource = source.id
        }
        // Amendment C33: checked again here; a stored value that fails is noted, never passed.
        let model = launch.modelArguments(model: config.agentModel, effort: config.agentEffort)
        session.modelArgs = model.arguments
        session.mcpArgs = mcp.arguments
        session.mcpFile = mcp.file
        session.hostMcp = hostNetwork
        session.managedFile = managedFile
        session.managedFileWithReport = managedReport.file
        session.managedReportNote = managedReport.note
        // Design C72: the notebook of the pair's links, as a read-only copy. A failure to read
        // it does not stop the run; it is noted.
        let memory = await parts.memoryNotebook(project.id, request.agentId)
        session.memoryNotebook = memory.notebook
        // The copy's own note needs the image; a queued run gets it at configure.
        let copyNote = image.flatMap { image in
            RunMemoryCopy.files(
                agentId: request.agentId, notebook: memory.notebook, managed: managedFile,
                systemFiles: true, ownImage: RunMemoryCopy.isOwnImage(image.id),
                guide: Self.guide(session), guidePath: session.launch.guidePath
            ).note
        }
        session.memoryCopyNoted = image != nil
        for note in [memory.note, copyNote].compactMap({ $0 }) { session.warnings.append(note) }
        for warning in retiredAuto + config.notices + model.warnings + host.notes + mcp.notes {
            session.warnings.append(warning)
            note(session, warning)
        }
        var row = Self.row(session, state: phase == .queued ? .queued : .starting)
        if desktop { row.title = DesktopRun.label }
        if let source = resume?.source {
            // E81: title and pin carry over.
            row.resumeOf = source.id.rawValue
            row.title = source.title
            row.pinned = source.pinned
            // Review M3: the new run continues the same conversation, so it starts with that
            // session id; its own save replaces it only when the agent changed a session file.
            if let stored = source.agentSessionId, AgentSessionId.isValid(stored) {
                row.agentSessionId = stored
            }
        }
        // Spec 3.13: one Direct mount run per project. Checked with no wait before the session
        // is known, and held until `start` returns.
        let directKey = config.filesystemMode == .direct ? Self.directKey(session) : nil
        if let directKey {
            try refuseSecondDirect(session)
            directStarts[directKey] = session
        }
        defer { if let directKey { directStarts[directKey] = nil } }
        try await parts.records.insert(row)
        try? await parts.records.touchProject(project.id, at: parts.now())
        sessions[id] = session
        session.driveTask = Task { await self.drive(session) }

        let result = await withCheckedContinuation { continuation in
            if let ready = session.startResult {
                // The session keeps no copy: the terminal handle must have one owner.
                session.startResult = nil
                continuation.resume(returning: ready)
            } else {
                session.startWaiter = continuation
            }
        }
        return try result.get()
    }

    // MARK: Stop and wait

    /// Stops a run (spec 3.4): `signal TERM` to the agent, 10 seconds, then the VM is stopped.
    /// The run ends Interrupted. Returns when the run has ended. A run that ended already is not
    /// an error.
    public func stop(_ id: RunID) async throws(AviaryError) {
        guard let session = sessions[id] else {
            if reports[id] != nil { return }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        // Marked before the event is handled, so an attach in between is refused too.
        if session.phase < .ending { stoppingRuns.insert(id) }
        deliver(id, .stopRequested)
        _ = await waitForEnd(session)
    }

    /// Attaches one more terminal to a Running run (spec 3.4, 14.1; plan ruling T3) and returns
    /// the client's end. The terminal sees the agent's output from now on. A run that is not
    /// Running, or whose Stop has begun, is refused with `invalidState`, one that is not known
    /// with `notFound`, and a run with all its terminals with `capacity`. A run recorded Paused
    /// is live and may be attached (plan ruling T13).
    public func attach(_ id: RunID) async throws(AviaryError) -> FileHandle {
        try attachable(id)
        // E82: an attach resumes a VM on standby first. A resume that fails refuses the attach.
        try await wakeFromStandby(id, cause: .attach)
        return try attachable(id).relay.attach()
    }

    /// The VM of a Running run whose Stop has not begun, for files given to it (ruling I2). A
    /// run on standby counts: its share is written on the Mac and needs no wake. A run that is
    /// not Running is refused with `invalidState`, one that is not known with `notFound`.
    public func inboxVM(_ id: RunID) throws(AviaryError) -> VMID {
        guard let session = sessions[id] else {
            if reports[id] != nil { throw Self.notRunningForFiles(id) }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard session.phase == .running, !stoppingRuns.contains(id), let vm = session.vm?.id
        else {
            throw Self.notRunningForFiles(id)
        }
        return vm
    }

    // MARK: Shell terminals (rulings J1, J2)

    /// Opens one shell terminal in the VM of a Running run and returns the client's end of its
    /// socket. A run on standby is woken first. Nothing of a shell is recorded. While a shell
    /// is open the run does not go on standby by itself; the run's end closes every shell. A
    /// run that is not Running, or whose Stop or end has begun, is refused with `invalidState`,
    /// one that is not known with `notFound`, a size outside `ShellLimits.dimension` with
    /// `invalidState` and a run with `ShellLimits.perRun` shells with `capacity`.
    public func openShell(
        _ id: RunID, rows: Int, columns: Int
    ) async throws(AviaryError) -> FileHandle {
        guard ShellLimits.dimension.contains(rows), ShellLimits.dimension.contains(columns) else {
            throw AviaryError(.invalidState, message: ShellLimits.sizeMessage)
        }
        let s = try shellSession(id)
        let slots = shellSlots(of: s)
        // The slot is taken before any wait, so opens at the same time never pass the limit.
        let slot = try slots.take()
        do throws(AviaryError) {
            try await wakeFromStandby(id, cause: .attach)
            guard try shellSession(id) === s, let channels = s.vm?.channels else {
                throw Self.notRunningForShells(id)
            }
            guard let opener = channels as? any ShellOpening else {
                throw AviaryError(
                    .invalidState, message: "This run's VM cannot open shell terminals.")
            }
            let connection = try await opener.openShell(rows: rows, columns: columns)
            // The run may have begun to end during the open.
            guard (try? shellSession(id)) === s, shellSlotsByRun[id] === slots else {
                connection.close()
                throw Self.notRunningForShells(id)
            }
            let clock = s.standby
            let (relay, client) = try ShellRelay.open(
                guest: connection,
                beforeInput: { [weak self] () async throws(AviaryError) in
                    clock?.activity()
                    if clock?.isStanding == true {
                        try await self?.wakeFromStandby(id, cause: .input)
                    }
                },
                closed: { slots.giveBack(slot) })
            guard slots.fill(slot, with: relay) else {
                relay.close()
                throw Self.notRunningForShells(id)
            }
            return client
        } catch {
            slots.giveBack(slot)
            throw error
        }
    }

    /// The shells open in run `id` now, those being opened included. For tests and the log.
    public func shellCount(_ id: RunID) -> Int {
        shellSlotsByRun[id]?.count ?? 0
    }

    /// The session of run `id`, when a shell may open in it now.
    private func shellSession(_ id: RunID) throws(AviaryError) -> RunSession {
        guard let session = sessions[id] else {
            if reports[id] != nil { throw Self.notRunningForShells(id) }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard session.phase == .running, !stoppingRuns.contains(id), !endWorkRuns.contains(id),
            session.vm != nil
        else {
            throw Self.notRunningForShells(id)
        }
        return session
    }

    /// The shell slots of a run, made at its first shell. An open shell blocks the run's
    /// standby clock until it closes.
    private func shellSlots(of s: RunSession) -> ShellSlots<ShellRelay> {
        if let slots = shellSlotsByRun[s.id] { return slots }
        let clock = s.standby
        let slots = ShellSlots<ShellRelay>(
            closeItem: { $0.close() },
            changed: { taken in
                if taken { clock?.begin(.shell) } else { clock?.end(.shell) }
            })
        shellSlotsByRun[s.id] = slots
        return slots
    }

    /// The run is ending: every shell closes and none opens again.
    private func closeShells(_ id: RunID) {
        shellSlotsByRun.removeValue(forKey: id)?.closeAll()
        sshSlotsByRun.removeValue(forKey: id)?.closeAll()
    }

    // MARK: The SSH gate (desktop SSH plan, D3b)

    /// The most connections to one run's SSH gate; the guest limits to the same number.
    public static let maxSSHConnections = 4

    /// Decides whether the run's `configureRun` carries the SSH gate. A run that asked for it
    /// gets it when its guest has protocol `firstSSHProtocol` or later; an older guest starts
    /// without it and one line says so. A key that cannot be made starts the run without the
    /// gate too, with a line.
    private func prepareSSH(_ s: RunSession) {
        guard s.request.ssh == true else { return }
        guard (guestProtocols[s.id] ?? 0) >= GuestProtocol.firstSSHProtocol else {
            parts.log("Run \(s.id.rawValue): \(GuestProtocol.noSSHMessage)")
            return
        }
        do throws(AviaryError) {
            sshKeys[s.id] = try parts.sshPublicKey()
        } catch {
            parts.log("Run \(s.id.rawValue): no SSH gate, the key failed: \(error.message)")
        }
    }

    /// Opens one connection to the SSH gate of a Running run and returns it. A run on standby
    /// is woken first. The run does not go on standby while a connection is open; the run's end
    /// closes every one. A run that has no SSH gate, or is not Running, is refused with
    /// `invalidState`, one that is not known with `notFound`, and a run with
    /// `maxSSHConnections` connections with `capacity`.
    public func openSSH(_ id: RunID) async throws(AviaryError) -> any GuestConnection {
        let s = try shellSession(id)
        guard sshKeys[id] != nil else {
            throw AviaryError(
                .invalidState, message: "The run \(id.rawValue) has no SSH gate.")
        }
        let slots = sshSlots(of: s)
        // The slot is taken before any wait, so opens at the same time never pass the limit.
        let slot = try slots.take()
        do throws(AviaryError) {
            try await wakeFromStandby(id, cause: .attach)
            guard try shellSession(id) === s, let channels = s.vm?.channels else {
                throw Self.notRunningForShells(id)
            }
            guard let opener = channels as? any SSHOpening else {
                throw AviaryError(
                    .invalidState, message: "This run's VM cannot open SSH connections.")
            }
            let inner = try await opener.openSSH()
            let connection = SSHSlotConnection.wrap(inner) { slots.giveBack(slot) }
            // The run may have begun to end during the open.
            guard (try? shellSession(id)) === s, sshSlotsByRun[id] === slots,
                slots.fill(slot, with: connection)
            else {
                connection.close()
                throw Self.notRunningForShells(id)
            }
            return connection
        } catch {
            slots.giveBack(slot)
            throw error
        }
    }

    /// The connections open to run `id`'s SSH gate now, those being opened included.
    public func sshCount(_ id: RunID) -> Int {
        sshSlotsByRun[id]?.count ?? 0
    }

    private func sshSlots(of s: RunSession) -> ShellSlots<any GuestConnection> {
        if let slots = sshSlotsByRun[s.id] { return slots }
        let clock = s.standby
        let slots = ShellSlots<any GuestConnection>(
            limit: Self.maxSSHConnections,
            closeItem: { $0.close() },
            changed: { [weak self, id = s.id] taken in
                if taken { clock?.begin(.ssh) } else { clock?.end(.ssh) }
                // Task D3c: each change is looked at again by the Desktop run's timer, from the
                // state at that time, so the order of these tasks does not matter.
                Task { await self?.desktopSSHChanged(id) }
            })
        sshSlotsByRun[s.id] = slots
        return slots
    }

    public static func notRunningForShells(_ id: RunID) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The run \(id.rawValue) is not Running. Shell terminals open only in a "
                + "Running run.")
    }

    public static func notRunningForFiles(_ id: RunID) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The run \(id.rawValue) is not Running. Files can only be given to a "
                + "Running run.")
    }

    /// The terminal of run `id`, when a terminal may attach to it now.
    @discardableResult
    private func attachable(_ id: RunID) throws(AviaryError) -> RunTerminal {
        guard let session = sessions[id] else {
            if reports[id] != nil { throw Self.notRunning(id) }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard session.phase == .running, !stoppingRuns.contains(id),
            let terminal = session.terminal
        else {
            throw Self.notRunning(id)
        }
        return terminal
    }

    static func notRunning(_ id: RunID) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The run \(id.rawValue) is not Running. Only a Running run can be attached.")
    }

    /// Waits until the run has ended and says how. Nil for an id the coordinator never saw.
    public func end(of id: RunID) async -> RunEnd? {
        if let session = sessions[id] { return await waitForEnd(session) }
        return reports[id]?.end
    }

    /// Spec 3.3 step 7 and amendment B13: the banner of a run, as printed on stderr.
    public func banner(for id: RunID) -> String? {
        sessions[id]?.banner ?? reports[id]?.banner
    }

    /// The result line of a finished run, for the preview, after the run's notes (ruling T16).
    public func resultLine(for id: RunID) -> String? {
        guard let report = reports[id] else { return nil }
        let line = RunBanner.resultLine(seconds: report.seconds, folder: report.folder)
        return (report.notes.map { RunBanner.prefix + $0 } + [line]).joined(separator: "\n")
    }

    /// The notes about the restore and the save of the agent's state of a run, for
    /// `RunSummary.notes` (plan ruling T16, C-16 and point 4). Bounded as `RunSummary` bounds
    /// them. Empty for a run the coordinator does not know or does not remember.
    public func notes(for id: RunID) -> [String] {
        RunSummary.boundedNotes(reports[id]?.notes ?? stateNotes[id] ?? [])
    }

    /// True while a run the coordinator still holds is ending: its Stop has begun or its end
    /// work is in progress, for `RunSummary.ending`. False for a run it does not hold.
    public func isEnding(_ id: RunID) -> Bool {
        guard let session = sessions[id] else { return false }
        return stoppingRuns.contains(id) || endWorkRuns.contains(id) || session.phase >= .ending
    }

    // MARK: Pause (ADR 0007, plan ruling T5)

    /// The VM manager paused or resumed VMs, for disk space, for sleep or on standby.
    /// `snapshot` holds every VM paused now, with its reasons. A Running run whose VM is in it
    /// is recorded Paused; a Paused run whose VM is not is recorded Running again. A run that
    /// is not Running yet changes when it gets there. A record that cannot be written leaves
    /// the run as it was.
    ///
    /// W6-D8 review M2: a snapshot older than one applied already is dropped, so a snapshot
    /// read before a standby change can never undo it. Review L1: a run on standby whose VM no
    /// longer has the reason `standby` (a resume that passed its limit landed later) is awake.
    public func vmPauseChanged(_ snapshot: VMPauseSnapshot) async {
        guard snapshot.generation > pauseGeneration else { return }
        pauseGeneration = snapshot.generation
        pausedVMs = snapshot.paused
        for id in sessions.keys.sorted() {
            guard let s = sessions[id], s.onStandby, s.standbyWakes == 0, s.standbyPause == nil,
                let vm = s.vm?.id, !snapshot.standby.contains(vm)
            else { continue }
            s.onStandby = false
            s.standby?.woke()
            try? await parts.records.recordHostEvent(id, .wake(.lateResume))
        }
        await applyPauseToAll()
    }

    /// The paused VMs from a source that gives no order and no reasons (tests): applied as
    /// they come.
    public func vmPauseChanged(paused: Set<VMID>) async {
        pausedVMs = paused
        await applyPauseToAll()
    }

    private func applyPauseToAll() async {
        for id in sessions.keys.sorted() {
            if let s = sessions[id] { await applyPause(s) }
        }
    }

    /// Whether run `id` is recorded Paused now.
    public func isPaused(_ id: RunID) -> Bool { pausedRuns.contains(id) }

    private func applyPause(_ s: RunSession) async {
        guard s.phase == .running, let vm = s.vm?.id else { return }
        let pause = pausedVMs.contains(vm)
        guard pause != pausedRuns.contains(s.id) else { return }
        // Marked before the write, so a call that comes while it waits sees the new state.
        if pause { pausedRuns.insert(s.id) } else { pausedRuns.remove(s.id) }
        do {
            try await parts.records.move(
                s.id, to: pause ? .paused : .running, startedAt: nil, endedAt: nil)
        } catch {
            guard s.phase == .running else { return }
            if pause { pausedRuns.remove(s.id) } else { pausedRuns.insert(s.id) }
        }
    }

    // MARK: Standby (E82, E83)

    /// E83: Pause by hand puts run `id` on standby at once. Resume works as for an idle run:
    /// a frame to the guest, an attach or a Stop. A run on standby already is left as it is.
    /// Refused with `invalidState` for a run that is not Running (Queued, Starting, being
    /// stopped or ended) or whose agent is in its turn (review M1), and with `notFound` for a
    /// run the daemon does not know.
    public func pause(_ id: RunID) async throws(AviaryError) {
        guard let s = sessions[id] else {
            if reports[id] != nil { throw Self.notPausable(id) }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        // Review L4: a standby pause under way finishes first, so the reply tells its outcome.
        // A pause started by another caller while this one waited is waited for too, so two
        // standby pauses never overlap.
        while let pending = s.standbyPause { _ = await pending.value }
        guard standbyAllowed(s), let clock = s.standby, let vm = s.vm?.id else {
            throw Self.notPausable(id)
        }
        // A second Pause changes nothing.
        if s.onStandby { return }
        if clock.isTurnBusy { throw Self.agentWorking(id) }
        // A clock that fired but whose call has not come yet: this Pause does the work, and
        // the call finds it done.
        if !clock.isStanding {
            guard clock.markStanding() else {
                throw clock.isTurnBusy ? Self.agentWorking(id) : Self.notPausable(id)
            }
        }
        if let error = await enterStandby(s, vm: vm, byHand: true, event: nil) {
            throw error
        }
    }

    // MARK: Context files (rulings S6, S7, S9 of the context plan)

    /// Lists every context entry of the run's agent definition, one request after the other.
    /// An entry the guest answers `notFound`, `refused` or `failed` is returned with that
    /// status. An answer that breaks a limit, no answer within 10 seconds, or the end of the
    /// run fails the call.
    public func contextFiles(runId id: RunID) async throws(AviaryError) -> ContextFilesReply {
        let entries = try contextSession(id).0.launch.context?.files ?? []
        var listings: [ContextEntryListing] = []
        for entry in entries {
            // Checked again for each entry: the run may have stopped or paused meanwhile.
            let channels = try contextSession(id).1
            let answer = try await askContext(
                id, channels, .list, .contextList(ContextList(request: 0, entry: entry.id)))
            guard case .contextListed(let listed) = answer else {
                throw ContextAnswers.invalidAnswer
            }
            listings.append(try ContextAnswers.listing(entry, listed))
        }
        return ContextFilesReply(entries: listings)
    }

    /// Reads the start of file `index` of the listing of entry `entry` (ruling S7). The entry
    /// must be one of the run's definition and the number in `GuestLimits.contextIndex`, or
    /// nothing is asked. Neither is echoed in an error.
    public func readContextFile(
        runId id: RunID, entry: String, index: Int
    ) async throws(AviaryError) -> ContextFileReply {
        let (s, channels) = try contextSession(id)
        guard let known = (s.launch.context?.files ?? []).first(where: { $0.id == entry }) else {
            throw AviaryError(
                .notFound, message: "The agent's definition names no context entry with that id.")
        }
        guard GuestLimits.contextIndex.contains(index) else {
            throw AviaryError(
                .invalidState,
                message: "The file number must be from \(GuestLimits.contextIndex.lowerBound) "
                    + "to \(GuestLimits.contextIndex.upperBound).")
        }
        let answer = try await askContext(
            id, channels, .read,
            .contextRead(ContextRead(request: 0, entry: known.id, index: index)))
        guard case .contextData(let data) = answer else { throw ContextAnswers.invalidAnswer }
        return try ContextAnswers.file(data)
    }

    /// The session and its guest channels when its files can be asked for: Running, not
    /// stopping, not paused, with a VM whose guest speaks protocol 6 or later.
    private func contextSession(
        _ id: RunID
    ) throws(AviaryError) -> (RunSession, any RunGuestChannels) {
        guard let s = sessions[id] else {
            if reports[id] != nil {
                throw AviaryError(
                    .invalidState,
                    message: "The run has ended. Its VM is gone, so its files cannot be read.")
            }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard s.phase == .running, !stoppingRuns.contains(id), !endWorkRuns.contains(id),
            !s.vmStopped, let vm = s.vm
        else {
            throw AviaryError(
                .invalidState, message: "The run has no running VM: it is not Running.")
        }
        guard !s.onStandby, s.standbyPause == nil, !pausedRuns.contains(id) else {
            throw AviaryError(
                .invalidState, message: "The run is paused. Wake it, then read its files again.")
        }
        guard (guestProtocols[id] ?? 0) >= GuestProtocol.firstContextFilesProtocol else {
            throw AviaryError(.invalidState, message: Self.oldGuestContextMessage)
        }
        return (s, vm.channels)
    }

    static let oldGuestContextMessage =
        "This run's image is older than reading the agent's files. Start the run again to "
        + "rebuild it."

    /// One request of a run and the wait for its answer. `message` gets the request's number.
    private func askContext(
        _ id: RunID, _ channels: any RunGuestChannels, _ kind: ContextReadGate.Kind,
        _ message: HostControlMessage
    ) async throws(AviaryError) -> GuestControlMessage {
        var reads = contextReads[id] ?? ContextReads()
        guard let number = reads.gate.begin(kind) else {
            throw AviaryError(
                .invalidState,
                message: "Another read of the agent's files is in progress. Try again when it "
                    + "has ended.")
        }
        contextReads[id] = reads
        let numbered: HostControlMessage =
            switch message {
            case .contextList(let list):
                .contextList(ContextList(request: number, entry: list.entry))
            case .contextRead(let read):
                .contextRead(ContextRead(request: number, entry: read.entry, index: read.index))
            default: message
            }
        let sleep = parts.sleep
        // No `await` may come between `begin` above and storing the waiter below: an answer
        // taken in between would clear the gate with nobody to resume (stage 3 review, L7).
        // `endContextRead` resumes the waiter of its own number even then, as a second guard.
        let result = await withCheckedContinuation {
            (waiter: CheckedContinuation<Result<GuestControlMessage, AviaryError>, Never>) in
            contextReads[id]?.waiter = waiter
            contextReads[id]?.waiterRequest = number
            contextReads[id]?.timer = Task {
                guard (try? await sleep(ContextReadGate.limit)) != nil else { return }
                self.endContextRead(
                    id, number,
                    .failure(
                        AviaryError(
                            .invalidState, message: "The VM did not answer within 10 seconds.")))
            }
            Task {
                do {
                    try await channels.send(numbered)
                } catch {
                    self.endContextRead(
                        id, number,
                        .failure(
                            AviaryError(
                                .invalidState, message: "The request could not reach the VM.")))
                }
            }
        }
        return try result.get()
    }

    /// Ends request `number` of run `id` with `result` when it is still pending, or when its
    /// waiter still waits although the gate no longer holds it (an answer taken before the
    /// waiter was stored, stage 3 review, L7). `resumeContextRead` takes the waiter out, so a
    /// waiter is resumed exactly once.
    private func endContextRead(
        _ id: RunID, _ number: Int, _ result: Result<GuestControlMessage, AviaryError>
    ) {
        guard var reads = contextReads[id] else { return }
        let expired = reads.gate.expire(number)
        let waits = reads.waiter != nil && reads.waiterRequest == number
        guard expired || waits else { return }
        if waits {
            resumeContextRead(id, &reads, result)
        } else {
            contextReads[id] = reads
        }
    }

    private func resumeContextRead(
        _ id: RunID, _ reads: inout ContextReads,
        _ result: Result<GuestControlMessage, AviaryError>
    ) {
        reads.timer?.cancel()
        reads.timer = nil
        let waiter = reads.waiter
        reads.waiter = nil
        contextReads[id] = reads
        waiter?.resume(returning: result)
    }

    /// A `contextListed` or `contextData` of run `id`'s guest. Only the answer the gate takes
    /// reaches the waiting call; anything else is dropped with a line that quotes nothing from
    /// the guest.
    func contextAnswer(_ id: RunID, _ message: GuestControlMessage) {
        guard sessions[id] != nil else { return }
        var reads = contextReads[id] ?? ContextReads()
        switch reads.gate.take(message) {
        case .accepted:
            resumeContextRead(id, &reads, .success(message))
        case .dropped(let why):
            // Spec is silent: a guest that floods the channel with answers fills the log. The
            // first lines are kept, then one line says the rest are not written.
            if reads.dropsLogged < Self.contextDropLogLimit {
                parts.log("Run \(id.rawValue): \(why)")
            } else if reads.dropsLogged == Self.contextDropLogLimit {
                parts.log(
                    "Run \(id.rawValue): further dropped context answers are not logged.")
            }
            reads.dropsLogged += 1
            contextReads[id] = reads
        }
    }

    static let contextDropLogLimit = 16

    /// Ends the pending request of a run that ends.
    private func endContextReads(_ id: RunID) {
        guard var reads = contextReads.removeValue(forKey: id) else { return }
        reads.gate.cancel()
        reads.timer?.cancel()
        reads.waiter?.resume(
            returning: .failure(
                AviaryError(.invalidState, message: "The run ended before the VM answered.")))
    }

    /// True while run `id` is recorded Paused and on standby.
    public func isStandby(_ id: RunID) -> Bool {
        pausedRuns.contains(id) && sessions[id]?.onStandby == true
    }

    public static func notPausable(_ id: RunID) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The run \(id.rawValue) is not Running. Only a Running run can be paused.")
    }

    /// Review M1: a Pause while the agent works could cut its model request.
    static func agentWorking(_ id: RunID) -> AviaryError {
        AviaryError(.invalidState, message: "The agent is working. Pause when its turn ends.")
    }

    /// True while a run may go on standby: Running, and not being stopped or ended.
    private func standbyAllowed(_ s: RunSession) -> Bool {
        s.phase == .running && !stoppingRuns.contains(s.id) && !endWorkRuns.contains(s.id)
            && s.standby?.hasEnded == false
    }

    private func makeStandby(_ s: RunSession) -> StandbyClock {
        let id = s.id
        let clock = StandbyClock(
            clock: parts.standbyClock ?? SuspendingTelemetryClock(),
            limit: parts.timings.standbyIdle,
            wake: { [weak self] in await self?.wakeForTurn(id) },
            fire: { [weak self] in await self?.standbyFired(id) })
        s.standby = clock
        return clock
    }

    /// Review M1: a turn began while the run was on standby or going on it. A request sent
    /// just before the VM froze must not wait for a terminal's frame.
    private func wakeForTurn(_ id: RunID) async {
        do throws(AviaryError) {
            try await wakeFromStandby(id, cause: .turn)
        } catch {
            // Logged by the wake; the next frame or signal tries again.
        }
    }

    /// The clock found the run idle. It marked itself standing already.
    private func standbyFired(_ id: RunID) async {
        guard let s = sessions[id], let clock = s.standby else { return }
        // A wake, or a Pause by hand that did the work, may have come between the clock's
        // decision and now.
        guard clock.isStanding, !s.onStandby, s.standbyPause == nil else { return }
        guard standbyAllowed(s), !clock.isTurnOpen, let vm = s.vm?.id else {
            clock.woke()
            return
        }
        if let error = await enterStandby(s, vm: vm, byHand: false) {
            parts.log("Run \(id.rawValue): standby did not begin: \(error.message)")
        }
    }

    /// Pauses the run's VM on standby and records the run Paused. The clock is marked standing
    /// already. Returns the error of a pause that did not happen; the clock then counts again.
    /// The work runs in a task that a wake awaits, so a wake always comes after the pause and
    /// its records.
    ///
    /// W13-FLAKE-1: the task clears `standbyPause` itself, as its last step on this actor. When
    /// the caller cleared it after `await task.value`, every other caller that awaited the task
    /// (an attach, a wake) could run first and still see a pause under way, so a late resume's
    /// snapshot was not taken as a wake (`vmPauseChanged`). Callers start a pause only when
    /// `standbyPause` is nil, so at most one is under way per run.
    private func enterStandby(
        _ s: RunSession, vm: VMID, byHand: Bool, event: RunHostEvent? = nil
    ) async -> AviaryError? {
        let task = Task { () -> AviaryError? in
            let error = await self.pauseOnStandby(
                s, vm: vm, event: event ?? .standby(byHand: byHand))
            self.standbyPauseEnded(s)
            return error
        }
        s.standbyPause = task
        return await task.value
    }

    private func standbyPauseEnded(_ s: RunSession) {
        s.standbyPause = nil
    }

    private func pauseOnStandby(
        _ s: RunSession, vm: VMID, event: RunHostEvent
    ) async -> AviaryError? {
        do throws(AviaryError) {
            try await parts.vms.pauseStandby(vm)
        } catch {
            s.standby?.woke()
            return error
        }
        s.onStandby = true
        // Ruling M1: a run on standby forwards nothing; the listeners open again at the wake.
        await portRelays[s.id]?.close()
        try? await parts.records.recordHostEvent(s.id, event)
        await standbyChanged(s, vm: vm, paused: true)
        return nil
    }

    /// Review M2: after a standby change the run states follow the VM manager's own snapshot,
    /// through the ordered path of the other pause changes. A host with no snapshot changes
    /// this VM alone.
    private func standbyChanged(_ s: RunSession, vm: VMID, paused: Bool) async {
        if let snapshot = await parts.vms.pauseSnapshot() {
            await vmPauseChanged(snapshot)
            return
        }
        if paused { pausedVMs.insert(vm) } else { pausedVMs.remove(vm) }
        await applyPause(s)
    }

    /// E82: resumes run `id` from standby, when it is on standby. A pause for sleep or disk
    /// stays. Throws, with the run still on standby, when the resume failed.
    func wakeFromStandby(_ id: RunID, cause: RunWakeCause) async throws(AviaryError) {
        guard let s = sessions[id], let clock = s.standby else { return }
        // A standby pause under way finishes first, so the resume comes after it.
        while let pending = s.standbyPause { _ = await pending.value }
        guard s.onStandby else {
            // Review L3: the clock decided, but the VM was never paused. No wake is recorded,
            // and the clock's call finds the run awake.
            if clock.isStanding, s.standbyPause == nil { clock.woke() }
            return
        }
        guard let vm = s.vm?.id else {
            s.onStandby = false
            clock.woke()
            return
        }
        s.standbyWakes += 1
        let runs: Bool
        do {
            runs = try await parts.vms.resumeStandby(vm)
        } catch {
            s.standbyWakes -= 1
            parts.log(
                "Run \(id.rawValue): the VM could not be resumed from standby: \(error.message)")
            throw AviaryError(
                error.code,
                message: "The run \(id.rawValue) could not be woken from standby: "
                    + error.message)
        }
        s.standbyWakes -= 1
        // Another caller may have woken it meanwhile: record the wake once.
        guard s.onStandby else { return }
        s.onStandby = false
        clock.woke()
        // An ending run has no relay any more (`closePortRelay` came first), so none reopens.
        // The actor is free while `open()` runs; a relay that is no longer the run's by then
        // is closed again (review 3, B-M1).
        if let relay = portRelays[id] {
            await relay.open()
            if portRelays[id] !== relay { await relay.close(final: true) }
        }
        try? await parts.records.recordHostEvent(id, .wake(cause))
        await standbyChanged(s, vm: vm, paused: !runs)
    }

    /// The run is ending: its clock stops for good, and a VM on standby is resumed. Review L2:
    /// a resume that fails is tried once more. Returns false when the VM is still on standby;
    /// the run ends anyway.
    @discardableResult
    private func endStandby(_ s: RunSession, cause: RunWakeCause) async -> Bool {
        guard let clock = s.standby else { return true }
        clock.end()
        parts.standby.remove(run: s.id)
        for attempt in 1...2 {
            do throws(AviaryError) {
                try await wakeFromStandby(s.id, cause: cause)
                return true
            } catch {
                // Logged by the wake.
                if attempt == 2 { return false }
            }
        }
        return false
    }

    // MARK: Recovery (R12)

    /// After a restart: stops the VMs a dead daemon left, then marks every run found Queued,
    /// Starting or Running as Interrupted. A workspace that reached the VM's share is moved to
    /// the run's folder, as for a Stop. Returns the runs it changed.
    @discardableResult
    public func recover() async throws(AviaryError) -> [RunID] {
        _ = try await parts.vms.recoverAfterRestart()
        var changed: [RunID] = []
        var firstError: AviaryError?
        // Each run is handled on its own, so one failure leaves the others marked.
        for run in try await parts.records.activeRuns() where sessions[run.id] == nil {
            do {
                try await recoverOne(run)
                changed.append(run.id)
            } catch {
                firstError = firstError ?? error
            }
        }
        // E92: a recovered run is measured, and cleaned up when it is ready, off the start.
        startCleanups(changed)
        if let firstError { throw firstError }
        return changed
    }

    /// Safe after a crash between any two steps of `finish`: a workspace that was moved out
    /// already is kept and never deleted.
    private func recoverOne(_ run: Run) async throws(AviaryError) {
        if run.filesystemMode == .direct {
            // Spec 9.12: nothing of a Direct mount run is in the VM's folder but the inbox,
            // and there is no workspace or checkpoint to keep. The run folder stays (W9).
            if let vm = run.vmId { try? await parts.workspaces.discardVMFolder(vm) }
            try await parts.records.move(
                run.id, to: .interrupted, startedAt: nil, endedAt: parts.now())
            return
        }
        var kept = parts.workspaces.movedWorkspace(run: run.id) != nil
        var moveFailed = false
        if let vm = run.vmId {
            if !kept, run.state == .running || run.state == .paused {
                if (try? await parts.workspaces.finishWorkspace(run: run.id, vm: vm)) != nil {
                    kept = true
                } else {
                    // The work may still be in the VM's share: leave it for the sweep.
                    moveFailed = true
                }
            }
            if !moveFailed {
                try? await parts.workspaces.discardVMFolder(vm)
            } else {
                // Review L6: the kept folder does not keep the clones of the further folders.
                try? await parts.workspaces.discardVolumes(vm: vm)
            }
        }
        if !kept {
            try? await parts.workspaces.discardRunFolder(run.id)
            await parts.history?.removeHistory(run: run.id)
        }
        // H4: the workspace as it stands becomes an incomplete checkpoint and change set.
        if kept, let checkpoints = parts.checkpoints {
            for text in await checkpoints.recover(run: run.id) {
                parts.log("Run \(run.id.rawValue): \(text)")
            }
        }
        if let carrier = parts.carrier {
            for text in await carrier.settleCarry(run: run.id) {
                parts.log("Run \(run.id.rawValue): \(text)")
            }
        }
        try await parts.records.move(
            run.id, to: .interrupted, startedAt: nil, endedAt: parts.now())
    }

    // MARK: The run

    private func drive(_ s: RunSession) async {
        var finish: RunFinish
        do {
            try await launch(s)
            s.phase = .running
            s.reachedRunning = true
            resolveStart(s, .success(startedRun(s)))
            // A VM paused while the run was starting makes the run Paused at once.
            await applyPause(s)
            finish = await supervise(s)
        } catch {
            finish = classify(error, s)
        }
        // The cleanup runs in a task of its own, so a cancel of the run's task cannot cut it.
        let outcome = finish
        endWorkRuns.insert(s.id)
        // Ruling J1: the shells end before the save and the flush.
        closeShells(s.id)
        // Ruling M1: so do the forwarded ports.
        await closePortRelay(s.id)
        // E82: an ending run never goes on standby, and the save of the agent's state and the
        // checkpoint need its VM awake. Review L2: a VM that stays on standby is not asked
        // for the state.
        if !s.standbyWakeFailed, await !endStandby(s, cause: .stop) { s.standbyWakeFailed = true }
        await Task {
            // Plan ruling T15: the save comes after the agent exits and before the VM stops.
            await self.saveState(s, outcome)
            // H3: the checkpoint comes before the VM stops.
            await self.captureCheckpoint(s, outcome)
            await self.finish(s, outcome)
        }.value
    }

    private func startedRun(_ s: RunSession) -> RunLaunch {
        // The launch takes the client's end. The session keeps no copy, so the relay's end
        // sees the client's close (H2).
        let client = s.terminal?.client
        s.terminal?.client = nil
        return RunLaunch(
            runId: s.id, banner: s.banner, warnings: s.warnings,
            terminal: client)
    }

    /// The sequence of spec 8.8 and 3.3 up to the running agent.
    private func launch(_ s: RunSession) async throws {
        if s.phase == .queued {
            try await waitForImage(s)
        } else {
            try await chooseAgainIfGone(s)
        }
        try check(s)
        do {
            try FreeSpace.checkRun(freeBytes: try parts.freeBytes())
        } catch let error as AviaryError where error.code == .capacity {
            // Step 4 review M2, W6-D8 review M3: the free-disk refusal is the one that
            // stopping other runs can help, so it names the runs with no terminal attached.
            let hint = Self.unattachedHint(unattachedRuns(except: s.id))
            throw hint.isEmpty ? error : AviaryError(.capacity, message: error.message + " " + hint)
        }
        guard let image = s.image else {
            throw AviaryError(.internal, message: "The run has no image to boot.")
        }
        // MC-13 and M1: the image id, version and digest are stored once, before the VM starts.
        try await parts.records.setImage(s.id, image: image)

        let project = try parts.workspaces.openProject(path: s.project.path)
        s.projectShare = project
        try project.verify()
        // Task D3c: a run of several roots shares them all; the first root is also the project.
        let directRoot: URL?
        let rootsShare: (any RunDirectRootsShare)?
        if let paths = s.request.directRoots {
            directRoot = nil
            rootsShare = try openDirectRoots(s, paths)
        } else {
            directRoot = try await directMountRoot(s, project: project)
            rootsShare = nil
        }
        // Spec 9.12 step 4: the start snapshot, a record on the Mac that the VM never sees.
        if let root = directRoot, let checkpoints = parts.checkpoints,
            let text = await checkpoints.directSnapshot(
                run: s.id, projectRoot: root, limit: DirectSnapshotLimit.bytes)
        {
            note(s, text)
        }
        // Desktop plan 9.3: a run of several roots has no snapshot; a live record of the changed
        // paths takes its place.
        if let share = rootsShare, let checkpoints = parts.checkpoints,
            let text = await checkpoints.directRootsStart(run: s.id, roots: share.urls)
        {
            note(s, text)
        }
        // Ruling L5: a further folder that is refused stops the start before the VM boots.
        if !s.config.volumes.isEmpty {
            try parts.workspaces.checkVolumes(
                s.config.volumes, project: project, mountPath: s.project.path)
        }
        try check(s)

        // The secrets are read now, just before the VM and its gateway start. The coordinator
        // keeps only the placeholders.
        let id = s.id
        var plan = try RunNetworkPlan.make(
            s.config.network, agentRules: s.launch.rules,
            mcp: (s.hostMcp.rules, s.hostMcp.loopbackPorts))
        plan.mcpCredentials = RunMcpCredentials(s.hostMcp.credentials)
        // The secrets of the copied servers go to the gateway's plan only.
        s.hostMcp.credentials = []
        s.gatewayEnvironment = try await parts.gateways.prepare(
            plan, run: id,
            agentCredentials: s.launch.credentials, signIn: s.config.agentSignIn,
            handlers: RunGatewayHandlers(
                stopped: { message in Task { await self.gatewayStopped(id, message) } },
                alert: { text in Task { await self.gatewayAlert(id, text) } },
                notice: { [weak self] notice in
                    Task { await self?.gatewayNotice(id, notice) }
                }))
        s.signInStart = parts.gateways.signInStart(run: id)
        try check(s)

        let vm = try await parts.vms.start(
            RunVMStart(
                runId: s.id, image: image, cpus: s.config.cpus,
                memoryBytes: s.config.memoryBytes, share: rootsShare ?? project,
                directRoot: directRoot, directRoots: rootsShare?.urls ?? [],
                waitingForMemory: { [weak self, id = s.id] in
                    Task { await self?.waitingForMemory(id) }
                }))
        s.vm = vm
        watchVM(s, vm.id)
        try await parts.records.setVM(s.id, vm: vm.id)
        try check(s)
        if let pem = try parts.gateways.caCertificate(run: s.id) {
            guard !pem.isEmpty else {
                throw AviaryError(
                    .internal, message: "The run's network gateway has no CA certificate.")
            }
            s.caCertificate = pem
        }

        // Spec 9.12: a Direct mount shares the project itself. No copy, no history, no Mac copy.
        let isDirect = directRoot != nil || rootsShare != nil
        var workspace =
            isDirect
            ? RunWorkspaceOutcome() : try await buildWorkspace(s, project: project, vm: vm.id)
        if !isDirect, !s.config.volumes.isEmpty {
            workspace.volumes = try await parts.workspaces.buildVolumes(
                s.config.volumes, project: project, mountPath: s.project.path, run: s.id,
                vm: vm.id, config: s.config, copiedBytes: workspace.copiedBytes)
        }
        s.workspace = workspace
        // E70: the share holds the workspace now. A watcher that can't start costs the run only
        // its history.
        if !isDirect, let history = parts.history,
            let note = history.startWatching(run: s.id, vm: vm.id, exclude: s.config.exclude)
        {
            self.note(s, note)
        }
        if !isDirect { startMacCopyWatch(s, vm: vm.id, volumes: workspace.volumes) }
        try check(s)

        startPump(s, channels: vm.channels)
        try await awaitHello(s, channels: vm.channels)
        try check(s)

        let standby = makeStandby(s)
        let terminal = try parts.relays.makeRelay(
            guest: vm.channels, handlers: relayHandlers(s.id),
            run: RunRelayContext(
                runId: s.id, columns: s.request.columns, rows: s.request.rows,
                standby: StandbyTerminalGate(
                    clock: standby,
                    wake: { [id = s.id] () async throws(AviaryError) in
                        try await self.wakeFromStandby(id, cause: .input)
                    },
                    applyHold: parts.standby.applyHold(run: s.id))))
        s.terminal = terminal
        if s.request.detached == true {
            // E77: nobody holds the first terminal. Closing its client end leaves the relay
            // with no terminal, and the run goes on; a client attaches later with `attach`.
            try? s.terminal?.client?.close()
            s.terminal?.client = nil
        }
        // The terminal must be attached before the agent starts (task 10).
        await vm.channels.attachTerminal(terminal.relay)

        // Spec 9.12, W2: a guest older than Direct mount would refuse it, or worse, take the
        // project for a workspace copy.
        if isDirect, (guestProtocols[s.id] ?? 0) < GuestProtocol.firstDirectProtocol {
            throw AviaryError(.invalidState, message: Self.noDirectMountMessage)
        }
        // Desktop SSH plan, D5a: several roots need the guest of protocol 12.
        if let refusal = Self.directRootsGate(
            count: directRootMounts[s.id]?.count ?? 0, guestProtocol: guestProtocols[s.id] ?? 0)
        {
            throw refusal
        }
        // Ruling L5: a guest older than further folders can't bind them (protocol 4).
        if !workspace.volumes.isEmpty,
            (guestProtocols[s.id] ?? 0) < GuestProtocol.firstVolumesProtocol
        {
            throw AviaryError(.invalidState, message: GuestProtocol.noVolumesMessage)
        }
        // Ruling S10: a guest older than the system files cannot hold a hook set (protocol 6).
        if s.config.agentHookSet != nil, !sendsSystemFiles(s) {
            throw AviaryError(.invalidState, message: ManagedRunSettings.noHookSetMessage)
        }
        setTimer(s, .readyTimeout, after: parts.timings.readyWait)
        prepareSSH(s)
        try await vm.channels.send(.configureRun(configureRun(s, workspace)))
        try await awaitReady(s)
        s.timer?.cancel()
        try check(s)
        // Ruling M1: the guest is ready, so the forwarded ports listen. A port that can't is
        // reported in its state; the run starts anyway.
        await startPortRelay(s, channels: vm.channels)

        // Plan ruling T15: the restore comes after `ready` and before `startAgent`.
        let restored = try await restoreState(s, channels: vm.channels)
        try check(s)

        try await vm.channels.send(.startAgent(startAgent(s)))
        terminal.relay.start()

        let started = parts.now()
        try await parts.records.move(s.id, to: .running, startedAt: started, endedAt: nil)
        s.runningSince = started
        // E82: the idle time counts from the agent's start.
        parts.standby.register(standby, run: s.id, vm: vm.id)
        standby.start()
        s.banner = RunBanner.lines(
            agent: s.launch.displayName, project: s.project.name, imageVersion: image.version,
            config: s.config, workspace: workspace, network: parts.network,
            restoredState: restored, imageLabel: image.label
        ).joined(separator: "\n")
    }

    /// Review 1 of W11-DAEMON-1, M1: the image was chosen before the run had a row, so a base
    /// retention in that moment did not see the run and may have deleted the version. Now the
    /// row holds it; when the version is gone or being deleted, the image is chosen once more.
    private func chooseAgainIfGone(_ s: RunSession) async throws {
        guard let chosen = s.image, await !parts.images.isUsable(chosen) else { return }
        let again = try await parts.images.choose(
            projectId: s.project.id, agentId: s.request.agentId, settings: s.config.image)
        switch again {
        case .boot(let image, let warning):
            s.image = image
            if let warning, !s.warnings.contains(warning) { s.warnings.append(warning) }
        case .wait(let startBuild, let reason):
            // The row says Starting already; the run waits for the build as a Queued run does.
            let id = s.id.rawValue
            let progress = s.progress
            progress(RunProgress(runId: id, text: reason))
            s.image = try await parts.images.buildAndWait(
                projectId: s.project.id, agentId: s.request.agentId, settings: s.config.image,
                startBuild: startBuild,
                progress: { progress(RunProgress(runId: id, text: $0)) })
        case .fail(let message):
            throw AviaryError(.imageMissing, message: message)
        }
    }

    private func waitForImage(_ s: RunSession) async throws {
        guard case .wait(let startBuild, let reason)? = s.pendingDecision else { return }
        let id = s.id.rawValue
        let progress = s.progress
        progress(RunProgress(runId: id, text: reason))
        let image = try await parts.images.buildAndWait(
            projectId: s.project.id, agentId: s.request.agentId, settings: s.config.image,
            startBuild: startBuild,
            progress: { progress(RunProgress(runId: id, text: $0)) })
        s.image = image
        try check(s)
        try await parts.records.move(s.id, to: .starting, startedAt: nil, endedAt: nil)
        s.phase = .starting
    }

    /// Spec 8.8 step 7 with B18: after the report time the coordinator says "No response from
    /// the VM." and goes on waiting. Only the VM's stop or a Stop ends it.
    private func awaitHello(_ s: RunSession, channels: any RunGuestChannels) async throws {
        let progress = s.progress
        let id = s.id.rawValue
        let sleep = parts.sleep
        let wait = parts.timings.helloReport
        let report = Task {
            guard (try? await sleep(wait)) != nil else { return }
            progress(RunProgress(runId: id, text: GuestChannels.noResponseMessage))
        }
        do {
            guestProtocols[s.id] = try await channels.waitForHello().protocolNumber
        } catch {
            report.cancel()
            // The channels close when the VM stops, and the VM's own stop may be reported a
            // moment later than this failure, so the reason names both.
            throw AviaryError(
                error.code,
                message: "The VM has stopped or its guest channels closed before hello: "
                    + error.message)
        }
        report.cancel()
    }

    /// Waits for the guest's answer to `configureRun`. Anything but one `ready` ends the run.
    private func awaitReady(_ s: RunSession) async throws {
        while let event = await nextEvent(s) {
            switch event {
            case .guest(.ready):
                return
            case .guest(.status(let status)):
                throw AviaryError(
                    .invalidState,
                    message: "The guest refused the run's configuration: \(status.state)")
            case .guest(let message):
                throw AviaryError(
                    .invalidState,
                    message: "The guest sent \(message.typeName) before it was ready.")
            case .readyTimeout:
                throw AviaryError(
                    .invalidState, message: "The guest did not answer configureRun in time.")
            case .vmStopped, .stopRequested, .clientClosed, .relayFailed, .flood, .gatewayStopped:
                throw RunAborted()
            case .exit, .graceOver:
                continue
            }
        }
        throw AviaryError(.internal, message: "The run's events ended before the guest was ready.")
    }

    /// The agent runs. Returns how the run ends.
    private func supervise(_ s: RunSession) async -> RunFinish {
        while let event = await nextEvent(s) {
            switch event {
            case .guest(.agentExited(let exited)):
                await drainTerminal(s)
                return .completed(code: exited.code, signal: exited.signal)
            case .exit(let code, let signal):
                return .completed(code: code, signal: signal)
            case .guest(.status(let status)) where takeLateAnswer(s.id, status):
                continue
            case .guest(let message):
                return .failed("The guest sent \(message.typeName) while the agent was running.")
            case .vmStopped:
                // The gateway's death stops the VM; the stop may come before its own event.
                if gatewayEnded(s) { return .interrupted(.gatewayStopped, exit: nil) }
                return .failed("The VM stopped while the agent was running.")
            case .gatewayStopped:
                return await stopAgent(s, .gatewayStopped)
            case .relayFailed(let reason):
                return .failed(reason)
            case .flood:
                return .failed(Self.floodMessage)
            case .clientClosed:
                return await stopAgent(s, .clientClosed)
            case .stopRequested:
                return await stopAgent(s, .stopped)
            case .readyTimeout, .graceOver:
                continue
            }
        }
        return .failed("The run's events ended.")
    }

    /// `signal TERM`, then up to the grace for the agent to exit (spec 3.4).
    private func stopAgent(_ s: RunSession, _ cause: RunInterruption) async -> RunFinish {
        stoppingRuns.insert(s.id)
        // E82: a Stop resumes the VM first, so the agent gets its signal. Review L2: a VM
        // that stays on standby is not tried again at the run's end.
        if await !endStandby(s, cause: .stop) { s.standbyWakeFailed = true }
        try? await s.vm?.channels.send(.signal(.term))
        setTimer(s, .graceOver, after: parts.timings.stopGrace)
        while let event = await nextEvent(s) {
            switch event {
            case .guest(.agentExited(let exited)):
                return .interrupted(cause, exit: (exited.code, exited.signal))
            case .exit(let code, let signal):
                return .interrupted(cause, exit: (code, signal))
            case .graceOver, .vmStopped, .relayFailed, .flood:
                return .interrupted(cause, exit: nil)
            case .guest, .clientClosed, .stopRequested, .readyTimeout, .gatewayStopped:
                continue
            }
        }
        return .interrupted(cause, exit: nil)
    }

    /// After `agentExited` the client still has to get the `exit` frame. Waits for the relay to
    /// deliver it, up to the grace.
    private func drainTerminal(_ s: RunSession) async {
        setTimer(s, .graceOver, after: parts.timings.stopGrace)
        while let event = await nextEvent(s) {
            switch event {
            case .exit, .clientClosed, .relayFailed, .graceOver, .vmStopped, .flood: return
            default: continue
            }
        }
    }

    // MARK: The end

    private func finish(_ s: RunSession, _ result: RunFinish) async {
        var result = result
        // The agent's own exit, kept even when a later step turns the end into a failure (L10).
        var seenExit: (code: Int, signal: Int)?
        switch result {
        case .completed(let code, let signal): seenExit = (code, signal)
        case .interrupted(_, let exit): seenExit = exit
        case .failed: break
        }
        s.phase = .ending
        pausedRuns.remove(s.id)
        // Review L5: the coordinator forgets the VM's pause; the manager's next snapshot no
        // longer holds it either.
        if let vm = s.vm?.id { pausedVMs.remove(vm) }
        stoppingRuns.remove(s.id)
        s.timer?.cancel()
        s.pump?.cancel()
        s.terminal?.relay.close()
        closeShells(s.id)
        // Ruling M1: every end, a failed start too, closes the forwarded ports.
        await closePortRelay(s.id)
        // E70: the history stops with the run, before the VM does.
        await parts.history?.stopWatching(run: s.id)
        stopMacCopyWatch(s.id)

        var vmMayRun = false
        if let vm = s.vm, !s.vmStopped {
            do {
                _ = try await parts.vms.stop(vm.id)
            } catch  where error.code != .notFound {
                vmMayRun = true
                result = Self.failing(
                    result, "The VM could not be stopped: \(error.message)", code: error.code)
            } catch {}
        }
        s.inbox.finish()
        // Every end, a failed start too: the plan entry, the records' binding, the
        // placeholders and the gateway go.
        await parts.gateways.release(run: s.id)

        // The work of a run that reached Running is kept, whatever ended it. A run that never
        // got there has no work: its run folder goes with the rest. Every step is safe to
        // repeat, and a workspace that was moved out is never deleted (H1).
        let isDirect = s.config.filesystemMode == .direct
        if !isDirect, s.reachedRunning, let vm = s.vm, s.workspace != nil, !vmMayRun {
            do {
                s.outputFolder = try await parts.workspaces.finishWorkspace(run: s.id, vm: vm.id)
            } catch {
                result = Self.failing(
                    result, "The workspace could not be moved out of the VM: \(error.message)",
                    code: error.code)
            }
        }
        if s.outputFolder == nil { s.outputFolder = parts.workspaces.movedWorkspace(run: s.id) }
        // H24: the change set follows the checkpoint once the VM has stopped. Its notes come
        // before the report is made below.
        if s.reachedRunning, s.outputFolder != nil, let checkpoints = parts.checkpoints {
            for text in await checkpoints.makeChangeSet(run: s.id) { note(s, text) }
        }
        // Spec 9.12: a Direct mount run lists what changed since the start snapshot.
        if isDirect, s.request.directRoots == nil, s.reachedRunning, !vmMayRun,
            let checkpoints = parts.checkpoints, let root = s.projectShare?.rootURL
        {
            for text in await checkpoints.directEnd(run: s.id, projectRoot: root) {
                note(s, text)
            }
        }
        // Desktop plan 9.3: a run of several roots lists the paths its live record saw. The
        // record is stopped whatever ended the run.
        if s.request.directRoots != nil, let checkpoints = parts.checkpoints {
            let report = isDirect && s.reachedRunning && !vmMayRun
            for text in await checkpoints.directRootsEnd(run: s.id, report: report) {
                note(s, text)
            }
        }
        // Migration 11: a run that took another run's undecided Changes and has no change set
        // of its own gives them back.
        if s.carried, let carrier = parts.carrier {
            for text in await carrier.settleCarry(run: s.id) { note(s, text) }
        }
        // A workspace that could not be moved stays in the VM's folder for the sweep.
        let workLeftInVM =
            !isDirect && s.reachedRunning && s.workspace != nil && s.outputFolder == nil
        if let vm = s.vm, !vmMayRun, !workLeftInVM {
            try? await parts.workspaces.discardVMFolder(vm.id)
        } else if let vm = s.vm, !vmMayRun, !s.config.volumes.isEmpty {
            // Review L6: the kept folder does not keep the clones of the further folders.
            try? await parts.workspaces.discardVolumes(vm: vm.id)
        }
        // W9 hook: a Direct mount run that ran keeps its run folder (the recording, and the
        // start snapshot and run-end list of W9). Its project was never in the VM's folder.
        if isDirect { releaseProtectedRoot(s.id) }
        if s.outputFolder == nil, !(isDirect && s.reachedRunning) {
            // B-10: the recorder's task may still be about to create `terminal.cast`. The
            // relay was closed above; wait for the recorder to close its file, so the folder
            // is deleted with it and nothing is created in it afterwards.
            if let recorded = s.terminal?.relay as? any RunRelayRecording {
                await recorded.recordingClosed()
            }
            try? await parts.workspaces.discardRunFolder(s.id)
            await parts.history?.removeHistory(run: s.id)
        }
        // The client's end of the terminal, when the run never handed it out.
        s.terminal?.client = nil
        s.projectShare?.close()
        s.directRootsShare?.close()
        s.directRootsShare = nil

        let ended = parts.now()
        switch result {
        case .completed(let code, let signal):
            try? await parts.records.setExit(
                s.id, code: Self.exitCode(code, signal), endedAt: ended)
            try? await parts.records.move(s.id, to: .completed, startedAt: nil, endedAt: ended)
        case .interrupted(_, let exit):
            if let exit {
                try? await parts.records.setExit(
                    s.id, code: Self.exitCode(exit.code, exit.signal), endedAt: ended)
            }
            if case .interrupted(.gatewayStopped, _) = result {
                // ADR 0007: the run ends as a Stop does, with the reason kept.
                try? await parts.records.setFailure(s.id, reason: RunGateway.stoppedMessage)
                note(s, Self.gatewayStoppedNote)
            }
            try? await parts.records.move(s.id, to: .interrupted, startedAt: nil, endedAt: ended)
        case .failed(let reason, _):
            if let exit = seenExit {
                try? await parts.records.setExit(
                    s.id, code: Self.exitCode(exit.code, exit.signal), endedAt: ended)
            }
            try? await parts.records.setFailure(s.id, reason: reason)
            try? await parts.records.move(s.id, to: .failed, startedAt: nil, endedAt: ended)
        }

        let end = Self.end(of: result)
        let seconds = s.runningSince.map { Int(max(ended - $0, 0) / 1_000_000) } ?? 0
        s.phase = .ended
        s.end = end
        if case .failed(let reason, let code) = result {
            resolveStart(s, .failure(AviaryError(code, message: reason)))
        }
        resolveStart(s, .failure(AviaryError(.internal, message: "The run ended while starting.")))
        sessions[s.id] = nil
        endWorkRuns.remove(s.id)
        lateStateAnswers[s.id] = nil
        sessionFinders[s.id] = nil
        failedRestores.remove(s.id)
        setAsideRestores.remove(s.id)
        guestProtocols[s.id] = nil
        sshKeys[s.id] = nil
        directRootMounts[s.id] = nil
        s.containerTicker?.cancel()
        s.containerTicker = nil
        accessInFlight[s.id] = nil
        endContextReads(s.id)
        remember(
            s.id,
            Report(
                end: end, banner: s.banner, seconds: seconds, folder: s.outputFolder?.path,
                notes: stateNotes.removeValue(forKey: s.id) ?? []))
        for waiter in s.endWaiters { waiter.resume(returning: end) }
        s.endWaiters = []
        // E92: once the state has moved, a run that kept its work is cleaned up when its
        // Changes are final, and measured. A run being deleted is neither. Review M3: the
        // finish does not wait for it.
        // Review 1 of W11-DAEMON-1, H1: every ended run releases its hold on a base version,
        // so base retention follows every end; the Changes clean-up only a run with its work.
        startCleanups([s.id], keptWork: s.outputFolder != nil)
    }

    /// Starts the end-of-run clean-up of `ids`, one after the other, in a tracked task (review
    /// M2, M3). The task checks for a cancel before each run. Nothing starts after
    /// `stopCleanups`.
    private func startCleanups(_ ids: [RunID], keptWork: Bool = true) {
        guard let cleanup = parts.cleanup, !ids.isEmpty, !cleanupsStopped else { return }
        let log = parts.log
        let key = nextCleanupTask
        nextCleanupTask += 1
        cleanupTasks[key] = Task {
            for id in ids {
                if Task.isCancelled { break }
                let lines =
                    keptWork
                    ? await cleanup.runEnded(run: id) : await cleanup.runEndedWithoutWork(run: id)
                for line in lines { log(line) }
            }
            self.cleanupEnded(key)
        }
    }

    private func cleanupEnded(_ key: UInt64) { cleanupTasks[key] = nil }

    /// Cancels the end-of-run clean-ups and returns once they have ended, so the database can
    /// close (review M2). No clean-up starts after this call.
    public func stopCleanups() async {
        cleanupsStopped = true
        let tasks = Array(cleanupTasks.values)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
        cleanupTasks = [:]
    }

    /// For tests: the end-of-run clean-ups in progress.
    var cleanupsInFlight: Int { cleanupTasks.count }

    private func classify(_ error: any Error, _ s: RunSession) -> RunFinish {
        if let abort = s.abort {
            switch abort {
            case .stopRequested: return .interrupted(.stopped, exit: nil)
            case .clientClosed: return .interrupted(.clientClosed, exit: nil)
            case .relayFailed(let reason): return .failed(reason)
            case .flood: return .failed(Self.floodMessage)
            case .gatewayStopped: return .interrupted(.gatewayStopped, exit: nil)
            default:
                if gatewayEnded(s) { return .interrupted(.gatewayStopped, exit: nil) }
                return .failed("The VM stopped before the agent was ready.")
            }
        }
        // M3: the kind of the failure reaches the client (`capacity` is exit 69).
        if let error = error as? AviaryError { return .failed(error.message, code: error.code) }
        return .failed("The run failed: \(error)")
    }

    /// The Running runs, other than `except`, with no terminal attached, oldest first.
    private func unattachedRuns(except: RunID) -> [RunID] {
        sessions.values
            .filter { s in
                s.id != except && s.phase == .running && !stoppingRuns.contains(s.id)
                    && s.terminal.map({ $0.relay.terminalCount == 0 }) == true
            }
            .map(\.id).sorted()
    }

    /// Spec is silent on the wording (step 4 review M2): the sentence added to a `capacity`
    /// refusal. It names at most `unattachedLimit` runs, each with the command that stops it.
    static func unattachedHint(_ runs: [RunID]) -> String {
        guard !runs.isEmpty else { return "" }
        let shown = runs.prefix(unattachedLimit).map { "aviary stop \($0.rawValue)" }
        var text =
            "Runs with no terminal attached still hold memory and disk space: "
            + shown.joined(separator: ", ")
        if runs.count > unattachedLimit { text += ", and \(runs.count - unattachedLimit) more" }
        return text + "."
    }

    static let unattachedLimit = 5

    /// W6-D8 review M3: the start waits for memory that other runs hold. The client hears it as
    /// progress, with the runs that hold memory while nobody is attached.
    private func waitingForMemory(_ id: RunID) {
        guard let s = sessions[id] else { return }
        s.progress(
            RunProgress(runId: id.rawValue, text: Self.memoryWaitText(unattachedRuns(except: id))))
    }

    /// Spec is silent on the wording (review M3): the progress line of a start that waits for
    /// memory.
    static func memoryWaitText(_ runs: [RunID]) -> String {
        let wait = "Waiting for memory: other runs hold it. The run starts when one ends."
        let hint = unattachedHint(runs)
        return hint.isEmpty ? wait : wait + " " + hint
    }

    private static func failing(
        _ result: RunFinish, _ reason: String, code: AviaryError.Code = .internal
    ) -> RunFinish {
        if case .failed = result { return result }
        return .failed(reason, code: code)
    }

    private static func end(of result: RunFinish) -> RunEnd {
        switch result {
        case .completed(let code, let signal): .completed(code: code, signal: signal)
        case .interrupted(let cause, _): .interrupted(cause)
        case .failed(let reason, _): .failed(reason)
        }
    }

    /// Spec is silent on the stored code of a run the agent's signal ended. R15 gives the
    /// client 128 plus the signal number, and the run records the same number.
    static func exitCode(_ code: Int, _ signal: Int) -> Int {
        signal > 0 ? 128 + signal : code
    }

    // MARK: The Mac's copy (ruling L7)

    /// Starts the watcher of the Mac's project folder and further folders, once their baseline
    /// copies exist. It runs through standby too: the Mac's folders can change while the VM
    /// is paused, and the notice is then ready when the person comes back. A watcher that
    /// can't start costs the run only the notice.
    private func startMacCopyWatch(_ s: RunSession, vm: VMID, volumes: [RunVolume]) {
        guard let watching = parts.macCopy else { return }
        var folders = parts.workspaces.macCopyFolders(
            run: s.id, vm: vm, projectPath: s.project.path, volumes: volumes)
        guard !folders.isEmpty else { return }
        // Next version plan, E4: the watcher writes into a workspace only when the run syncs.
        if !Self.syncsFromMac(s) {
            for index in folders.indices { folders[index].workspace = nil }
        }
        let (notices, continuation) = AsyncStream<MacCopyChange>.makeStream(
            bufferingPolicy: .bufferingNewest(4))
        let records = parts.records
        let log = parts.log
        let id = s.id
        // One task writes the notices in order, so a later notice never lands before an
        // earlier one.
        Task {
            for await notice in notices {
                do throws(AviaryError) {
                    try await records.recordMacCopyChange(id, notice)
                } catch {
                    log(
                        "Run \(id.rawValue): the notice of a changed Mac copy was not written: "
                            + error.message)
                }
            }
        }
        if let note = watching.startWatching(
            run: id, folders: folders, exclude: s.config.exclude,
            vmLocalNames: s.config.vmLocalNames, send: { continuation.yield($0) })
        {
            continuation.finish()
            self.note(s, note)
            return
        }
        macCopyNotices[id] = continuation
    }

    /// Ruling M1: opens the listeners of the run's forwarded ports, with their states written
    /// in order by one task. The binds run on the relay's own queue, not on this actor; the
    /// relay is in `portRelays` before the first suspension, so an end meanwhile closes it.
    private func startPortRelay(_ s: RunSession, channels: any RunGuestChannels) async {
        guard !s.config.ports.isEmpty, portRelays[s.id] == nil else { return }
        let (states, continuation) = AsyncStream<PortForwardState>.makeStream()
        let records = parts.records
        let log = parts.log
        let id = s.id
        Task {
            for await state in states {
                do throws(AviaryError) {
                    try await records.recordPortForwardState(id, state)
                } catch {
                    log("Run \(id.rawValue): a port state was not written: " + error.message)
                }
            }
        }
        let relay = PortRelay(
            runId: id.rawValue, entries: s.config.ports, guestProtocol: guestProtocols[id],
            opener: channels, emit: { continuation.yield($0) })
        portRelays[id] = relay
        portStates[id] = continuation
        await relay.open()
        // Review 3, B-M1: the run may have ended while `open()` ran with the actor free.
        if portRelays[id] !== relay { await relay.close(final: true) }
    }

    /// Closes the run's listeners and forwarded connections for good. `close()` returns only
    /// after a close under way (standby) has sent its states, so the stream ends after them.
    private func closePortRelay(_ id: RunID) async {
        guard let relay = portRelays.removeValue(forKey: id) else { return }
        await relay.close(final: true)
        portStates.removeValue(forKey: id)?.finish()
    }

    /// The listeners of a run's forwarded ports, for tests.
    func portRelay(_ id: RunID) -> PortRelay? { portRelays[id] }

    /// Stops the watcher at every end of the run, a failed start too.
    private func stopMacCopyWatch(_ id: RunID) {
        parts.macCopy?.stopWatching(run: id)
        macCopyNotices.removeValue(forKey: id)?.finish()
    }

    // MARK: The gateway

    static let gatewayStoppedNote =
        "The run ended because its \(RunGateway.stoppedMessage)."

    /// Whether the run's gateway ended on its own. Read from the gateways too, since the VM's
    /// stop can reach the run before the gateway's own event does.
    private func gatewayEnded(_ s: RunSession) -> Bool {
        if s.gatewayStopped == nil, let message = parts.gateways.stoppedMessage(run: s.id) {
            s.gatewayStopped = message
        }
        return s.gatewayStopped != nil
    }

    private func gatewayStopped(_ id: RunID, _ message: String) {
        guard let s = sessions[id] else { return }
        s.gatewayStopped = s.gatewayStopped ?? message
        deliver(id, .gatewayStopped(message))
    }

    /// Ruling G5, C8: the alert blocked the request; the run goes on with a note.
    private func gatewayAlert(_ id: RunID, _ text: String) {
        guard let s = sessions[id] else { return }
        note(s, text)
    }

    /// Premium plan ruling G5: a notice of the run's gateway goes to the run's trace, as a
    /// `system` event of the daemon.
    private func gatewayNotice(_ id: RunID, _ notice: RunHostNotice) async {
        guard sessions[id] != nil else { return }
        do throws(AviaryError) {
            try await parts.records.recordHostNotice(id, notice)
        } catch {
            parts.log("Run \(id.rawValue): a notice was not written: " + error.message)
        }
    }

    /// Adds an allow rule to a live run's gateway (ruling G1). A run that is not live is
    /// refused with `invalidState`.
    public func push(allowRule rule: GatewayRule, run id: RunID) async throws(AviaryError) {
        guard let s = sessions[id], s.phase < .ending else {
            throw AviaryError(
                .invalidState,
                message: "The run \(id.rawValue) is not live, so the rule cannot be added to it.")
        }
        try await parts.gateways.push(allowRule: rule, run: id)
    }

    /// Takes a rule added during a live run out of its gateway (amendment C16). A run that is
    /// not live is refused with `invalidState`.
    public func push(removeRule ruleId: String, run id: RunID) async throws(AviaryError) {
        guard let s = sessions[id], s.phase < .ending else {
            throw AviaryError(
                .invalidState,
                message: "The run \(id.rawValue) is not live, so no rule can be removed from it.")
        }
        try await parts.gateways.push(removeRule: ruleId, run: id)
    }

    // MARK: Events

    private static let floodMessage =
        "The guest sent too many control messages before they were read."

    /// Delivers an event from outside the run's own task (a relay handler, the VM watcher,
    /// `stop`). A run that has not reached Running is cut short at once.
    private func deliver(_ id: RunID, _ event: RunEvent) {
        guard let s = sessions[id], s.phase < .ending else { return }
        if case .vmStopped = event { s.vmStopped = true }
        s.inbox.post(event)
        if s.phase < .running, event.abortsStart {
            if s.abort == nil { s.abort = event }
            s.driveTask?.cancel()
        }
    }

    private func nextEvent(_ s: RunSession) async -> RunEvent? {
        await s.inbox.next()
    }

    /// Throws when something asked to end the run while it was starting.
    private func check(_ s: RunSession) throws {
        if s.abort != nil { throw RunAborted() }
    }

    private func setTimer(_ s: RunSession, _ event: RunEvent, after wait: Duration) {
        s.timer?.cancel()
        let inbox = s.inbox
        let sleep = parts.sleep
        s.timer = Task {
            guard (try? await sleep(wait)) != nil else { return }
            inbox.post(event)
        }
    }

    private func watchVM(_ s: RunSession, _ vm: VMID) {
        let id = s.id
        let host = parts.vms
        Task {
            await host.waitUntilStopped(vm)
            self.deliver(id, .vmStopped)
        }
    }

    private func startPump(_ s: RunSession, channels: any RunGuestChannels) {
        let id = s.id
        let inbox = s.inbox
        let containers = s.containers
        s.pump = Task {
            for await message in channels.inbound {
                // K4 review SF-3: container frames go to their own bounded buffer, never to
                // the inbox, so a log flood cannot end the run.
                if containers.receive(message, at: Date().epochMicroseconds) { continue }
                // Rulings S6, S9: a context answer goes to the call that waits for it, never
                // to the run's events.
                switch message {
                case .contextListed, .contextData:
                    self.contextAnswer(id, message)
                    continue
                // Amendment C66, tier 2: a mode report is never one of the run's events, so
                // no wait of the run reads it as an unexpected message.
                case .permissionMode(let mode):
                    await self.permissionModeReported(id, mode)
                    continue
                // C6: the agent's access request is answered on its own, never as an event.
                case .accessRequest(let request):
                    self.accessRequested(id, request, channels: channels)
                    continue
                default: break
                }
                guard inbox.postGuest(message) else {
                    self.deliver(id, .flood)
                    return
                }
            }
        }
    }

    private func relayHandlers(_ id: RunID) -> TerminalRelayHandlers {
        TerminalRelayHandlers(
            clientClosed: { [weak self] in
                Task { await self?.deliver(id, .clientClosed) }
            },
            failed: { [weak self] reason in
                Task { await self?.deliver(id, .relayFailed(reason)) }
            },
            exitDelivered: { [weak self] code, signal in
                Task { await self?.deliver(id, .exit(code: code, signal: signal)) }
            })
    }

    // MARK: One-shot results

    private func resolveStart(_ s: RunSession, _ result: Result<RunLaunch, AviaryError>) {
        guard !s.startResolved else { return }
        s.startResolved = true
        if let waiter = s.startWaiter {
            waiter.resume(returning: result)
            s.startWaiter = nil
        } else {
            s.startResult = result
        }
    }

    private func waitForEnd(_ s: RunSession) async -> RunEnd {
        if let end = s.end { return end }
        return await withCheckedContinuation { continuation in
            if let end = s.end {
                continuation.resume(returning: end)
            } else {
                s.endWaiters.append(continuation)
            }
        }
    }

    private func remember(_ id: RunID, _ report: Report) {
        reports[id] = report
        reportOrder.append(id)
        while reportOrder.count > Self.reportLimit {
            reports[reportOrder.removeFirst()] = nil
        }
    }

    // MARK: Request checks and the run row

    /// R2: what v1 refuses. The CLI refuses these first; the daemon does not trust it.
    private static func refuseUnsupported(_ request: StartRunRequest) throws(AviaryError) {
        if let user = request.guestUser, !user.isAgent {
            throw notInThisVersion("guest user \(user.name)")
        }
        if request.changeApply == .automatic {
            throw notInThisVersion("automatic apply")
        }
    }

    /// The task text's arguments (amendment C69); empty without a prompt. The start refused a
    /// prompt the definition cannot take, so nil here passes nothing.
    static func promptArguments(_ s: RunSession) -> [String] {
        guard let prompt = s.request.prompt else { return [] }
        return s.launch.promptArguments(prompt) ?? []
    }

    private static func refuseUnsupported(_ config: FrozenRunConfig) throws(AviaryError) {
        // Spec 9.12: a Direct mount run has no further folders: they are copies, and a Direct
        // mount shares only the project. Spec is silent; the plainest reading.
        if config.filesystemMode == .direct, !config.volumes.isEmpty {
            throw AviaryError(
                .configInvalid,
                message: "A Direct mount run takes no further folders (run.volumes). Remove "
                    + "them, or use --fs isolated.")
        }
        if !config.guestUser.isAgent {
            throw notInThisVersion("guest user \(config.guestUser.name)")
        }
        if config.changeApply == .automatic {
            throw notInThisVersion("automatic apply")
        }
    }

    // MARK: Direct mount (spec 9.12, 3.13)

    /// The paths of a Direct mount run that the guest binds read-only, when they exist
    /// (shared folder plan, section 3): the files that run with no command from the person.
    public static let directProtectedPaths = [
        ".git/hooks", ".git/config", ".gitmodules", ".gitattributes",
        ".claude", ".codex", ".cursor", ".factory", ".mcp.json", ".vscode", ".idea", ".zed",
        ".husky", ".pre-commit-config.yaml", "lefthook.yml", ".lefthook.yml", ".envrc",
    ]

    /// Said when the guest is older than Direct mount (guest protocol 11).
    static let noDirectMountMessage =
        "This run's image is older than Direct mount. Rebuild the image (aviary image build), "
        + "or use --fs isolated."

    private static func directKey(_ s: RunSession) -> String { "\(s.project.id)" }

    /// Spec 3.13: refuses a second Direct mount run of the same project while one is active
    /// or starting.
    private func refuseSecondDirect(_ s: RunSession) throws(AviaryError) {
        let key = Self.directKey(s)
        let other =
            directStarts[key]
            ?? sessions.values.first {
                $0.id != s.id && $0.phase < .ended && $0.config.filesystemMode == .direct
                    && Self.directKey($0) == key
            }
        guard let other else { return }
        if other.isDesktop {
            throw AviaryError(
                .conflict,
                message: "\(s.project.name) is shared by the Desktop run (Claude Desktop, "
                    + "\(other.id.rawValue)). Stop it with `aviary stop \(other.id.rawValue)`, "
                    + "or take the folder out of the Desktop run in Settings, then try again.")
        }
        throw AviaryError(
            .conflict,
            message: "\(s.project.name) is already mounted directly by "
                + "\(other.launch.displayName) (\(other.id.rawValue)). Use --fs isolated or wait.")
    }

    /// For a Direct mount run: the verified project root the VM shares, put on
    /// `ProtectedRoots` so no delete of Aviary reaches it, and the secret list of 9.12 step 3
    /// noted. Nil for an Isolated workspace run.
    private func directMountRoot(
        _ s: RunSession, project: any RunProjectShare
    ) async throws(AviaryError) -> URL? {
        guard s.config.filesystemMode == .direct else { return nil }
        guard let root = project.rootURL else {
            throw AviaryError(.internal, message: "The project root was not opened by Aviary.")
        }
        if let folder = project.sensitiveHomeFolder {
            throw AviaryError(
                .shareRefused,
                message: "\(root.path) is in \(folder), which holds keys, settings and programs "
                    + "that run with no command. Aviary refuses it as a Direct mount root. Use "
                    + "--fs isolated.")
        }
        if let conflict = overlapConflict(root.path, except: s.id) { throw conflict }
        if protectedRoots[s.id] == nil {
            ProtectedRoots.shared.protect(root.path)
            protectedRoots[s.id] = root.path
        }
        let secrets = await parts.workspaces.scanSecrets(
            project: project, exclude: s.config.exclude)
        s.secretScan = secrets
        if let text = secrets.summary {
            note(s, "Direct mount: \(text).")
            // Spec 9.12 step 3: the person hears the count at the start, not only at the end.
            s.progress(RunProgress(runId: s.id.rawValue, text: Self.secretStartText(text)))
        }
        return root
    }

    /// The progress line that the CLI keeps on screen at the start of a Direct mount run.
    static func secretStartText(_ summary: String) -> String {
        "Direct mount: \(summary)."
    }

    /// The refusal for `path` when it overlaps a root another run holds, or nil. A Desktop run
    /// is named, with how to stop it.
    private func overlapConflict(_ path: String, except id: RunID?) -> AviaryError? {
        var held: [(RunID, String)] = []
        for (run, root) in protectedRoots where run != id { held.append((run, root)) }
        for (run, roots) in protectedMultiRoots where run != id {
            for root in roots { held.append((run, root)) }
        }
        guard let hit = held.first(where: { DirectRootRules.overlaps(path, $0.1) }) else {
            return nil
        }
        if sessions[hit.0]?.isDesktop == true {
            return AviaryError(
                .conflict,
                message: "\(path) overlaps \(hit.1), which the Desktop run (Claude Desktop, "
                    + "\(hit.0.rawValue)) shares. Stop it with `aviary stop \(hit.0.rawValue)`, "
                    + "or take the folder out of the Desktop run in Settings, then try again.")
        }
        return AviaryError(
            .conflict,
            message: "\(path) overlaps \(hit.1), which another Direct mount run "
                + "holds. Use --fs isolated or wait.")
    }

    /// Task D3c: opens the roots of a run of several folders, refuses any that overlaps a root
    /// another run holds, and puts them on `ProtectedRoots`, as `directMountRoot` does for one.
    private func openDirectRoots(
        _ s: RunSession, _ paths: [String]
    ) throws(AviaryError) -> any RunDirectRootsShare {
        let share: any RunDirectRootsShare
        if s.isDesktop, let opened = desktopPreopened {
            // The Desktop run opened each root once already (`startDesktopRun`).
            desktopPreopened = nil
            share = opened
        } else {
            share = try parts.workspaces.openDirectRoots(paths: paths)
        }
        s.directRootsShare = share
        let urls = share.urls
        for url in urls {
            if let conflict = overlapConflict(url.path, except: s.id) { throw conflict }
        }
        if protectedMultiRoots[s.id] == nil {
            for url in urls { ProtectedRoots.shared.protect(url.path) }
            protectedMultiRoots[s.id] = urls.map(\.path)
        }
        // Desktop SSH plan, 9.4: the folders the person chose "Always" for start writable.
        var writable: [String] = []
        if s.isDesktop, let setup = parts.desktop {
            writable = try DesktopRun.writableList(setup: setup)
        }
        setDirectRoots(s.id, urls, writable: writable)
        return share
    }

    private func releaseProtectedRoot(_ id: RunID) {
        for path in protectedMultiRoots.removeValue(forKey: id) ?? [] {
            ProtectedRoots.shared.release(path)
        }
        if let path = protectedRoots.removeValue(forKey: id) {
            ProtectedRoots.shared.release(path)
        }
    }

    private static func notInThisVersion(_ what: String) -> AviaryError {
        AviaryError(.invalidState, message: "\(what): not in this version of Aviary.")
    }

    /// The working folder inside the guest: the request's folder, which must be the project
    /// root or below it, moved to the project's own path. Both are resolved to real paths and
    /// the relative part is taken against the resolved project root `mount` (M5), so a root
    /// found above the client's folder or reached through a link gives the right folder. A
    /// folder with a `..` component is refused before anything is resolved. A path that does
    /// not exist is taken as written.
    static func workingFolder(
        _ request: StartRunRequest, mount: String
    ) throws(AviaryError) -> String {
        let folder = request.workingFolder
        guard request.projectRoot.hasPrefix("/"), folder.hasPrefix("/"), mount.hasPrefix("/") else {
            throw AviaryError(.invalidState, message: "The folders of a run must be absolute.")
        }
        let text = folder.split(separator: "/", omittingEmptySubsequences: true)
        guard !text.contains(".."), !text.contains(".") else {
            throw outside(folder, mount)
        }
        let parts = real(folder).split(separator: "/", omittingEmptySubsequences: true)
        let base = real(mount).split(separator: "/", omittingEmptySubsequences: true)
        guard !base.contains(".."), parts.count >= base.count,
            Array(parts.prefix(base.count)) == base
        else {
            throw outside(folder, mount)
        }
        let rest = parts.dropFirst(base.count)
        return rest.isEmpty ? mount : mount + "/" + rest.joined(separator: "/")
    }

    private static func outside(_ folder: String, _ root: String) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The working folder \(folder) is not inside the project \(root).")
    }

    private static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func row(_ s: RunSession, state: RunState) -> Run {
        let config = s.config
        var run = Run(
            id: s.id, projectId: s.project.id, agentId: s.request.agentId, state: state,
            cwd: s.workingFolder,
            // Spec is silent on redaction: the arguments of the user are not stored until the
            // redaction rules exist (M3). The program of the agent's definition is.
            argv: Array(s.launch.argv.prefix(1)),
            profile: config.profile, filesystemMode: config.filesystemMode,
            guestUser: config.guestUser, guestUid: config.guestUser.isAgent ? 1000 : nil,
            guestPrivileged: config.guestUser.isRoot, networkMode: config.networkMode,
            changeApply: config.changeApply, effectiveConfig: config.effectiveConfig,
            configOrigins: config.configOrigins, configHash: config.configHash)
        // Spec 9.12: a Direct mount run has no change set. The run-end list (W9) adds the file
        // count, or sets `none`.
        if config.filesystemMode == .direct { run.changeStatus = .direct }
        return run
    }

    // MARK: The guest's messages

    private static let passedVariables: Set<String> = ["TERM", "COLORTERM", "LANG"]

    /// Only the variables of spec 3.3 step 2 pass from the client: `TERM`, `COLORTERM`, `LANG`
    /// and `LC_*`. The configuration's variables and the agent definition's come after them.
    static func environment(_ s: RunSession) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in s.request.environment
        where passedVariables.contains(key) || key.hasPrefix("LC_") {
            out[key] = value
        }
        out["TERM"] = s.request.term
        if s.request.agentId == AgentGuide.agentId {
            out.merge(AgentGuide.quietEnvironment) { _, new in new }
        }
        // Amendment C81 (replaces the subagent part of C74): Aviary no longer forces one
        // subagent model, since that variable overrides the model the agent names per call.
        // The agent chooses each subagent's model and effort by its task (`AgentGuide`).
        out.merge(s.config.environment) { _, new in new }
        out.merge(s.launch.environment) { _, new in new }
        return out
    }

    private func configureRun(_ s: RunSession, _ workspace: RunWorkspaceOutcome) -> ConfigureRun {
        let folders = workspace.volumes.map(\.mountPath)
        let isDirect = s.config.filesystemMode == .direct
        return ConfigureRun(
            runId: s.id.rawValue, filesystemMode: isDirect ? .direct : .isolated,
            mountPath: s.project.path,
            // Spec is silent: the guest user's gid and home. `agent` is uid and gid 1000.
            guestUser: RunGuestUser(name: "agent", uid: 1000, gid: 1000, home: "/home/agent"),
            workingFolder: s.workingFolder,
            // The placeholders come last, so no other variable can replace one.
            environment: Self.environment(s).merging(s.gatewayEnvironment) { _, new in new },
            // E81: the resume arguments come after the agent's own, before the person's.
            // C33: the model and effort arguments come right after the agent's own.
            // C45: the context size arguments come after them, before the resume arguments.
            // C46: the MCP allowlist's arguments come after the context size arguments.
            // C69: the task text comes last, after `--`, as the definition's `promptArgs` say.
            // F4: the sign-in way's own arguments come right after the agent's.
            // Task D3c: the Desktop run's program takes none of them.
            argv: s.isDesktop
                ? s.launch.argv
                : s.launch.argv + s.signInStart.launchArgs
                    + (s.config.skipPermissions ? s.launch.skipPermissionsArgs : [])
                    + s.modelArgs + s.mcpArgs + s.resumeArgs
                    + s.config.agentArguments + s.request.arguments + Self.promptArguments(s),
            caCertificate: s.caCertificate, vmLocalFolders: workspace.vmLocalFolders,
            // C46: the MCP allowlist's file, only when the list is set.
            homeFiles: (s.mcpFile.map { [$0] } ?? []) + memoryCopy(s, folders: folders).home
                + s.signInStart.homeFiles,
            persist: keepsState(s) ? s.launch.persist : [], volumes: workspace.volumes,
            forwardPorts: forwardPorts(s),
            // Ruling S1: a guest before protocol 6 gets neither field; stage 2 still holds.
            systemFiles: sendsSystemFiles(s)
                ? (managedFile(s).map { [$0] } ?? []) + memoryCopy(s, folders: folders).system : [],
            contextFiles: sendsContextFiles(s)
                ? ManagedRunSettings.contextFiles(s.launch.context) : [],
            protectedPaths: isDirect
                ? ProjectAllowedPaths.sent(
                    all: Self.directProtectedPaths,
                    allowed: parts.allowedPaths(s.project.id))
                : [],
            // Desktop SSH plan, D3b: set in `prepareSSH`, only for a guest that has the gate.
            ssh: sshKeys[s.id].map { ConfigureRunSSH(authorizedKey: $0) },
            directRoots: directRootMounts[s.id] ?? [])
    }

    // MARK: Direct mount of several folders (desktop SSH plan, D5a)

    /// The guest's entries for the verified roots, in order: `root<N>` and the Mac path.
    /// `writable` are the Desktop run's always-writable folders (desktop SSH plan, 9.4); each
    /// goes to the root it lies in.
    static func directRootMounts(_ roots: [URL], writable: [String] = []) -> [DirectRootMount] {
        let byRoot = DesktopRun.writable(for: roots.map(\.path), listed: writable)
        return roots.enumerated().map {
            DirectRootMount(
                subpath: ConfigureRun.directRootSubpath($0.offset), mountPath: $0.element.path,
                writable: byRoot[$0.offset].isEmpty ? nil : byRoot[$0.offset])
        }
    }

    /// Sets the roots the run's `configureRun` carries (task D3c calls this once the roots are
    /// opened).
    func setDirectRoots(_ id: RunID, _ roots: [URL], writable: [String] = []) {
        directRootMounts[id] =
            roots.isEmpty ? nil : Self.directRootMounts(roots, writable: writable)
    }

    /// The refusal for a run of several roots whose guest is older than protocol 12, or nil.
    static func directRootsGate(count: Int, guestProtocol: Int) -> AviaryError? {
        guard count > 0, guestProtocol < GuestProtocol.firstSSHProtocol else { return nil }
        return AviaryError(
            .invalidState,
            message: "The run's guest does not take several Direct mount folders; update "
                + "Aviary's base image.")
    }

    /// The guide of the run (amendment C83), filled in from what the run knows. Nil when the
    /// agent's definition names no `guidePath`. Stage C sets `hasRequestCommand` and stage E
    /// `filesSyncFromMac`.
    ///
    /// C6: the guide names `aviary-request` only for a guest of protocol 9 or later
    /// (`guestProtocol`); an older guest has no such command.
    static func guide(
        _ s: RunSession, folders: [String] = [], guestProtocol: Int? = nil
    ) -> String? {
        guard s.launch.guidePath != nil else { return nil }
        return AgentGuide.text(
            AgentGuide.Facts(
                network: AgentGuide.Network(s.config.networkMode),
                workspaceIsCopy: s.config.filesystemMode == .isolated,
                projectPath: s.project.path, forwardedPorts: portList(s), furtherFolders: folders,
                hasRequestCommand: (guestProtocol ?? 0) >= GuestProtocol.firstAccessRequestProtocol,
                filesSyncFromMac: syncsFromMac(s),
                hasContainers: (guestProtocol ?? 0) >= GuestProtocol.firstContainersProtocol,
                isDirect: s.config.filesystemMode == .direct
            ))
    }

    /// True when files changed on the Mac reach the run's workspace (next version plan, E4):
    /// `run.filesystem.syncFromMac` is on and the workspace is a copy.
    static func syncsFromMac(_ s: RunSession) -> Bool {
        s.config.syncFromMac && s.config.filesystemMode == .isolated
    }

    /// The distinct guest ports the run forwards, as `forwardPorts` sends them.
    private static func portList(_ s: RunSession) -> [Int] {
        var seen = Set<Int>()
        return s.config.ports.map(\.guestPort).filter { seen.insert($0).inserted }
    }

    /// Design C72: the read-only notebook copy of a linked pair.
    private func memoryCopy(
        _ s: RunSession, folders: [String] = []
    ) -> (system: [RunSystemFile], home: [RunHomeFile]) {
        let copy = RunMemoryCopy.files(
            agentId: s.request.agentId, notebook: s.memoryNotebook, managed: managedFile(s),
            systemFiles: sendsSystemFiles(s), ownImage: RunMemoryCopy.isOwnImage(s.image?.id),
            guide: Self.guide(s, folders: folders, guestProtocol: guestProtocols[s.id]),
            guidePath: s.launch.guidePath)
        // A run that was queued for its image gets the copy's note now.
        if !s.memoryCopyNoted, let text = copy.note {
            s.memoryCopyNoted = true
            restoreNote(s, text)
        }
        return (copy.system, copy.home)
    }

    /// The managed settings file this run's guest gets. Amendment C66, tier 2: a guest of
    /// protocol 8 or later gets the file with the `report-mode` hook; an older guest has no
    /// such command (it would exit 2, and a prompt hook that exits 2 blocks every prompt), so
    /// it gets the file without it.
    private func managedFile(_ s: RunSession) -> RunSystemFile? {
        guard (guestProtocols[s.id] ?? 0) >= GuestProtocol.firstPermissionModeProtocol else {
            return s.managedFile
        }
        if let text = s.managedReportNote {
            s.managedReportNote = nil
            restoreNote(s, text)
        }
        return s.managedFileWithReport ?? s.managedFile
    }

    /// Ruling S1: `systemFiles` reach a guest of protocol 6 or later only.
    private func sendsSystemFiles(_ s: RunSession) -> Bool {
        (guestProtocols[s.id] ?? 0) >= GuestProtocol.firstSystemFilesProtocol
    }

    /// Ruling S1: `contextFiles` reach a guest of protocol 6 or later only.
    private func sendsContextFiles(_ s: RunSession) -> Bool {
        (guestProtocols[s.id] ?? 0) >= GuestProtocol.firstContextFilesProtocol
    }

    /// Ruling M1: the guest ports the guest may dial, once each. A guest before protocol 5
    /// gets none: the field is not sent, and the ports are reported `failed`.
    private func forwardPorts(_ s: RunSession) -> [Int] {
        guard (guestProtocols[s.id] ?? 0) >= GuestProtocol.firstPortForwardProtocol else {
            return []
        }
        return Self.portList(s)
    }

    private func startAgent(_ s: RunSession) -> StartAgent {
        StartAgent(
            columns: s.request.columns, rows: s.request.rows, term: s.request.term,
            stdin: AgentStream(rawValue: s.request.stdin.rawValue) ?? .tty,
            stdout: AgentStream(rawValue: s.request.stdout.rawValue) ?? .tty,
            stderr: AgentStream(rawValue: s.request.stderr.rawValue) ?? .tty)
    }
}

// MARK: Saved agent state (plan ruling T15)

extension RunCoordinator {
    /// True when the run restores and saves the agent's state: the agent has `persist` entries,
    /// the request did not ask for `--no-saved-state`, and a store exists.
    fileprivate func keepsState(_ s: RunSession) -> Bool {
        keepsState(request: s.request, launch: s.launch)
    }

    fileprivate func keepsState(request: StartRunRequest, launch: RunAgentLaunch) -> Bool {
        !launch.persist.isEmpty && request.noSavedState != true
            && parts.workspaces.agentStates != nil
    }

    /// The run's workspace: from the project, or, for a resume of a run whose Changes are not
    /// decided, from that run's saved copies, with its change set carried into this run. A build
    /// that fails gives the source its Changes back.
    private func buildWorkspace(
        _ s: RunSession, project: any RunProjectShare, vm: VMID
    ) async throws(AviaryError) -> RunWorkspaceOutcome {
        guard let source = s.carrySource else {
            return try await parts.workspaces.buildWorkspace(
                project: project, run: s.id, vm: vm, config: s.config)
        }
        guard let carrier = parts.carrier else {
            throw Self.resumeRefused(source, "its changes are not decided yet")
        }
        let carry = try await carrier.carry(source: source, into: s.id)
        do {
            let workspace = try await parts.workspaces.buildCarriedWorkspace(
                carry, project: project, run: s.id, vm: vm, config: s.config)
            s.carried = true
            await carrier.carryBuilt(into: s.id)
            return workspace
        } catch {
            await carrier.releaseCarry(into: s.id)
            throw error
        }
    }

    /// What E81 asks before a run resumes another: the checked arguments and the old run,
    /// the first run of its chain of resumes and the id the new run takes.
    struct ResumePlan {
        var source: Run
        var arguments: [String]
        var chainRoot: RunID
        var newRun: RunID
    }

    /// What `resumeCheck` found: a run of the chain is live, or the resume goes on.
    enum ResumeStep {
        case live(RunID)
        case plan(ResumePlan)
    }

    /// Checks `request.resumeOf` (ruling E81) and builds the arguments. Nil when the request
    /// does not resume; `.live` when a run of the same chain of resumes is live or being
    /// started (owner's rule of 11 December 2026). Otherwise the resume goes on from the
    /// chain's newest ended run (`resumeTarget`) and the chain is reserved for it. Refuses with
    /// `notFound` for text that is not a run id and for a run that does not exist, `conflict`
    /// for a run of another project or agent, and `invalidState` for a run whose changes were
    /// carried already or whose undecided changes can't be carried, or that has no agent
    /// state to resume from.
    fileprivate func resumeCheck(
        _ request: StartRunRequest, project: ProjectRecord, launch: RunAgentLaunch
    ) async throws(AviaryError) -> ResumeStep? {
        guard let text = request.resumeOf else { return nil }
        guard let id = RunID(rawValue: text) else {
            throw AviaryError(.notFound, message: "\"resumeOf\" is not a run id.")
        }
        guard let source = try await parts.records.storedRun(id) else {
            if sessions[id] != nil { return .live(id) }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard source.projectId == project.id, source.agentId == request.agentId else {
            throw AviaryError(
                .conflict,
                message: "The run \(id.rawValue) belongs to another project or agent.")
        }
        let chain = try await chainRuns(of: source)
        if let live = liveRun(of: chain) { return .live(live) }
        let target = Self.resumeTarget(chain.runs, requested: source)
        let answer = try await resumeAnswer(target, request: request, launch: launch)
        // Checked again after the last wait, then reserved with no wait between: two resumes
        // of one chain never both pass.
        if let live = liveRun(of: chain) { return .live(live) }
        switch answer {
        case .refused(let why): throw Self.resumeRefused(id, why)
        case .live(let live): return .live(live)
        case .resumes(let arguments):
            let newRun = parts.newRunID()
            chainStarts[chain.root] = newRun
            return .plan(
                ResumePlan(
                    source: target, arguments: arguments, chainRoot: chain.root, newRun: newRun))
        }
    }

    /// Ends the reservation of `root` if `newRun` still holds it.
    private func releaseChain(_ root: RunID, _ newRun: RunID) {
        if chainStarts[root] == newRun { chainStarts[root] = nil }
    }

    /// The stored runs of `source`'s chain of resumes and its first run. Runs of another
    /// project or agent are left out. Bounded, so a broken `resumeOf` loop ends.
    fileprivate func chainRuns(
        of source: Run
    ) async throws(AviaryError) -> (root: RunID, runs: [Run]) {
        let limit = 10_000
        var top = source
        var seen: Set<RunID> = [source.id]
        while seen.count < limit, let text = top.resumeOf, let parent = RunID(rawValue: text),
            !seen.contains(parent), let run = try await parts.records.storedRun(parent),
            run.projectId == source.projectId, run.agentId == source.agentId
        {
            seen.insert(parent)
            top = run
        }
        var runs = [top]
        var next = [top.id]
        var members: Set<RunID> = [top.id]
        while let id = next.popLast(), members.count < limit {
            for run in try await parts.records.resumes(of: id)
            where run.projectId == source.projectId && run.agentId == source.agentId
                && !members.contains(run.id)
            {
                members.insert(run.id)
                runs.append(run)
                next.append(run.id)
            }
        }
        return (top.id, runs)
    }

    /// The live run of a chain, if any: one being started by a resume, one this daemon drives,
    /// or one the store holds as Queued, Starting, Running or Paused. The newest wins.
    private func liveRun(of chain: (root: RunID, runs: [Run])) -> RunID? {
        if let starting = chainStarts[chain.root] { return starting }
        let live = chain.runs.filter { run in
            if sessions[run.id] != nil { return true }
            switch run.state {
            case .queued, .starting, .running, .paused: return true
            case .completed, .failed, .interrupted: return false
            }
        }
        return live.map(\.id).max { $0.rawValue < $1.rawValue }
    }

    /// The run a resume of `requested` goes on from (owner's rule of 11 December 2026): the
    /// chain's newest ended run that started and has an agent session; else its newest ended
    /// run that started. A run that failed before it started is skipped; when no run of the
    /// chain started, `requested` falls back to its source while it did not start.
    static func resumeTarget(_ chain: [Run], requested: Run) -> Run {
        let started = chain.filter { run in
            guard run.startedAt != nil else { return false }
            switch run.state {
            case .completed, .failed, .interrupted: return true
            case .queued, .starting, .running, .paused: return false
            }
        }.sorted { $0.id.rawValue > $1.id.rawValue }
        if let run = started.first(where: { $0.agentSessionId != nil }) ?? started.first {
            return run
        }
        let byId = Dictionary(chain.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var run = requested
        var seen: Set<RunID> = [run.id]
        while run.startedAt == nil, let text = run.resumeOf, let parent = RunID(rawValue: text),
            !seen.contains(parent), let found = byId[parent]
        {
            seen.insert(parent)
            run = found
        }
        return run
    }

    /// What a resume of `source` would meet now (ruling E81), without starting anything: the
    /// checked arguments, or why it is refused. The checks after the run was found and matched
    /// `request`'s project and agent; `resumeCheck` and `resumeRefusals` share it. `.live` is
    /// the answer of a chain with a live run.
    enum ResumeAnswer: Equatable {
        case resumes([String])
        case refused(String)
        case live(RunID)
    }

    fileprivate func resumeAnswer(
        _ source: Run, request: StartRunRequest, launch: RunAgentLaunch
    ) async throws(AviaryError) -> ResumeAnswer {
        if sessions[source.id] != nil { return .live(source.id) }
        switch source.state {
        case .queued, .starting, .running, .paused:
            return .live(source.id)
        case .completed, .failed, .interrupted: break
        }
        switch source.changeStatus {
        case .carried:
            return .refused(
                "its changes were carried into a later run. Resume that run instead")
        case .pending, .partial:
            // Migration 11: the new run goes on from this run's files and takes its undecided
            // changes, so its saved copies must still be there.
            guard parts.carrier != nil else { return .refused("its changes are not decided yet") }
            if let problem = parts.workspaces.carryProblem(source: source.id) {
                return .refused(problem)
            }
            if let carrier = parts.carrier,
                let problem = await carrier.carryProblem(source: source.id)
            {
                return .refused(problem)
            }
        case .none, .applied, .discarded, .direct: break
        }
        guard keepsState(request: request, launch: launch) else {
            return .refused("this run keeps no agent state")
        }
        // Review L1: without a saved state the agent would find no conversation to resume.
        guard let states = parts.workspaces.agentStates,
            states.hasState(projectID: source.projectId, agentID: request.agentId)
        else {
            return .refused("no agent state of this project is saved")
        }
        if let stored = source.agentSessionId, let template = launch.resumeArgs,
            let arguments = AgentSessionId.substitute(template, sessionId: stored)
        {
            return .resumes(arguments)
        }
        if let arguments = launch.continueArgs {
            // Review M3: continue opens the newest conversation of the stored state, which is
            // this run's only when no later run of the project and agent could have saved
            // its own. Otherwise refuse rather than open another run's conversation.
            if try await parts.records.hasNewerRun(than: source) {
                return .refused(
                    "it has no stored agent session and a later run of this project may have "
                        + "changed the saved state. Resume the newest run instead")
            }
            return .resumes(arguments)
        }
        return .refused("it has no stored agent session")
    }

    /// The message a resume of each ended run of `runs` would be refused with now, as
    /// `resumeCheck` would throw it, keyed by run id (ruling E81). Runs that have not ended,
    /// runs that can be resumed, and runs whose answer cannot be read (an agent definition
    /// that does not load, a store that does not answer) are left out, so the app keeps
    /// offering the resume and the daemon's refusal still reaches it. Starts nothing. An
    /// agent's definition is loaded once per call; the store is asked about newer runs only
    /// for a run that has no stored agent session.
    public func resumeRefusals(_ runs: [Run]) async -> [RunID: String] {
        var launches: [String: RunAgentLaunch?] = [:]
        var chains: [RunID: (root: RunID, runs: [Run])] = [:]
        var refusals: [RunID: String] = [:]
        for run in runs {
            switch run.state {
            case .completed, .failed, .interrupted: break
            case .queued, .starting, .running, .paused: continue
            }
            let launch: RunAgentLaunch?
            if let known = launches[run.agentId] {
                launch = known
            } else {
                launch = try? parts.agents.launch(agentId: run.agentId)
                launches[run.agentId] = launch
            }
            guard let launch else { continue }
            // Owner's rule of 11 December 2026: Play on a chain with a live run attaches to
            // it, and a resume goes on from the chain's newest run; each chain is read once.
            let chain: (root: RunID, runs: [Run])
            if let known = chains[run.id] {
                chain = known
            } else {
                guard let read = try? await chainRuns(of: run) else { continue }
                chain = read
                for member in read.runs { chains[member.id] = read }
            }
            if liveRun(of: chain) != nil { continue }
            let target = Self.resumeTarget(chain.runs, requested: run)
            // The request the app sends for a resume (`DaemonClient.resumeRun`).
            let request = StartRunRequest(
                agentId: run.agentId, projectRoot: run.cwd, workingFolder: run.cwd,
                detached: true, resumeOf: run.id.rawValue)
            guard
                case .refused(let why)? = try? await resumeAnswer(
                    target, request: request, launch: launch)
            else { continue }
            refusals[run.id] = Self.resumeRefused(run.id, why).message
        }
        return refusals
    }

    private static func resumeRefused(_ id: RunID, _ why: String) -> AviaryError {
        AviaryError(.invalidState, message: "The run \(id.rawValue) cannot be resumed: \(why).")
    }

    /// Drops a state answer the coordinator stopped waiting for. True when `status` was one.
    fileprivate func takeLateAnswer(_ id: RunID, _ status: GuestStatus) -> Bool {
        guard Self.stateAnswers.contains(status.state), let late = lateStateAnswers[id], late > 0
        else { return false }
        lateStateAnswers[id] = late - 1
        return true
    }

    /// Every `status` the guest may give to `restoreState` or `collectState`.
    fileprivate static let stateAnswers: Set<String> = [
        AgentStateStatus.restored, AgentStateStatus.restoreFailed,
        AgentStateStatus.restoreIncomplete, AgentStateStatus.collected,
        AgentStateStatus.collectFailed, "refused",
    ]

    /// Sends the stored state to the guest. Returns its summary for the banner when the guest
    /// restored it. A restore that fails adds a warning and the run goes on without it; only
    /// an end of the run (Stop, a closed terminal, a VM that stopped) and a guest that breaks
    /// the protocol throw.
    fileprivate func restoreState(
        _ s: RunSession, channels: any RunGuestChannels
    ) async throws -> AgentStateSummary? {
        guard keepsState(s), let store = parts.workspaces.agentStates else { return nil }
        let load: AgentStateLoad
        let projectID = s.project.id
        let agentID = s.request.agentId
        let persist = s.launch.persist
        do {
            // Ruling T16, C-6: the file is read and checked off this actor.
            load = try await StateIO.run {
                LoadBox(try store.load(projectID: projectID, agentID: agentID, persist: persist))
            }.load
        } catch {
            // Spec is silent: a stored state that cannot be read now counts as a restore that
            // did not end well, so the save does not replace a file that may still be good.
            failedRestores.insert(s.id)
            restoreNote(s, Self.restoreWarning(Self.text(of: error)))
            return nil
        }
        let snapshot: AgentStateSnapshot
        switch load {
        case .none: return nil
        case .damaged(let warning):
            // The file was set aside as `state.bad`: this run still saves (ruling T16, C-4).
            restoreNote(s, warning)
            return nil
        case .ready(let ready): snapshot = ready
        }
        // Until the guest answers `stateRestored`, this restore counts as one that failed.
        failedRestores.insert(s.id)
        let summary = snapshot.summary
        let finder = AgentSessionFinder(layout: s.launch.sessionLayout)
        sessionFinders[s.id] = finder
        let feed = StateFeed(snapshot, finder: finder)
        let limit = TransferLimit()
        let watchdog = startWatchdog(s, channels: channels, limit: limit)
        var problem: String?
        var answer: String?
        do {
            try await channels.openBulk(.toGuest, persist: s.launch.persist)
            try await channels.sendStateRequest(.restoreState)
        } catch {
            problem = error.message
        }
        let writer: Task<String?, Never>? =
            problem == nil ? Task { await feed.write(to: channels) } : nil
        if problem == nil {
            wait: while let event = await nextEvent(s) {
                switch event {
                case .guest(.status(let status)):
                    answer = status.state
                    break wait
                case .readyTimeout:
                    problem = "the guest did not finish it in time"
                    lateStateAnswers[s.id, default: 0] += 1
                    break wait
                case .guest(let message):
                    await Self.endTransfer(channels, watchdog, feed, writer)
                    throw AviaryError(
                        .invalidState,
                        message: "The guest sent \(message.typeName) during the restore.")
                case .vmStopped, .stopRequested, .clientClosed, .relayFailed, .flood,
                    .gatewayStopped:
                    await Self.endTransfer(channels, watchdog, feed, writer)
                    throw RunAborted()
                case .exit, .graceOver:
                    continue
                }
            }
        }
        let written = await Self.endTransfer(channels, watchdog, feed, writer)
        // Ruling T18, E-1: the guest's restoreFailed counts only when the host's own side was
        // whole. A writer that failed by itself (a read error of state.bin, an abort it sent,
        // a write that failed before the daemon closed the channel) or a time limit that fired
        // may have caused that answer, so the state is kept.
        let hostFailed = feed.failedByItself || limit.fired
        if problem == nil, answer == AgentStateStatus.restoreFailed, hostFailed {
            problem =
                limit.fired
                ? "the guest did not finish it in time" : (written ?? "the transfer failed")
        }
        // Ruling T17, D-1: the guest itself said its work on the files failed. The same state
        // would fail every later run too, so it is set aside. A failure of the channel, a time
        // limit, a VM that stopped and restoreIncomplete keep it: the state may be good.
        if problem == nil, answer == AgentStateStatus.restoreFailed {
            let file = snapshot.file
            let reason = "the guest answered \(AgentStateStatus.restoreFailed)"
            let text =
                (try? await StateIO.run {
                    store.setAsideAfterFailedRestore(
                        projectID: projectID, agentID: agentID, file: file, reason: reason)
                }) ?? Self.restoreWarning(reason)
            setAsideRestores.insert(s.id)
            restoreNote(s, text)
            return nil
        }
        if problem == nil, answer != AgentStateStatus.restored {
            problem = "the guest answered \(Self.printable(answer ?? "nothing"))"
        }
        if problem == nil, let written { problem = written }
        if let problem {
            restoreNote(s, Self.restoreWarning(problem))
            return nil
        }
        failedRestores.remove(s.id)
        return summary
    }

    /// Takes the agent's state from the guest and stores it. Never changes how the run ended: a
    /// save that fails leaves the stored state as it was and adds a note.
    fileprivate func saveState(_ s: RunSession, _ result: RunFinish) async {
        guard s.reachedRunning, keepsState(s), let store = parts.workspaces.agentStates,
            let channels = s.vm?.channels
        else { return }
        // Spec is silent: a run that failed keeps the state it had; its home may be half done.
        if case .failed = result { return }
        if s.vmStopped {
            note(s, "The agent's state was not saved: the VM had stopped.")
            return
        }
        // Review L2: a frozen VM would hold the save until its limit.
        if s.standbyWakeFailed {
            let reason = "the VM could not be woken from standby"
            note(s, "The agent's state was not saved: \(reason).")
            try? await parts.records.recordHostEvent(s.id, .wakeFailed(reason))
            return
        }
        // Ruling T16, C-4: a home whose restore did not end well may be empty or half filled.
        if setAsideRestores.contains(s.id) {
            note(s, "The agent's state was not saved because its restore did not succeed.")
            return
        }
        if failedRestores.contains(s.id) {
            note(
                s,
                "The agent's state was not saved because its restore did not succeed. "
                    + "The earlier state was kept.")
            return
        }
        let seconds = Double(parts.now()) / 1_000_000
        let projectID = s.project.id
        let agentID = s.request.agentId
        let persist = s.launch.persist
        let sink: StateSink
        let finder = sessionFinders[s.id] ?? AgentSessionFinder(layout: s.launch.sessionLayout)
        do {
            // Ruling T16, C-6: the folder is opened and the temporary file made off this actor.
            sink = try await StateIO.run {
                StateSink(
                    try store.beginSave(
                        projectID: projectID, agentID: agentID, persist: persist,
                        now: Date(timeIntervalSince1970: seconds)),
                    finder: finder)
            }
        } catch {
            note(s, Self.saveWarning(Self.text(of: error)))
            return
        }
        let watchdog = startWatchdog(s, channels: channels)
        var problem: String?
        var answer: String?
        do {
            try await channels.openBulk(.fromGuest, persist: s.launch.persist)
            try await channels.sendStateRequest(.collectState)
        } catch {
            problem = error.message
        }
        let reader: Task<Result<StateSink.Totals, AviaryError>, Never>? =
            problem == nil ? Task { await sink.read(from: channels) } : nil
        if problem == nil {
            wait: while let event = await nextEvent(s) {
                switch event {
                case .guest(.status(let status)):
                    if takeLateAnswer(s.id, status) { continue }
                    answer = status.state
                    break wait
                case .readyTimeout:
                    problem = "the guest did not finish it in time"
                    break wait
                case .vmStopped:
                    problem = "the VM stopped"
                    break wait
                case .guest(.agentExited):
                    // The relay's `exit` may end the run before the guest's own word comes.
                    continue
                case .guest(let message):
                    problem = "the guest sent \(message.typeName)"
                    break wait
                case .stopRequested, .clientClosed, .relayFailed, .flood, .exit, .graceOver,
                    .gatewayStopped:
                    // The agent has exited already. A Stop now waits for the save. A gateway
                    // that died stops the VM, which ends the wait.
                    continue
                }
            }
        }
        if problem == nil, answer != AgentStateStatus.collected {
            problem = "the guest answered \(Self.printable(answer ?? "nothing"))"
        }
        if problem != nil { await channels.closeBulk() }
        // After `stateCollected` the reader ends when the guest closes the channel, or when the
        // watchdog closes it at the limit.
        let read = await reader?.value
        watchdog.cancel()
        await channels.closeBulk()
        if problem == nil {
            switch read {
            case .success(let totals)?:
                do {
                    try await sink.finish(totals)
                    // E81: the id is kept only once the state is stored. A row that cannot be
                    // written costs the resume its session id, not the run its end.
                    if let id = finder.sessionId {
                        try? await parts.records.setAgentSession(s.id, sessionId: id)
                    }
                    // Design C72: the saved memory becomes proposals for the pair's links. A
                    // failure is a note, never the run's end.
                    for text in await parts.memoryOffer(s.id, projectID, agentID) { note(s, text) }
                    // Ruling T17, D-4: the guest leaves out files it must not copy.
                    if totals.skipped > 0 {
                        note(
                            s,
                            "\(totals.skipped) "
                                + (totals.skipped == 1 ? "file was" : "files were")
                                + " not saved (links, or files of another owner or file system).")
                    }
                    return
                } catch {
                    problem = Self.text(of: error)
                }
            case .failure(let error)?: problem = error.message
            case nil: problem = "nothing was read"
            }
        }
        await sink.abandon()
        note(s, Self.saveWarning(problem ?? "it failed"))
    }

    /// The final checkpoint (M4 plan rulings H2 to H4): only for a run that reached Running with
    /// a workspace. The guest's messages go to the checkpoint until the VM stops; a Stop that
    /// comes meanwhile waits for the run's end and starts no second checkpoint (H2).
    fileprivate func captureCheckpoint(_ s: RunSession, _ result: RunFinish) async {
        // Spec 9.12: a Direct mount run has no checkpoint.
        guard let checkpoints = parts.checkpoints, s.reachedRunning, s.workspace != nil,
            s.config.filesystemMode != .direct, let vm = s.vm
        else { return }
        var stopped = false
        var cause: String?
        if case .interrupted(let why, _) = result {
            // Review B-12: the `stop` trigger only for a real Stop, not a closed client or an
            // ended gateway.
            stopped = why == .stopped
            if why == .gatewayStopped { cause = Self.gatewayCheckpointCause }
        }
        let (messages, feed) = AsyncStream.makeStream(of: GuestControlMessage.self)
        let id = s.id
        // Ends with the VM's stop, or when `finish` closes the inbox.
        Task {
            while let event = await self.nextEvent(s) {
                switch event {
                case .guest(.status(let status)) where self.takeLateAnswer(id, status):
                    continue
                case .guest(let message):
                    feed.yield(message)
                case .vmStopped:
                    feed.finish()
                    return
                default:
                    continue
                }
            }
            feed.finish()
        }
        let channels = vm.channels
        let notes = await checkpoints.capture(
            run: s.id, vm: vm.id, stopped: stopped, vmStopped: s.vmStopped, cause: cause,
            guestProtocol: guestProtocols[s.id],
            send: { (message: HostControlMessage) async throws(AviaryError) in
                try await channels.send(message)
            },
            messages: messages)
        feed.finish()
        for text in notes { note(s, text) }
    }

    /// Plan ruling H4: a gateway that died makes the checkpoint incomplete.
    static let gatewayCheckpointCause = "The network gateway stopped during the run."

    /// After the limit of ruling T15 the transfer is closed and the wait ends. Ruling T18, E-1:
    /// the watchdog marks `limit` and posts the time limit before it closes the channel, so an
    /// answer the close caused never counts as the guest's own.
    private func startWatchdog(
        _ s: RunSession, channels: any RunGuestChannels, limit: TransferLimit = TransferLimit()
    ) -> Task<Void, Never> {
        let inbox = s.inbox
        let sleep = parts.sleep
        let wait = parts.timings.stateTransfer
        return Task {
            guard (try? await sleep(wait)) != nil else { return }
            // Ruling T16, C-13: a cancel that came while the sleep returned ends the watchdog.
            guard !Task.isCancelled else { return }
            limit.fire()
            inbox.post(.readyTimeout)
            await channels.closeBulk()
        }
    }

    /// Closes the transfer, stops the writer and returns its error, if any. The feed is stopped
    /// before the channel closes, so a write that the close breaks is not the writer's own
    /// failure (ruling T18, E-1).
    @discardableResult
    private static func endTransfer(
        _ channels: any RunGuestChannels, _ watchdog: Task<Void, Never>, _ feed: StateFeed,
        _ writer: Task<String?, Never>?
    ) async -> String? {
        watchdog.cancel()
        feed.stop()
        await channels.closeBulk()
        let written = await writer?.value
        feed.closeIfIdle()
        return written ?? nil
    }

    /// A note about the save: the daemon log and the run's summary (ruling T16, C-16). The
    /// CLI prints the summary's notes before its result line, so the note is not sent as
    /// progress as well.
    /// Ruling T17, D-5: at most `RunSummary.maxNotes` are kept, the first ones and the last,
    /// as `RunSummary.boundedNotes` keeps them; a newer note takes the last place.
    private func note(_ s: RunSession, _ text: String) {
        Self.append(text, to: &stateNotes[s.id, default: []])
        parts.log("Run \(s.id.rawValue): \(text)")
    }

    /// A note about the restore: the run's warnings, as before, and the daemon log and the
    /// run's summary, so a terminal that attaches later sees it too (ruling T16, point 4).
    private func restoreNote(_ s: RunSession, _ text: String) {
        s.warnings.append(text)
        note(s, text)
    }

    /// Adds `text` to `notes`, keeping at most `RunSummary.maxNotes`: when full, the newest
    /// note takes the last place and the first ones stay.
    static func append(_ text: String, to notes: inout [String]) {
        if notes.count >= RunSummary.maxNotes {
            notes[notes.count - 1] = text
        } else {
            notes.append(text)
        }
    }

    private static func restoreWarning(_ reason: String) -> String {
        "The saved agent state was not restored (\(reason)), so the run starts without it."
    }

    private static func saveWarning(_ reason: String) -> String {
        "The agent's state was not saved (\(reason)). The saved state is unchanged."
    }

    private static func text(of error: any Error) -> String {
        (error as? AviaryError)?.message ?? "\(error)"
    }

    /// A guest's word in a message: printable ASCII only, at most 64 characters.
    private static func printable(_ text: String) -> String {
        let kept = text.unicodeScalars.prefix(64).filter { $0.value >= 0x20 && $0.value < 0x7F }
        return String(String.UnicodeScalarView(kept))
    }
}

/// Set by the watchdog when the time limit of a transfer fired (ruling T18, E-1).
private final class TransferLimit: @unchecked Sendable {
    private let lock = NSLock()
    private var didFire = false

    func fire() { lock.withLock { didFire = true } }

    var fired: Bool { lock.withLock { didFire } }
}

/// Feeds a stored state to the guest. The snapshot reads its file synchronously, so it runs on
/// a thread of its own and hands frames over a stream with at most `credit` frames waiting.
private final class StateFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: AgentStateSnapshot?
    private var started = false
    private var stopped = false
    private var ownFailure = false
    private let credit = DispatchSemaphore(value: 4)
    private let finder: AgentSessionFinder?

    init(_ snapshot: AgentStateSnapshot, finder: AgentSessionFinder? = nil) {
        self.snapshot = snapshot
        self.finder = finder
    }

    func stop() {
        lock.withLock { stopped = true }
        credit.signal()
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// True when the writer failed by itself: state.bin could not be read (and an abort was
    /// sent), or a write failed before the daemon stopped the transfer. Set where it failed,
    /// as `endTransfer` stops a writer that is still sending after an early answer.
    var failedByItself: Bool { lock.withLock { ownFailure } }

    /// Marks the writer's own failure. A write that fails after `stop` is not one.
    private func failed(write: Bool) {
        lock.withLock {
            if !write || !stopped { ownFailure = true }
        }
    }

    /// Closes the snapshot when `write` never ran.
    func closeIfIdle() {
        let idle: AgentStateSnapshot? = lock.withLock {
            guard !started else { return nil }
            defer { snapshot = nil }
            return snapshot
        }
        idle?.close()
    }

    /// Writes every frame and returns nil, or the reason it failed.
    func write(to channels: any RunGuestChannels) async -> String? {
        let taken: AgentStateSnapshot? = lock.withLock {
            started = true
            defer { snapshot = nil }
            return snapshot
        }
        guard let taken else { return "the transfer ended" }
        let (stream, continuation) = AsyncStream<Result<BulkFrame, AviaryError>>.makeStream()
        let box = SnapshotBox(taken)
        StateIO.queue.async {
            do {
                try box.snapshot.send { event in
                    self.credit.wait()
                    if self.isStopped { throw CancellationError() }
                    if case .file(let header) = event { self.finder?.restored(header) }
                    continuation.yield(.success(Self.frame(event)))
                }
            } catch is CancellationError {
            } catch {
                self.failed(write: false)
                let reason = (error as? AviaryError)?.message ?? "\(error)"
                continuation.yield(.failure(AviaryError(.invalidState, message: reason)))
            }
            box.snapshot.close()
            continuation.finish()
        }
        defer { stop() }
        for await item in stream {
            switch item {
            case .success(let frame):
                do {
                    try await channels.writeBulk(frame)
                } catch {
                    failed(write: true)
                    return error.message
                }
                // All of it went out; the guest's answer may end the transfer before the
                // feeding thread finishes.
                if case .end = frame { return nil }
                credit.signal()
            case .failure(let error):
                try? await channels.writeBulk(.abort)
                return error.message
            }
        }
        return isStopped ? "the transfer ended" : nil
    }

    private static func frame(_ event: AgentStateEvent) -> BulkFrame {
        switch event {
        case .file(let header):
            .file(path: header.path, mode: Int(header.mode), size: Int(header.byteCount))
        case .bytes(let data):
            .data([UInt8](data))
        case .end(let count, let totalBytes):
            .end(files: Int(count), bytes: Int(totalBytes), skipped: 0)
        }
    }
}

/// Hands the snapshot to the feeding thread. Only that thread uses it after the hand-over.
private final class SnapshotBox: @unchecked Sendable {
    let snapshot: AgentStateSnapshot
    init(_ snapshot: AgentStateSnapshot) { self.snapshot = snapshot }
}

/// Stores the frames of a save. The frames come checked from `readBulk` (`BulkReceiver`), and
/// the save checks every record again before a byte of it is written (task 15).
private final class StateSink: @unchecked Sendable {
    struct Totals: Sendable {
        var files: UInt64
        var bytes: UInt64
        /// The files the guest left out (ruling T17, D-4).
        var skipped: Int
    }

    /// Used by the reading task only, then by the coordinator after the task ended.
    private let save: AgentStateSave
    private let finder: AgentSessionFinder

    init(_ save: AgentStateSave, finder: AgentSessionFinder) {
        self.save = save
        self.finder = finder
    }

    func read(from channels: any RunGuestChannels) async -> Result<Totals, AviaryError> {
        var totals: Totals?
        do {
            while let frame = try await channels.readBulk() {
                switch frame {
                case .file(let path, let mode, let size):
                    guard let mode = UInt32(exactly: mode), let size = UInt64(exactly: size) else {
                        throw AviaryError(.invalidState, message: "A record is out of range.")
                    }
                    let header = AgentStateFileHeader(path: path, mode: mode, byteCount: size)
                    try await store { save in try save.file(header) }
                    // Only a file the save accepted is looked at.
                    finder.collected(header)
                case .data(let bytes):
                    let data = Data(bytes)
                    try await store { save in try save.bytes(data) }
                    // Review M2: the end of a session file tells which one is newest.
                    finder.collectedBytes(data)
                case .end(let files, let bytes, let skipped):
                    guard let files = UInt64(exactly: files), let bytes = UInt64(exactly: bytes)
                    else {
                        throw AviaryError(.invalidState, message: "The end record is out of range.")
                    }
                    totals = Totals(files: files, bytes: bytes, skipped: max(0, skipped))
                case .abort:
                    throw AviaryError(.invalidState, message: "the guest gave up the save")
                }
            }
        } catch {
            return .failure(
                (error as? AviaryError) ?? AviaryError(.invalidState, message: "\(error)"))
        }
        guard let totals else {
            return .failure(AviaryError(.invalidState, message: "the save had no end record"))
        }
        return .success(totals)
    }

    /// Renames the new file over the stored state, off the coordinator's actor (C-6).
    func finish(_ totals: Totals) async throws(AviaryError) {
        try await store { save in
            _ = try save.finish(count: totals.files, totalBytes: totals.bytes)
        }
    }

    /// Deletes the new file; the stored state stays as it was.
    func abandon() async {
        nonisolated(unsafe) let save = self.save
        _ = try? await StateIO.run { save.abandon() }
    }

    /// Runs one write of the save on the state queue (ruling T16, C-6), never on the actor
    /// or a thread of the shared pool.
    private func store(
        _ body: @escaping @Sendable (AgentStateSave) throws -> Void
    ) async throws(AviaryError) {
        nonisolated(unsafe) let save = self.save
        do {
            try await StateIO.run { try body(save) }
        } catch {
            throw (error as? AviaryError)
                ?? AviaryError(.invalidState, message: "\(error)")
        }
    }
}

/// The queue that reads and writes stored agent states (plan ruling T16, C-6). A file of up to
/// 256 MiB is read, hashed, written and synced here, so neither the `RunCoordinator` actor nor
/// a thread of the shared pool waits on the disk. Concurrent: two runs' states move at once.
enum StateIO {
    static let queue = DispatchQueue(
        label: "aviary.runs.agent-state", qos: .utility, attributes: .concurrent)
    private static let key = DispatchSpecificKey<Bool>()
    static let marked: Void = queue.setSpecific(key: key, value: true)

    /// True on a thread that runs work of `queue`.
    static var onQueue: Bool { DispatchQueue.getSpecific(key: key) == true }

    /// Runs `body` on `queue` and returns its result.
    static func run<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        _ = marked
        return try await withCheckedThrowingContinuation { waiter in
            queue.async { waiter.resume(with: Result { try body() }) }
        }
    }
}

/// Hands the result of `load` from the state queue to the coordinator. The snapshot inside is
/// used by one side at a time.
private struct LoadBox: @unchecked Sendable {
    let load: AgentStateLoad
    init(_ load: AgentStateLoad) { self.load = load }
}

// Amendment C66, tier 2 (first test fixes plan, point 8, tasks P3 and P4): the agent's live
// permission mode. The guest's hook reports the mode; the daemon keeps the last value of a
// Running run and writes one trace event per change. A live set types shift+tab presses into
// the agent's terminal while it is idle and never claims the change worked: the next report
// shows what the agent did.

extension RunCoordinator {
    /// The most "Permission mode" events one run writes. The guest is not trusted: a hostile
    /// one could switch modes without end. After the bound the live value still follows the
    /// reports and one last event says further changes are not recorded.
    public static let maxPermissionModeEvents = 64

    /// A report of the guest's hook. A run that is not live (no session, or one that is ending)
    /// is ignored. A value equal to the last one writes nothing, so a flood of reports writes
    /// one event per change, at most `maxPermissionModeEvents` and the last notice. Any report,
    /// also one that repeats the old mode, answers a live set that waits: the panel shows the
    /// reported mode, whatever it is.
    func permissionModeReported(_ id: RunID, _ mode: AgentLiveMode) async {
        guard let s = sessions[id], s.phase < .ending else { return }
        s.permissionModeAsked = nil
        s.permissionModeAskedTurns = nil
        guard s.permissionMode != mode else { return }
        s.permissionMode = mode
        let written = s.permissionModeEvents
        guard written <= Self.maxPermissionModeEvents else { return }
        s.permissionModeEvents = written + 1
        let notice: RunHostNotice =
            written < Self.maxPermissionModeEvents
            ? .permissionMode(mode) : .permissionModeUnrecorded
        try? await parts.records.recordHostNotice(id, notice)
    }

    /// The most access requests of one run (C6) that wait for their answer at once. The book
    /// keeps at most `AccessRequests.maxOpenPerRun` open; a request over this bound is denied.
    public static let maxAccessInFlight = 32

    /// The agent's access request from the guest (C6). Untrusted: the guest is run by the
    /// agent. The frame passed the limits of the guest protocol; the id is used only to address
    /// the answer. A run that is not live gets `allowed: false` at once. An id that already
    /// waits gets no second answer. Otherwise the request goes to `accessAsk` in a task of its
    /// own, so the run's messages keep flowing while the person decides.
    func accessRequested(
        _ id: RunID, _ request: GuestAccessRequest, channels: any RunGuestChannels
    ) {
        let answerId = request.id
        guard let s = sessions[id], s.phase < .ending else {
            Self.sendAccessAnswer(channels, id: answerId, allowed: false)
            return
        }
        var waiting = accessInFlight[id] ?? []
        guard !waiting.contains(answerId) else {
            parts.log("Run \(id.rawValue): an access request id came again while it waits; dropped")
            return
        }
        guard waiting.count < Self.maxAccessInFlight else {
            Self.sendAccessAnswer(channels, id: answerId, allowed: false)
            return
        }
        waiting.insert(answerId)
        accessInFlight[id] = waiting
        let ask = parts.accessAsk
        Task {
            let answer = await ask(id, request)
            // The answer is sent before the id is freed, so a copy of the id that comes
            // meanwhile is still dropped.
            try? await channels.send(
                .accessAnswer(Self.guestAnswer(answerId, kind: request.kind, answer)))
            self.accessAnswered(id, answerId)
        }
    }

    /// The frame of `answer` to the guest's request `answerId` of `kind`. Only an allowed root
    /// request carries a grant (stage R): `once` for this one command, `session` until the run
    /// ends. The dialog offers no `project` for root; were it ever given, it counts as session.
    static func guestAnswer(_ answerId: String, kind: AccessRequestKind, _ answer: AccessAnswer)
        -> GuestAccessAnswer
    {
        let allowed = answer != .deny
        var grant: GuestAccessGrant?
        if kind == .root, allowed { grant = answer == .once ? .once : .session }
        return GuestAccessAnswer(id: answerId, allowed: allowed, grant: grant)
    }

    private func accessAnswered(_ id: RunID, _ answerId: String) {
        accessInFlight[id]?.remove(answerId)
    }

    private static func sendAccessAnswer(
        _ channels: any RunGuestChannels, id: String, allowed: Bool
    ) {
        Task {
            try? await channels.send(.accessAnswer(GuestAccessAnswer(id: id, allowed: allowed)))
        }
    }

    /// The live mode of a Running run and the mode a live set waits for. Both nil for a run
    /// that is not live. A wait ends when a turn ended since the live set typed.
    public func livePermissionMode(_ id: RunID) -> (
        reported: AgentLiveMode?, asked: AgentLiveMode?
    ) {
        guard let s = sessions[id], s.phase < .ending else { return (nil, nil) }
        endStalePermissionWait(s)
        return (s.permissionMode, s.permissionModeAsked)
    }

    /// Clears the mode a live set waits for once a turn ended after its presses: the presses
    /// did nothing the hook could report, so the panel stops saying "waiting".
    private func endStalePermissionWait(_ s: RunSession) {
        guard s.permissionModeAsked != nil, let at = s.permissionModeAskedTurns,
            let standby = s.standby, standby.turnsEnded > at
        else { return }
        s.permissionModeAsked = nil
        s.permissionModeAskedTurns = nil
    }

    /// The words of a live set refused while an earlier one waits for its report.
    public static let permissionWaitRefusal =
        "Waiting for the agent to confirm the last change, so its live mode was not changed. "
        + "Try again after the agent's next turn."

    /// Types the shift+tab presses that move the agent's live mode from its last reported
    /// mode to `target`. Returns the mode asked for, or the plain reason nothing was typed.
    /// Only the bytes `ESC [ Z` are typed, at most `AgentLiveMode.maxPresses` presses, and
    /// only when the run's terminal gate takes the daemon's typing: no turn open, no unsent
    /// input, no apply in progress (`TerminalFanOut.type`, which asks the standby clock and
    /// the turn gate of amendment C68).
    public func setLivePermissionMode(_ id: RunID, _ target: AgentLiveMode) async -> (
        asked: AgentLiveMode?, refusal: String?
    ) {
        guard let s = sessions[id], s.phase == .running, !stoppingRuns.contains(id),
            !endWorkRuns.contains(id)
        else { return (nil, "The run is not Running, so the setting applies at the next start.") }
        guard !s.onStandby, s.standbyPause == nil, !pausedRuns.contains(id) else {
            return (nil, "The run is paused, so its live mode was not changed.")
        }
        // Two sets with no report between would both count presses from the same old mode
        // and could land on a mode nobody asked for.
        endStalePermissionWait(s)
        guard s.permissionModeAsked == nil else { return (nil, Self.permissionWaitRefusal) }
        guard let from = s.permissionMode else {
            return (
                nil,
                "The agent has not reported its mode yet, so its live mode was not changed. "
                    + "The setting applies at the next start."
            )
        }
        // Not verified in a VM: bypass is in the cycle only when the session started with the
        // skip flag, that is with the setting on and the agent's skip arguments added.
        let bypass = s.config.skipPermissions && !s.launch.skipPermissionsArgs.isEmpty
        guard
            let presses = AgentLiveMode.presses(from: from, to: target, bypassInCycle: bypass)
        else {
            return (
                nil,
                "\(target.label) is not in this session's shift+tab cycle: the agent started "
                    + "without Allow all. It applies at the next start."
            )
        }
        if presses == 0 { return (nil, nil) }
        guard presses <= AgentLiveMode.maxPresses, let terminal = s.terminal else {
            return (nil, "The run's terminal cannot take the keys.")
        }
        let frames = Array(repeating: AgentLiveMode.shiftTab, count: presses)
        if let reason = await terminal.relay.typeCommand(frames) {
            return (nil, "The live mode was not changed: \(reason)")
        }
        // Shift+tab sends no model request, so the turn its typing opened ends here (as for
        // `/clear`, review N7). The relay's gate also gives back the apply gate's claim.
        terminal.relay.releaseTyping()
        s.permissionModeAsked = target
        s.permissionModeAskedTurns = s.standby?.turnsEnded
        return (target, nil)
    }
}

// MARK: Containers of a run (next version plan, K5)

extension RunCoordinator {
    static let oldGuestContainersMessage =
        "This run's image is older than containers. Start the run again to use them."

    /// The session of a Running run with a VM. Its container calls need nothing more; a send
    /// to the guest also needs `canSendContainers`.
    private func containerSession(_ id: RunID) throws(AviaryError) -> RunSession {
        guard let s = sessions[id] else {
            if reports[id] != nil {
                throw AviaryError(
                    .invalidState, message: "The run has ended. Its VM and containers are gone.")
            }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard s.phase == .running, !s.vmStopped, s.vm != nil else {
            throw AviaryError(
                .invalidState, message: "The run has no running VM: it is not Running.")
        }
        return s
    }

    private func containersSupported(_ id: RunID) -> Bool {
        (guestProtocols[id] ?? 0) >= GuestProtocol.firstContainersProtocol
    }

    private func canSendContainers(_ s: RunSession) -> Bool {
        !stoppingRuns.contains(s.id) && !endWorkRuns.contains(s.id) && !s.onStandby
            && s.standbyPause == nil && !pausedRuns.contains(s.id) && !s.vmStopped
    }

    /// The last container list of the run. The call keeps the list watched for
    /// `ContainerDemand.window`. A guest below protocol 10 answers `supported: false`.
    public func containers(runId id: RunID) throws(AviaryError) -> ContainersReply {
        let s = try containerSession(id)
        guard containersSupported(id) else {
            return ContainersReply(
                runId: id.rawValue, supported: false, containers: [], listedAt: nil)
        }
        s.containerDemand.askList(at: .now)
        watchContainers(s)
        let list = s.containers.list
        return ContainersReply(
            runId: id.rawValue, supported: true,
            containers: (list?.rows ?? []).map(ContainerRow.init), listedAt: list?.at)
    }

    /// The kept log of container `container` after `after`. Only an id of the last list is
    /// watched; the id is not echoed in an error.
    public func containerLog(
        runId id: RunID, container: String, after: Int
    ) throws(AviaryError) -> ContainerLogReply {
        let s = try containerSession(id)
        guard containersSupported(id) else {
            return ContainerLogReply(
                runId: id.rawValue, id: container, supported: false, data: Data(),
                next: max(after, 0), missed: false)
        }
        guard s.containers.isListed(container) else { throw Self.unknownContainer }
        s.containerDemand.askLog(container, at: .now)
        watchContainers(s)
        let read = s.containers.read(container, after: after)
        return ContainerLogReply(
            runId: id.rawValue, id: container, supported: true, data: Data(read.data),
            next: read.next, missed: read.missed)
    }

    /// Sends the action to the guest, only for an id of the last list. The outcome shows in
    /// the next list.
    public func containerAction(
        runId id: RunID, container: String, action: ContainerActionKind
    ) async throws(AviaryError) -> ContainerActionReply {
        let s = try containerSession(id)
        guard containersSupported(id) else {
            throw AviaryError(.invalidState, message: Self.oldGuestContainersMessage)
        }
        guard canSendContainers(s), let channels = s.vm?.channels else {
            throw AviaryError(
                .invalidState, message: "The run is paused. Wake it, then try again.")
        }
        guard s.containers.isListed(container),
            let kind = GuestContainerActionKind(rawValue: action.rawValue)
        else { throw Self.unknownContainer }
        try await channels.send(.containerAction(GuestContainerAction(id: container, action: kind)))
        if let s = sessions[id] {
            s.containerDemand.askList(at: .now)
            watchContainers(s)
        }
        return ContainerActionReply(runId: id.rawValue, id: container, action: action)
    }

    private static var unknownContainer: AviaryError {
        AviaryError(.notFound, message: "The run has no container with that id.")
    }

    /// Sends the frames due now and keeps a ticker that sends them again every
    /// `ContainerDemand.resend` until nothing is wanted or on.
    private func watchContainers(_ s: RunSession) {
        sendContainerFrames(s)
        guard s.containerTicker == nil, !s.containerDemand.idle else { return }
        let id = s.id
        let every = s.containerDemand.resend
        s.containerTicker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: every)
                guard !Task.isCancelled, self.containerTick(id) else { return }
            }
        }
    }

    /// One tick of the ticker; false when it should stop.
    private func containerTick(_ id: RunID) -> Bool {
        guard let s = sessions[id], s.phase == .running else { return false }
        sendContainerFrames(s)
        guard !s.containerDemand.idle else {
            s.containerTicker = nil
            return false
        }
        return true
    }

    /// The frames go out in order, one send after the other, so an off never passes an on.
    private func sendContainerFrames(_ s: RunSession) {
        guard canSendContainers(s), let channels = s.vm?.channels else { return }
        let containers = s.containers
        let frames = s.containerDemand.due(at: .now, listed: { containers.isListed($0) })
        containers.setWatched(s.containerDemand.watchedLogs)
        guard !frames.isEmpty else { return }
        let previous = s.containerSend
        s.containerSend = Task {
            await previous?.value
            for frame in frames { try? await channels.send(frame) }
        }
    }
}

// MARK: The Desktop run (desktop SSH plan, task D3c)

extension RunCoordinator {
    /// The run Claude Desktop connects to: the user's Desktop run when it is Running or on
    /// standby, else one it starts. Only one exists at a time; calls at the same time wait for
    /// the one start. Refuses with the share rules' message when no folder can be shared.
    public func ensureDesktopRun() async throws(AviaryError) -> RunID {
        // A Desktop run in its idle end: wait until it has stopped, so a new one does not meet
        // the roots the old one still holds.
        while let stopping = desktopStopping {
            await stopping.value
            if desktopStopping == stopping { desktopStopping = nil }
        }
        if let id = desktopRunID, (try? shellSession(id)) != nil { return id }
        if let pending = desktopStart {
            return try await Self.desktopResult(pending)
        }
        guard let setup = parts.desktop else {
            throw AviaryError(.invalidState, message: "This build has no Desktop run.")
        }
        let task = Task { () async throws -> RunID in
            try await self.startDesktopRun(setup)
        }
        desktopStart = task
        defer { desktopStart = nil }
        return try await Self.desktopResult(task)
    }

    private static func desktopResult(
        _ task: Task<RunID, any Error>
    ) async throws(AviaryError) -> RunID {
        do {
            return try await task.value
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The Desktop run did not start: \(error)")
        }
    }

    /// The folders the Desktop run shares, and whether the person's own list is in force
    /// (desktop SSH plan, D8). While the Desktop run is running these are the roots it opened
    /// and the ones it left out. Otherwise a cheap check of the list the next start would use:
    /// each path is a real folder and no other run holds it. It opens no folder and walks
    /// none; the full share rules apply at the start and when the list is saved. A list that
    /// cannot be read is an error, as at a start.
    public func desktopRoots() async throws(AviaryError) -> (
        roots: [String], custom: Bool, skipped: [DesktopSkippedRoot], running: Bool
    ) {
        guard let setup = parts.desktop else {
            throw AviaryError(.invalidState, message: "This build has no Desktop run.")
        }
        let listed = try DesktopRun.settingsRoots(file: setup.settingsFile)
        let custom = listed != nil
        if let id = desktopRunID, (try? shellSession(id)) != nil {
            return (desktopOpenedRoots, custom, desktopSkipped, true)
        }
        var chosen: [String] = []
        var skipped: [DesktopSkippedRoot] = []
        for path in listed ?? DesktopRun.homeFolders(setup.home) {
            if chosen.contains(path) { continue }
            if chosen.count == DesktopRun.maxRoots {
                skipped.append(
                    DesktopSkippedRoot(
                        path: path,
                        reason: "more than \(DesktopRun.maxRoots) folders; the rest are left out."))
                continue
            }
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                skipped.append(DesktopSkippedRoot(path: path, reason: "not a folder"))
                continue
            }
            if let held = overlapConflict(path, except: nil) {
                skipped.append(DesktopSkippedRoot(path: path, reason: held.message))
                continue
            }
            chosen.append(path)
        }
        return (chosen, custom, skipped, false)
    }

    /// The folders the last Desktop run start left out, with the reason for each.
    public func desktopSkippedRoots() -> [DesktopSkippedRoot] { desktopSkipped }

    /// The roots of the Desktop run `id`, or nil when `id` is not the Desktop run. The request
    /// book uses it to judge a Desktop folder request (desktop SSH plan, 9.4).
    public func desktopRunRoots(_ id: RunID) -> [String]? {
        guard sessions[id]?.isDesktop == true else { return nil }
        return directRootMounts[id]?.map(\.mountPath)
    }

    /// The answer Always to a Desktop folder request: the folder is kept in `desktop.json` and
    /// is writable from the start of every later Desktop run. Refused unless `id` is the
    /// Desktop run and the folder is a real folder inside one of its roots.
    public func addDesktopWritable(run id: RunID, folder: String) throws(AviaryError) {
        guard let setup = parts.desktop, let roots = desktopRunRoots(id) else {
            throw AviaryError(.invalidState, message: "Run \(id.rawValue) is not the Desktop run.")
        }
        try DesktopRun.addWritable(folder, within: roots, setup: setup)
    }

    /// The folders Claude Desktop can always change (desktop SSH plan, 9.4).
    public func desktopWritable() throws(AviaryError) -> [String] {
        guard let setup = parts.desktop else {
            throw AviaryError(.invalidState, message: "This build has no Desktop run.")
        }
        return try DesktopRun.writableList(setup: setup)
    }

    /// Takes one folder out of the always-writable list. It counts from the next start.
    public func removeDesktopWritable(_ folder: String) throws(AviaryError) {
        guard let setup = parts.desktop else {
            throw AviaryError(.invalidState, message: "This build has no Desktop run.")
        }
        try DesktopRun.removeWritable(folder, setup: setup)
    }

    /// Saves the person's list (desktop SSH plan, D8). Each folder must pass the share rules, as
    /// at a start; the first one that fails refuses the whole list and nothing is written.
    public func setDesktopRoots(
        _ roots: [String]
    ) async throws(AviaryError) -> (
        roots: [String], custom: Bool, skipped: [DesktopSkippedRoot], running: Bool
    ) {
        guard let setup = parts.desktop else {
            throw AviaryError(.invalidState, message: "This build has no Desktop run.")
        }
        let workspaces = parts.workspaces
        try DesktopRun.save(
            roots: roots, setup: setup,
            accept: { (path: String) throws(AviaryError) in
                try workspaces.openDirectRoots(paths: [path]).close()
            })
        return try await desktopRoots()
    }

    private func startDesktopRun(_ setup: DesktopRunSetup) async throws -> RunID {
        let workspaces = parts.workspaces
        let log = parts.log
        // Each root is opened once; the run keeps the opened share. A root that another run
        // holds is left out and listed, not a reason to refuse the whole run.
        let opened = try DesktopRun.open(
            setup: setup,
            openRoot: { (path: String) throws(AviaryError) in
                try workspaces.openDirectRoots(paths: [path])
            },
            heldBy: { self.overlapConflict($0, except: nil)?.message },
            log: { log($0) })
        desktopSkipped = opened.skipped
        desktopOpenedRoots = opened.roots
        desktopPreopened = opened.share
        defer {
            desktopPreopened?.close()
            desktopPreopened = nil
        }
        let launch = try await start(
            DesktopRun.request(roots: opened.roots), desktop: true, progress: { _ in })
        let id = launch.runId
        desktopRunID = id
        // No connection yet: the run is idle from its start.
        desktopSSHChanged(id)
        return id
    }

    /// Starts the Desktop run when none is Running, then opens one SSH connection to it.
    public func openDesktopSSH() async throws(AviaryError) -> any GuestConnection {
        let id = try await ensureDesktopRun()
        return try await openSSH(id)
    }

    /// Looks at the Desktop run's connections now: with none open, the run ends after
    /// `timings.desktopIdle`; with one open, nothing is waiting.
    private func desktopSSHChanged(_ id: RunID) {
        guard id == desktopRunID else { return }
        desktopTimer?.cancel()
        desktopTimer = nil
        guard sshCount(id) == 0 else { return }
        let idle = parts.timings.desktopIdle
        let sleep = parts.sleep
        desktopTimer = Task {
            do { try await sleep(idle) } catch { return }
            await self.endDesktopRunIfIdle(id)
        }
    }

    private func endDesktopRunIfIdle(_ id: RunID) async {
        guard id == desktopRunID, sshCount(id) == 0 else { return }
        desktopRunID = nil
        desktopTimer = nil
        parts.log("Desktop run \(id.rawValue): no SSH connection for a while; ending it.")
        let stopping = Task<Void, Never> { try? await self.stop(id) }
        desktopStopping = stopping
        await stopping.value
        if desktopStopping == stopping { desktopStopping = nil }
    }
}
