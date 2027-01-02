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
    /// The UUID of the volume a folder is on; nil for a volume without one.
    public var volumeUUID: @Sendable (_ folder: String) -> String? = {
        VolumeIdentity.uuid(ofFolder: $0)
    }
    /// The network mode the run was last switched to while it lived, or nil when it never was. An
    /// error means that the mode is not known, and the run does not come back by itself.
    public var lastNetworkMode: @Sendable (_ run: RunID) async throws(AviaryError) -> NetworkMode? =
        {
            _ in nil
        }
    /// The free bytes of the volume of the data folder.
    public var freeBytes: @Sendable () throws(AviaryError) -> UInt64
    public var now: @Sendable () -> EpochMicroseconds
    public var newRunID: @Sendable () -> RunID
    /// Waits for a time. Throws when the task is cancelled.
    public var sleep: @Sendable (Duration) async throws -> Void
    public var timings: RunTimings
    /// The network a run VM really has in this build; the banner says it.
    public var network: RunBanner.Network
    /// The runs' network gateways.
    public var gateways: any RunGateways
    /// Writes one line to the daemon's log, for example a note about the agent's state.
    public var log: @Sendable (String) -> Void
    /// The final checkpoint and its change set. Nil: runs take none.
    public var checkpoints: (any RunCheckpointing)?
    /// The file history of the run's workspace. Nil: runs keep none.
    public var history: (any RunHistoryWatching)?
    /// The clean-up and the measure at the end of a run. Nil: runs are not
    /// cleaned up.
    public var cleanup: (any RunCleaning)?
    /// The clock of the runs' standby. Nil is the daemon's clock, which stands still while
    /// the Mac sleeps.
    public var standbyClock: (any TelemetryClock)?
    /// The clock of the runs' time limit. Nil is the daemon's clock, which
    /// stands still while the Mac sleeps.
    public var limitClock: (any TelemetryClock)?
    /// The standby clocks of the running runs, shared with the gateway's records and the live
    /// change sets.
    public var standby = StandbyClocks()
    /// The watcher of the Mac's copy of each active run's folders. Nil: none. It
    /// starts only for a run whose workspaces name folders (`RunWorkspaces.macCopyFolders`).
    public var macCopy: (any RunMacCopyWatching)? = LiveMacCopyWatchers()
    /// The carry of a resumed run's undecided Changes (migration 11). Nil: such a run is not
    /// resumed.
    public var carrier: (any RunChangeCarrying)?
    /// The folder whose `.mcp.json` a run reads for `run.agent.mcp.allow`,
    /// given the project's root. The live value is the root itself; a test points it at a
    /// temporary folder, so the real reader still runs.
    public var mcpFolder: @Sendable (String) -> String = { $0 }
    /// Local log: tells the record sink that the run's VM fails open (`true`), so a
    /// log failure does not pause it. Called once a run has its VM, only when the project's
    /// `failClosed` is false. The default does nothing.
    public var logFailOpen: @Sendable (_ vm: VMID) -> Void = { _ in }
    /// Local log: the person's Resume of a run. Tries to leave a failed log; returns
    /// nil when the log is healthy (or was resumed), else the reason it stays failed. The
    /// default has no log to fail.
    public var logResume: @Sendable () async -> String? = { nil }
    /// The Mac's MCP files: the live value reads the person's Claude Code and
    /// Codex files; a test passes fixtures. The default reads nothing.
    public var hostMcpRead: @Sendable () -> HostMcpRead = { HostMcpRead() }
    /// The per-run choice of MCP servers to switch off, read
    /// when a run is resumed. The default keeps none.
    public var runTools: any RunToolStoring = NoRunTools()
    /// The notebook text of the memory links of a project and agent, capped at
    /// `MemoryLimits.maxNotebookCopyBytes`, and a note when it could not be read. The default
    /// has no link.
    public var memoryNotebook:
        @Sendable (_ projectId: String, _ agentId: String) async -> (
            notebook: (text: String, cut: Bool)?, note: String?
        ) = { _, _ in (nil, nil) }
    /// Offers the memory of a run's just-saved state as proposals to the notebooks of the
    /// pair's links. Nothing reaches a notebook without the person's approval.
    /// Returns the notes for the run's summary; it never throws, so a failure cannot fail the
    /// run's end. The default has no link and offers nothing.
    public var memoryOffer:
        @Sendable (_ runId: RunID, _ projectId: String, _ agentId: String) async -> [String] = {
            _, _, _ in []
        }
    /// Where the real values of typed browser passwords are kept. The default keeps
    /// none, so secret typing is refused.
    public var browserSecrets: any BrowserSecretStoring = UnavailableBrowserSecretStore()
    /// The browser data of every scope: sign-in cookies, encrypted, and the
    /// Chromium profile. Nil keeps none; the profile restore is still sent, with an empty tar.
    public var browserData: BrowserData?
    /// The protected paths the person allowed for a project. The
    /// default allows none.
    public var allowedPaths: @Sendable (_ projectId: String) -> [String] = { _ in [] }
    /// The public key line of the person's SSH key pair, made on first use. The default has no key, so a run that asks for the gate starts without it.
    public var sshPublicKey: @Sendable () throws(AviaryError) -> String = {
        throw AviaryError(.invalidState, message: "This build has no SSH key.")
    }
    /// Where the Desktop run finds the person's folders. Nil: this build has no
    /// Desktop run, and `ensureDesktopRun` refuses.
    public var desktop: DesktopRunSetup?
    /// The agent's own access request: raised in the daemon's request
    /// book with `source: agent`, then waited for. The person's answer once, session or
    /// project; every other end (refused, dropped, denied, expired, the run not Running) is
    /// `deny`. The default allows nothing.
    public var accessAsk:
        @Sendable (_ run: RunID, _ request: GuestAccessRequest) async -> AccessAnswer = {
            _, _ in .deny
        }
    /// The Mac's SSH agent. Nil: this build has none, and no run gets the socket.
    public var sshAgent: (any SSHAgentClient)?
    /// The open SSH streams of the run's VM whose server av-proxy saw prove its host key.
    public var openSSHSessions: @Sendable (_ run: RunID) -> [GatewaySSHSession] = { _ in [] }
    /// Writes the run's event of signatures made with the person's key.
    public var sshSigned: @Sendable (_ run: RunID, _ signed: SSHSigned) async -> Void = { _, _ in }
    /// The question before a signature, raised in the daemon's request book. The default
    /// asks nobody, so nothing is signed.
    public var sshAsk:
        @Sendable (_ run: RunID, _ question: SSHSignQuestion) async -> SSHSignVerdict = {
            _, _ in .unanswered
        }
    /// False when the run may not have a signature now. The default refuses.
    public var sshMaySign: @Sendable (_ run: RunID) async -> Bool = { _ in false }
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

/// The watcher of a run's shared workspace, as the coordinator calls it.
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

/// The watcher of the Mac's copy of a run's folders, as the coordinator calls it.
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

/// The clean-up of a run once it has ended, as the coordinator calls it.
/// `ChangeService` of AviaryChanges meets it. No call throws.
public protocol RunCleaning: Sendable {
    /// After the run's state moved to its end: the clean-up when its Changes are final, else
    /// the measure of its size. Returns lines for the daemon's log.
    func runEnded(run: RunID) async -> [String]
    /// After the state of a run that kept no work moved to its end (no output folder, or one
    /// being deleted): only what does not touch its Changes, such as base retention. Returns lines for the daemon's log.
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

/// The final checkpoint of a run, as the coordinator calls it. `FinalCheckpoints` of AviaryChanges meets it. No call throws: each records what went
/// wrong and returns notes for the run's report.
public protocol RunCheckpointing: Sendable {
    /// Before the VM stops: `flush`, the wait for `flushed`, pause, clone. `messages`
    /// carries the guest's control messages and ends when the VM stops.
    func capture(
        run: RunID, vm: VMID, stopped: Bool, vmStopped: Bool, cause: String?,
        guestProtocol: Int?,
        send: @escaping @Sendable (HostControlMessage) async throws(AviaryError) -> Void,
        messages: AsyncStream<GuestControlMessage>
    ) async -> [String]
    /// After the VM stopped: the diff and the change set.
    func makeChangeSet(run: RunID) async -> [String]
    /// After a restart, once the workspace was moved out of the VM.
    func recover(run: RunID) async -> [String]
    /// Before a Direct mount VM starts: the start snapshot. A note when it
    /// was skipped, nil otherwise.
    func directSnapshot(run: RunID, projectRoot: URL, limit: Int64) async -> String?
    /// After a Direct mount VM stopped: the list of changed files, the change status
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

/// A Direct mount start snapshot above this many bytes is skipped.
enum DirectSnapshotLimit { static let bytes: Int64 = 5 * 1024 * 1024 * 1024 }

/// The run coordinator. It takes a run from the request to
/// the end: configuration, image, disk check, share, workspace, VM, hello, `configureRun`,
/// `startAgent`, the terminal relay, and the end by exit, Stop, a closed terminal or a failure.
/// Every failure point cleans up and leaves the run recorded Failed with its reason.
public actor RunCoordinator {
    public static let idGenerator = ULIDGenerator()
    /// The Auto choices of a run start.

    /// What the CLI and the app read after a run ended.
    private struct Report {
        var end: RunEnd
        var banner: String
        var seconds: Int
        var folder: String?
        /// Lines about the end, for example a save of the agent's state that failed.
        var notes: [String] = []
    }

    /// Sees the values each `configureRun` is made from. For the start plan's vectors.
    private var startPlanObserver: (@Sendable (RunStartPlan) -> Void)?

    func observeStartPlan(_ observer: @escaping @Sendable (RunStartPlan) -> Void) {
        startPlanObserver = observer
    }
    let parts: RunCoordinatorParts
    /// Private to the coordinator; `RunRestarts.swift` reads it.
    var sessions: [RunID: RunSession] = [:]
    /// Direct mount runs between their check and their entry in `sessions`, by project id, so two starts that wait at the same time can't both pass.
    private var directStarts: [String: RunSession] = [:]
    /// The project roots this coordinator put on `ProtectedRoots`, by run.
    private var protectedRoots: [RunID: String] = [:]
    /// The roots of the runs of several folders, by run.
    private var protectedMultiRoots: [RunID: [String]] = [:]
    private var reports: [RunID: Report] = [:]
    /// The ends the store did not take, whole or without the result (`UnwrittenRunEnd`).
    private var unwrittenEnds: [RunID: UnwrittenRunEnd] = [:]
    /// The writes of held ends in progress (`settleEnd`).
    private var endWrites: [RunID: Task<Void, Never>] = [:]
    private var reportOrder: [RunID] = []
    /// The runs recorded Paused now.
    private var pausedRuns: Set<RunID> = []
    /// The notices of each run's Mac copy watcher, written one after the other.
    private var macCopyNotices: [RunID: AsyncStream<MacCopyChange>.Continuation] = [:]
    /// The VMs paused now, for any reason, as the VM manager last said.
    private var pausedVMs: Set<VMID> = []
    /// Why each of them is paused, from the last snapshot.
    private var pauseReasons: [VMID: Set<VMPauseReason>] = [:]
    /// The number of the VM manager's pause snapshot applied last.
    private var pauseGeneration: UInt64 = 0
    /// The runs whose Stop has begun, the Stop grace included.
    var stoppingRuns: Set<RunID> = []
    /// Answers to a restore the coordinator gave up waiting for. The guest may still send them;
    /// they are dropped when they come.
    private var lateStateAnswers: [RunID: Int] = [:]
    /// Finds the agent's session id while a run restores and saves its state.
    private var sessionFinders: [RunID: AgentSessionFinder] = [:]
    /// Lines about the restore and the save of the agent's state, kept for the run's report.
    private var stateNotes: [RunID: [String]] = [:]
    /// The resumes between their check and their session, keyed by the first run of their
    /// chain, with the new run's id: a second resume of the
    /// same chain meets this one and starts nothing.
    private var chainStarts: [RunID: RunID] = [:]
    /// The live runs that continue a saved state the daemon cannot
    /// look into, and the ended ones whose agent then ended with code 1 within its first
    /// seconds. A resume of one of the latter starts the agent fresh, once.
    private var uncheckedContinues: Set<RunID> = []
    private var failedContinues: Set<RunID> = []
    /// The runs whose restore was tried and did not end with `stateRestored`.
    /// Their save is skipped, so the earlier state is kept.
    private var failedRestores: Set<RunID> = []
    /// The runs whose stored state was set aside as `state.bad` after the guest answered that
    /// it could not restore it.
    private var setAsideRestores: Set<RunID> = []
    /// The runs whose end work (the save of the agent's state, then `finish`) has begun.
    private var endWorkRuns: Set<RunID> = []
    /// The end-of-run clean-ups in progress, each in a task of its
    /// own so a run's end never waits for one. `stopCleanups` cancels and awaits them.
    private var cleanupTasks: [UInt64: Task<Void, Never>] = [:]
    private var nextCleanupTask: UInt64 = 0
    private var cleanupsStopped = false
    /// The protocol number of each run's guest, from its `hello` (protocol 1 has no flush).
    private var guestProtocols: [RunID: Int] = [:]
    /// The ids of each run's access requests that wait for their answer. An id the guest
    /// sends again while it waits is dropped, so one id gets one answer.
    private var accessInFlight: [RunID: Set<String>] = [:]
    /// The SSH agent relay of each run whose `configureRun` carried `sshAgent`.
    private var sshAgents: [RunID: RunSSHAgent] = [:]
    /// The listeners of each run's forwarded ports, and the stream that writes their
    /// states in order.
    private var portRelays: [RunID: PortRelay] = [:]
    private var portStates: [RunID: AsyncStream<PortForwardState>.Continuation] = [:]
    /// The shell terminals of each run, from its first shell to its end.
    private var shellSlotsByRun: [RunID: ShellSlots<ShellRelay>] = [:]
    /// The runs whose `configureRun` carried the SSH gate, and the open
    /// connections to each run's gate.
    private var sshKeys: [RunID: String] = [:]
    /// The Direct mount roots of a run of several folders, set before
    /// the guest is configured; none for any other run.
    private var directRootMounts: [RunID: [DirectRootMount]] = [:]
    private var sshSlotsByRun: [RunID: ShellSlots<any GuestConnection>] = [:]
    /// The opening of a run's browser channel under way: calls at the same time wait
    /// for the same one.
    private var browserOpens: [RunID: Task<Result<Void, AviaryError>, Never>] = [:]
    /// The task that keeps each Running run's browser channel open.
    private var browserKeepers: [RunID: Task<Void, Never>] = [:]
    /// The last lock call of each run; the next one waits for it.
    private var browserLockCalls: [RunID: Task<Result<Void, AviaryError>, Never>] = [:]
    /// The heartbeat of each run whose browser the person holds, with its number.
    private var browserHeartbeats: [RunID: (number: Int, task: Task<Void, Never>)] = [:]
    private var browserHeartbeatCount = 0
    /// Numbers the person's Take control calls.
    private var browserLockEpochCount = 0
    /// The password fakes the secret path made for each run's browser. Only such a
    /// fake may be the password of an HTTP sign-in answer. Each fake maps to the host it was
    /// typed for, so removing a site's sign-ins drops its fakes.
    private var browserFakes: [RunID: [String: String]] = [:]
    /// The page fields of a run whose typed password the trace already
    /// names, so a step is recorded once per field, not once per keystroke.
    private var browserFields: [RunID: Set<String>] = [:]
    /// The browser data scope a person chose for a run before its start; a run with
    /// no entry uses the run scope of its resume chain.
    private var browserScopes: [RunID: String] = [:]
    /// The browser data of each started run, fixed at its start.
    private var browserRuns: [RunID: BrowserRunData] = [:]
    /// The per-user Desktop run: its id, the start under way, and the timer that ends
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
    /// The context request of each run and the call that waits for it.
    private struct ContextReads {
        var gate = ContextReadGate()
        var waiter: CheckedContinuation<Result<GuestControlMessage, AviaryError>, Never>?
        /// The request number `waiter` waits for.
        var waiterRequest = 0
        var timer: Task<Void, Never>?
        var dropsLogged = 0
    }
    private var contextReads: [RunID: ContextReads] = [:]
    /// `RunRestarts.swift`: the task that brings kept runs back, whether the
    /// daemon is stopping, the runs it stops, the runs that wait for disk space, and the VMs
    /// whose disk waits.
    var restartTask: Task<Void, Never>?
    var restartsStopped = false
    /// A pass of `restartTask` more is needed.
    var restartAgain = false
    /// The restarts that are starting their run now, and the runs that ended by themselves and
    /// wait for their next try, with the id promised to the new run.
    var restartAttempts: [RunID: Task<Void, Never>] = [:]
    var comebacks: [RunID: Task<Void, Never>] = [:]
    var promisedRuns: [RunID: RunID] = [:]
    var shutdownRuns: Set<RunID> = []
    var waitingForDisk: Set<RunID> = []
    var keptVMs: [RunID: VMID] = [:]
    /// The waiting runs the person stopped or deleted, while a try to bring them back may still
    /// be under way: it says nothing more about them.
    var personEnded: Set<RunID> = []
    /// The runs whose disks go when a run that is being deleted is gone.
    var disksOfDeleted: [RunID: [RunID]] = [:]
    /// How many finished runs the coordinator remembers for `banner` and
    /// `resultLine`.
    private static let reportLimit = 256

    public init(parts: RunCoordinatorParts) {
        self.parts = parts
    }

    /// The runs that have not ended.
    public var activeRuns: [RunID] { sessions.keys.sorted() }

    // MARK: Start

    /// The terminal size of a run started with `detached`.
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

    /// `desktop` is the daemon's own choice for the Desktop run and never comes from
    /// a client: only `startDesktopRun` passes true. A request from a client always starts an
    /// agent, whatever else it carries.
    /// `kept` is the daemon's own too: the run this start continues after a restart.
    func start(
        _ requested: StartRunRequest, desktop: Bool, kept: KeptStart? = nil,
        progress: @escaping @Sendable (RunProgress) -> Void
    ) async throws(AviaryError) -> RunLaunch {
        var request = requested
        if let roots = request.directRoots {
            // A run of several roots is a Direct run, its project the first root, with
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
            // No client terminal, so the size is fixed whatever the request said. The agent
            // still runs on a terminal of its own; a client attaches later.
            request.columns = Self.detachedColumns
            request.rows = Self.detachedRows
            request.stdin = .tty
            request.stdout = .tty
            request.stderr = .tty
        }
        try HeadlessRun.check(request)
        if request.interaction == .nobody { HeadlessRun.usePipes(&request) }
        try Self.refuseUnsupported(request)
        // The sign-in scope is one of three words; another text is refused before a run
        // exists.
        if let text = request.browserScope, BrowserScopeChoice(rawValue: text) == nil {
            throw AviaryError(
                .configInvalid, message: "The browser sign-in scope must be run, project or all.")
        }
        // A root the share check refuses (`/`, the home folder, a volume root) is refused here,
        // before a project file or a database row exists for it.
        // The check reads the whole folder, so other calls are answered while it runs. Nothing
        // above read the state of a run, and all below is read after this wait.
        let workspaces = parts.workspaces
        let checkedRoot = request.projectRoot
        try await FolderCheck.run { () throws(AviaryError) in
            try workspaces.openProject(path: checkedRoot).close()
        }
        if Task.isCancelled || FolderScanStop.requested?() == true {
            throw AviaryError(.invalidState, message: "The start was cancelled.")
        }
        let project = try await parts.projects.project(forFolder: request.projectRoot)
        let volumeUUID = parts.volumeUUID(project.path)
        if let kept {
            try kept.facts.checkProject(project, volumeUUID: volumeUUID, of: kept.run)
        }
        var config: FrozenRunConfig
        if let kept {
            config = try await keptConfig(request, projectFolder: project.path, old: kept.run)
        } else {
            config = try await parts.config.resolve(request, projectFolder: project.path)
            if let mode = try await resumeNetwork(request, config: config) {
                request.networkMode = mode
                config = try await parts.config.resolve(request, projectFolder: project.path)
            }
        }
        try Self.refuseUnsupported(config)
        // Roots are shared only by a Direct run; never an Isolated copy with roots.
        if request.directRoots != nil, config.filesystemMode != .direct {
            throw AviaryError(
                .configInvalid, message: "A run of several folders must use Direct mount.")
        }
        // `agents.<id>.enabled: false` stops the agent. Refused
        // before a run exists and before any VM or image work.
        guard config.agentEnabled else {
            throw AviaryError(
                .configInvalid,
                message: "The agent \(request.agentId) is not enabled: agents.\(request.agentId)"
                    + ".enabled is false in the settings. Set it to true to run this agent.")
        }
        let workingFolder = try Self.workingFolder(request, mount: project.path)
        var launch = try parts.agents.launch(agentId: request.agentId)
        try RunModelGateway.apply(
            config.modelGateway, to: &launch, config: &config, desktop: desktop)
        // What the configuration does not say is held to what the run before really had.
        let access = kept?.facts.access
        var heldBack: [String] = []
        if let access {
            let held = try access.hold(agentRules: launch.rules)
            launch.rules = held.rules
            heldBack = held.notes
        }
        // The Desktop run's program only waits; no credential, no task text.
        if desktop { launch = DesktopRun.launch(from: launch) }
        // The task text goes only as the definition's `promptArgs` say, after
        // `--`. An agent without them takes none. The message never quotes the text.
        if let prompt = request.prompt, launch.promptArguments(prompt) == nil {
            throw AviaryError(
                .configInvalid,
                message: "\(launch.displayName) takes no task text: its definition has no valid "
                    + "launch.promptArgs. Start it without a prompt.")
        }
        // Nothing special to an agent in code.
        if request.interaction == .nobody, launch.headless == nil {
            throw AviaryError(
                .configInvalid,
                message: "\(launch.displayName) cannot run a task with nobody there: its "
                    + "definition has no launch.headless.")
        }
        // Auto is no longer known: a request or setting that still says `auto` means no model.
        var retiredAuto: [String] = []
        if config.agentModel == "auto" {
            config.agentModel = nil
            retiredAuto = ["Auto is no longer available; the agent uses its own default model."]
        }
        // A model or effort under `allow`
        // that no level set gets an allowed value; the sign-in ways narrow to the allowed ones.
        try launch.applyPolicyFills(to: &config)
        // The fold refused the levels' arguments and variables; the run flag
        // arguments are no level, so they are checked here.
        if let refusal = launch.policyRunArgumentRefusal(
            runArguments: request.arguments, policy: config.policy?.document)
        {
            throw refusal
        }
        // The run's sign-in way, from any level, must be a way of the
        // agent's definition. Refused before a run exists.
        try RunSignIn.check(
            config.agentSignIn, credentials: launch.credentials, policy: config.policy)
        // Every refusal comes before a run exists.
        let resume: ResumePlan?
        switch try await resumeCheck(
            request, project: project, launch: launch, config: config, kept: kept)
        {
        case nil: resume = nil
        case .live(let live)?:
            // A chain has at most one live run. Nothing
            // starts; the client attaches to it. This is also the person's Resume of a run paused
            // for a failed log: it stays paused, and the person is told why, when
            // the test commit fails.
            // A fail-open run is attached to either way; the resume is still tried.
            let closed = sessions[live]?.config.failClosed ?? true
            if let why = await parts.logResume(), closed {
                throw AviaryError(
                    .invalidState,
                    message: "The run stays paused: the log of Aviary still fails (\(why)).")
            }
            return RunLaunch(
                runId: live, banner: "", warnings: [], terminal: nil, liveRun: true)
        case .plan(let plan)?: resume = plan
        }
        // The reservation holds until the session is known, or the start refused.
        defer { if let resume { releaseChain(resume.chainRoot, resume.newRun) } }
        // A Mac without Rosetta. The run does not start. Refused before a run
        // exists, so no image is built for it and an earlier run's disk stays where it is.
        if config.rosetta { try parts.vms.checkRosetta() }
        // The person's own arguments are checked against the MCP switches and
        // the project's `.mcp.json` is read now, so a refusal comes before a run exists.
        // The Mac's servers whose way is connect or copy join the same file.
        // The servers the person switched off for the run this
        // one resumes (the chain's target, not only the run named) narrow the Mac servers' ways
        // and, when the run limits its servers, the allow list.
        let toolSource = (resume?.source.id.rawValue) ?? request.resumeOf
        let disabledMcp = toolSource.map { parts.runTools.disabledMcp(run: $0) } ?? []
        let tools = RunToolChoice.apply(
            disabled: disabledMcp, allow: config.mcpAllow, ways: config.mcpWays)
        config.mcpAllow = tools.allow
        config.mcpWays = tools.ways
        let readHost = parts.hostMcpRead
        var host = HostMcpStart.make(
            ways: config.mcpWays, mode: config.network.mode, read: { readHost() })
        if let access { host = access.hold(host) }
        let (mcp, allowFromStart, hostAdded) = try launch.mcpStart(
            allow: config.mcpAllow, personArguments: config.agentArguments + request.arguments,
            projectRoot: parts.mcpFolder(project.path), host: host.members)
        // A run with an allowlist also allows its browser server.
        // With `features.browser` off the server is never added.
        var mcpAllow = allowFromStart
        if config.features.isOn(.browser), var names = mcpAllow,
            !names.contains(BrowserMcp.serverName)
        {
            names.append(BrowserMcp.serverName)
            mcpAllow = names
        }
        // Only the servers the file holds reach the gateway.
        let hostNetwork = host.network(added: hostAdded)
        // The per-run managed settings file, with the hook
        // set read now, so a set the agent does not name is refused before a run exists.
        let agents = parts.agents
        let agentId = request.agentId
        // The values the policy governs are pinned in the managed file.
        let pins = ManagedRunSettings.PolicyPins.make(
            config: config, models: launch.modelOptions.models)
        // What asking for permission means for a task depends on the agent.
        let askNote =
            request.interaction == .nobody
            ? try HeadlessRun.askNote(launch, config, barred: pins.disableBypass) : nil
        var hookSetSettings: Data?
        let managedFile = try launch.managedSettingsStart(
            hookSet: config.agentHookSet, allow: mcpAllow, pins: pins, sift: config.contextSift,
            loadHookSet: { (set: String) throws(AviaryError) -> Data in
                let data = try agents.hookSet(agentId: agentId, set: set)
                hookSetSettings = data
                return data
            })
        // Why a guest gets a file without the report-mode hook
        // or without Sift. Never a refusal; the files are made at configure (`RunStartPlan`).
        let settings = hookSetSettings
        let load = { (_: String) throws(AviaryError) -> Data in settings ?? Data() }
        let reportNote =
            managedFile == nil
            ? nil
            : launch.managedSettingsWithReport(
                hookSet: config.agentHookSet, allow: mcpAllow, pins: pins,
                sift: config.contextSift, loadHookSet: load
            ).note
        let siftNote = launch.managedSettingsWithSift(
            hookSet: config.agentHookSet, allow: mcpAllow, pins: pins, sift: config.contextSift,
            loadHookSet: load
        ).note
        // A rule the gateway cannot take is refused before a run exists.
        let network = try RunNetworkPlan.make(
            config.network, agentRules: launch.rules,
            mcp: (hostNetwork.rules, hostNetwork.loopbackPorts),
            agentCredentials: launch.credentials)
        var slots = network.slots
        for slot in hostNetwork.credentials.map(\.slot) where !slots.contains(slot) {
            slots.append(slot)
        }
        if let access {
            try access.check(slots: slots, person: KeptRunLimits.personRules(kept?.run.stats))
        }
        // A disk goes on with the image it was made of, while that is still there.
        let disk = resume?.disk
        let decision: RunImageDecision
        if let disk, let old = await image(of: disk) {
            decision = .boot(old, warning: nil)
        } else {
            decision = try await parts.images.choose(
                projectId: project.id, agentId: request.agentId, settings: config.image)
        }

        var image: RunImage?
        var warnings = askNote.map { [$0] } ?? []
        if !launch.undecodedHosts.isEmpty {
            warnings.append(AgentRules.notDecodedNote(launch.undecodedHosts))
        }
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
        // The new run keeps the choice, so a later restart still honours it.
        if !disabledMcp.isEmpty {
            try? parts.runTools.save(run: id.rawValue, disabledMcp: disabledMcp)
        }
        let session = RunSession(
            id: id, request: request,
            project: ProjectRecordSnapshot(
                id: project.id, path: project.path, name: project.name,
                volumeID: project.volumeID, fileID: project.fileID, volumeUUID: volumeUUID),
            config: config, launch: launch, workingFolder: workingFolder, phase: phase,
            progress: progress)
        session.isDesktop = desktop
        session.kept = kept
        session.keepsRunning = config.keepRunning && !desktop && !session.isTask
        session.disk = disk
        session.diskFallback = resume?.fallback
        session.slots = slots
        session.hostPrograms = host.programOf.filter { hostAdded.contains($0.key) }
        session.image = image
        session.pendingDecision = decision
        session.warnings = warnings
        // A run with nobody there takes no resume arguments.
        session.resumeArgs = session.isHeadless ? [] : resume?.arguments ?? []
        // A resume with no conversation to go on starts fresh.
        if let resume, resume.fresh { restoreNote(session, Self.freshResumeNote) }
        if let resume, resume.unchecked, !session.isHeadless { uncheckedContinues.insert(id) }
        // A Direct mount run works in the project, so it takes no Changes along.
        if config.filesystemMode != .direct, let source = resume?.source,
            source.changeStatus == .pending || source.changeStatus == .partial
        {
            session.carrySource = source.id
        }
        // Checked again here; a stored value that fails is noted, never passed.
        let model = launch.modelArguments(model: config.agentModel, effort: config.agentEffort)
        session.mcpArgs = mcp.arguments
        session.mcpFile = mcp.file
        session.mcpKept = mcp.kept
        // The one place the prompt is split. A prompt the
        // definition cannot take is not split (the start refused it before).
        session.taskRoot = resume?.chainRoot ?? id
        if let prompt = request.prompt, launch.promptArguments(prompt) != nil {
            session.promptSplit = PromptSplit.make(
                prompt.text, task: (resume?.chainRoot ?? id).rawValue, run: id.rawValue)
        }
        session.hostMcp = hostNetwork
        session.hookSetSettings = settings.map { String(decoding: $0, as: UTF8.self) }
        session.mcpAllow = mcpAllow
        session.managedPins = pins
        session.policyPins = managedFile == nil ? .none : pins
        if managedFile == nil, pins.disableBypass {
            restoreNote(session, ManagedRunSettings.noBypassPinNote)
        }
        session.managedReportNote = reportNote
        session.managedSiftNote = siftNote
        session.wantsSift = [.cap, .smart].contains(launch.siftLevel(config.contextSift))
        // The notebook of the pair's links, as a read-only copy. A failure to read
        // it does not stop the run; it is noted.
        // With `features.memory` off no notebook is copied.
        let memory =
            config.features.isOn(.memory)
            ? await parts.memoryNotebook(project.id, request.agentId)
            : (notebook: nil, note: nil)
        session.memoryNotebook = memory.notebook
        // The copy's own note needs the image; a queued run gets it at configure.
        let copyNote = image.flatMap { image in
            RunMemoryCopy.files(
                places: session.launch.files, notebook: memory.notebook, managed: managedFile,
                systemFiles: true, ownImage: RunMemoryCopy.isOwnImage(image.id),
                guide: Self.guide(session), guidePath: session.launch.guidePath
            ).note
        }
        session.memoryCopyNoted = image != nil
        // The prompt's file counts toward the home-files limits. A quick refusal for
        // the clear case only, before the VM starts: the guest's protocol is not known yet, so
        // only what goes to every guest is counted, not the sign-in and browser files. The real
        // check is at launch.
        let early = session.mcpFile.map { [$0] } ?? []
        let copyHome = image.map { image in
            RunMemoryCopy.files(
                places: session.launch.files, notebook: memory.notebook, managed: managedFile,
                systemFiles: true, ownImage: RunMemoryCopy.isOwnImage(image.id),
                guide: Self.guide(session), guidePath: session.launch.guidePath
            ).home
        }
        if let message = PromptSplit.refusal(
            file: session.promptSplit?.homeFile, others: early)
            ?? HomeFileRoom.refusal(
                early + (copyHome ?? []) + [session.promptSplit?.homeFile].compactMap { $0 })
        {
            throw AviaryError(.configInvalid, message: message)
        }
        for note in [memory.note, copyNote].compactMap({ $0 }) { session.warnings.append(note) }
        for warning in retiredAuto + config.notices + model.warnings + heldBack + host.notes
            + mcp.notes
        {
            session.warnings.append(warning)
            note(session, warning)
        }
        var row = Self.row(session, state: phase == .queued ? .queued : .starting)
        if desktop { row.title = DesktopRun.label }
        if let source = resume?.source {
            // Title and pin carry over.
            row.resumeOf = source.id.rawValue
            row.title = source.title
            row.pinned = source.pinned
            // The new run continues the same conversation, so it starts with that
            // session id; its own save replaces it only when the agent changed a session file.
            if let stored = source.agentSessionId, AgentSessionId.isValid(stored) {
                row.agentSessionId = stored
            }
        }
        // One Direct mount run per project. Checked with no wait before the session
        // is known, and held until `start` returns.
        let directKey = config.filesystemMode == .direct ? Self.directKey(session) : nil
        if let directKey {
            try refuseSecondDirect(session)
            directStarts[directKey] = session
        }
        defer { if let directKey { directStarts[directKey] = nil } }
        if kept != nil {
            guard !restartsStopped else { throw Self.restartsStoppedError }
        } else {
            // The person resumed the chain by hand: nothing of it comes back by itself.
            for id in resume?.marked ?? [] { try await parts.records.clearKept(id) }
            // The VM takes only a disk that is marked.
            if let disk { try await parts.records.setDiskKept(disk.run, true) }
        }
        try await parts.records.insert(row)
        try? await parts.records.touchProject(project.id, at: parts.now())
        sessions[id] = session
        session.driveTask = Task { await self.drive(session) }
        if kept != nil, restartsStopped {
            shutdownRuns.insert(id)
            session.stopActor = .macSystem
            deliver(id, .stopRequested)
        }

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

    /// Stops a run: `signal TERM` to the agent, 10 seconds, then the VM is stopped.
    /// The run ends Interrupted. Returns when the run has ended. A run that ended already is not
    /// an error.
    ///
    /// This is the person's stop, so the run no longer comes back after a restart, nor does the
    /// run it continues. A run that ended and came back as another one stops that one too:
    /// the person may still see the old run as waiting. The daemon's own stop is
    /// `stopForShutdown`.
    public func stop(_ id: RunID) async throws(AviaryError) {
        try await stop(id, by: .macUser)
    }

    /// The same stop with nobody behind it: the client that started the run went away before it
    /// had the reply, so Aviary ends the run by its own rule.
    public func stopForLostClient(_ id: RunID) async throws(AviaryError) {
        try await stop(id, by: .macSystem)
    }

    func stop(_ id: RunID, by actor: EventActor) async throws(AviaryError) {
        var stopped = try await forgetKept(id)
        if sessions[id] == nil, try await stopSuccessors(of: id, by: actor) { stopped = true }
        if stopped, sessions[id] == nil { return }
        let lives = sessions[id] != nil
        try await stopSession(id, by: actor)
        // The run may have ended by itself just before, and kept its disk to come back.
        if lives { await forgetComeback(id) }
    }

    func stopSession(_ id: RunID, by actor: EventActor) async throws(AviaryError) {
        guard let session = sessions[id] else {
            if reports[id] != nil { return }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        // The first one who asked is the one who stopped it.
        if session.stopActor == nil { session.stopActor = actor }
        // Marked before the event is handled, so an attach in between is refused too.
        if session.phase < .ending { stoppingRuns.insert(id) }
        deliver(id, .stopRequested)
        _ = await waitForEnd(session)
    }

    /// Attaches one more terminal to a Running run and returns
    /// the client's end. The terminal first gets the last 1 MiB of the
    /// agent's output, then what follows. A run that is not
    /// Running, or whose Stop has begun, is refused with `invalidState`, one that is not known
    /// with `notFound`, and a run with all its terminals with `capacity`. A run recorded Paused
    /// is live and may be attached.
    public func attach(_ id: RunID) async throws(AviaryError) -> FileHandle {
        try attachable(id)
        // An attach resumes a VM on standby first. A resume that fails refuses the attach.
        try await wakeFromStandby(id, cause: .attach)
        return try attachable(id).relay.attach()
    }

    /// The VM of a Running run whose Stop has not begun, for files given to it. A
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

    // MARK: Shell terminals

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
        browserOpens.removeValue(forKey: id)?.cancel()
        browserKeepers.removeValue(forKey: id)?.cancel()
        browserLockCalls.removeValue(forKey: id)
        browserFakes.removeValue(forKey: id)
        browserFields.removeValue(forKey: id)
        // The run scope follows the resume chain, so its passwords,
        // cookies and profile stay until the run is deleted (`runDeleted`).
        parts.gateways.setBrowserCookieSink(run: id, nil)
        browserScopes.removeValue(forKey: id)
        browserRuns.removeValue(forKey: id)
        browserHeartbeats.removeValue(forKey: id)?.task.cancel()
        sessions[id]?.browser.close()
    }

    // MARK: The SSH gate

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
                // Each change is looked at again by the Desktop run's timer, from the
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

    /// The banner of a run, as printed on stderr.
    public func banner(for id: RunID) -> String? {
        sessions[id]?.banner ?? reports[id]?.banner
    }

    /// The result line of a finished run, for the preview, after the run's notes.
    public func resultLine(for id: RunID) -> String? {
        guard let report = reports[id] else { return nil }
        let line = RunBanner.resultLine(seconds: report.seconds, folder: report.folder)
        return (report.notes.map { RunBanner.prefix + $0 } + [line]).joined(separator: "\n")
    }

    /// The notes about the restore and the save of the agent's state of a run, for
    /// `RunSummary.notes`. Bounded as `RunSummary` bounds
    /// them. Empty for a run the coordinator does not know or does not remember.
    public func notes(for id: RunID) -> [String] {
        RunSummary.boundedNotes(reports[id]?.notes ?? stateNotes[id] ?? [])
    }

    /// The policy a living run started with. A run the coordinator
    /// does not hold, or one that has ended, is not living: its changes meet the policy read now.
    public func startPolicy(_ id: RunID) -> RunStartPolicy {
        guard let session = sessions[id], session.phase < .ended else { return .notLiving }
        return .living(session.config.policy)
    }

    /// The feature switches a living run started with; nil for a
    /// run that does not live, whose feature calls meet the configuration read now.
    public func featureSwitches(_ id: RunID) -> FeatureSwitches? {
        guard let session = sessions[id], session.phase < .ended else { return nil }
        return session.config.features
    }

    /// True while a run the coordinator still holds is ending: its Stop has begun or its end
    /// work is in progress, for `RunSummary.ending`. False for a run it does not hold.
    public func isEnding(_ id: RunID) -> Bool {
        guard let session = sessions[id] else { return false }
        return stoppingRuns.contains(id) || endWorkRuns.contains(id) || session.phase >= .ending
    }

    /// The end of run `id` that the store did not take, or nil. The run's row does not say it.
    public func unwrittenEnd(_ id: RunID) -> UnwrittenRunEnd? { unwrittenEnds[id] }
    public func allUnwrittenEnds() -> [RunID: UnwrittenRunEnd] { unwrittenEnds }

    /// Writes the end of a run whose work is done. A write that fails is tried once more, without
    /// the task's result, which can be the part that does not fit. What the store did not take is
    /// kept in memory, so nobody waits for the end of a run that is over.
    private func recordEnd(_ id: RunID, _ end: UnwrittenRunEnd) async {
        if let code = end.exitCode {
            try? await parts.records.setExit(id, code: code, endedAt: end.endedAt)
        }
        if let reason = end.failureReason {
            try? await parts.records.setFailure(id, reason: reason)
        }
        if let reason = end.reason { try? await parts.records.setEndReason(id, reason) }
        do {
            try await parts.records.moveToEnd(
                id, end.state, endedAt: end.endedAt, task: end.task, actor: end.actor)
            unwrittenEnds[id] = nil
            return
        } catch {}
        // Held before the second write: whoever asks right after it finds the result too.
        unwrittenEnds[id] = end
        do {
            try await parts.records.moveToEnd(
                id, end.state, endedAt: end.endedAt, task: nil, actor: end.actor)
            // With a result it stays: the row says how the run ended, not what its program said.
            if end.task == nil { unwrittenEnds[id] = nil }
        } catch {
            parts.log(
                "Run \(id.rawValue): its end (\(end.state.rawValue)) could not be stored: "
                    + "\((error as? AviaryError)?.message ?? "\(error)")")
        }
    }

    /// Writes the end of run `id` again when the store did not take it, so a delete or a resume
    /// finds a run that is over. Throws, with nothing changed, when it still cannot be written.
    /// Does nothing for a run whose row has ended or that the coordinator still drives.
    public func settleEnd(_ id: RunID) async throws(AviaryError) {
        guard sessions[id] == nil, let end = unwrittenEnds[id] else { return }
        guard let row = try await parts.records.storedRun(id), !row.state.isEnded else { return }
        // Two callers share one write.
        let write = endWrites[id] ?? Task { await self.recordEnd(id, end) }
        endWrites[id] = write
        await write.value
        endWrites[id] = nil
        guard let now = try await parts.records.storedRun(id), !now.state.isEnded else { return }
        throw AviaryError(
            .internal,
            message: "The run \(id.rawValue) is over, but its end could not be stored, so nothing "
                + "was changed. Check the free disk space and try again.")
    }

    // MARK: Pause

    /// The VM manager paused or resumed VMs, for disk space, for sleep or on standby.
    /// `snapshot` holds every VM paused now, with its reasons. A Running run whose VM is in it
    /// is recorded Paused; a Paused run whose VM is not is recorded Running again. A run that
    /// is not Running yet changes when it gets there. A record that cannot be written leaves
    /// the run as it was.
    ///
    /// A snapshot older than one applied already is dropped, so a snapshot
    /// read before a standby change can never undo it. A run on standby whose VM no
    /// longer has the reason `standby` (a resume that passed its limit landed later) is awake.
    public func vmPauseChanged(_ snapshot: VMPauseSnapshot) async {
        guard snapshot.generation > pauseGeneration else { return }
        pauseGeneration = snapshot.generation
        pausedVMs = snapshot.paused
        pauseReasons = snapshot.reasons
        for id in sessions.keys.sorted() {
            guard let s = sessions[id], s.onStandby, s.standbyWakes == 0, s.standbyPause == nil,
                let vm = s.vm?.id, !snapshot.standby.contains(vm)
            else { continue }
            s.onStandby = false
            s.standby?.woke()
            await parts.records.recordHostEvent(id, .wake(.lateResume), actor: .macSystem)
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

    /// Why run `id` is paused now: what only the Mac can change comes first. Nil for a run that is
    /// not Paused, and when no reason is known.
    public func pauseReason(_ id: RunID) -> RunPauseReason? {
        guard pausedRuns.contains(id), let s = sessions[id], let vm = s.vm?.id else { return nil }
        let reasons = pauseReasons[vm] ?? []
        if reasons.contains(.disk) { return .lowDisk }
        if reasons.contains(.sleep) { return .macSleep }
        return reasons.contains(.standby) || s.onStandby ? .standby : nil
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
                s.id, to: pause ? .paused : .running, startedAt: nil, endedAt: nil,
                // The Mac's sleep, a full disk and a log that fails are rules of Aviary.
                actor: s.pauseActor ?? .macSystem)
        } catch {
            guard s.phase == .running else { return }
            if pause { pausedRuns.remove(s.id) } else { pausedRuns.insert(s.id) }
        }
    }

    // MARK: Standby

    /// Pause by hand puts run `id` on standby at once. Resume works as for an idle run:
    /// a frame to the guest, an attach or a Stop. A run on standby already is left as it is.
    /// Refused with `invalidState` for a run that is not Running (Queued, Starting, being
    /// stopped or ended) or whose agent is in its turn, and with `notFound` for a
    /// run the daemon does not know.
    public func pause(_ id: RunID) async throws(AviaryError) {
        guard let s = sessions[id] else {
            if reports[id] != nil { throw Self.notPausable(id) }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard !s.isTask else { throw Self.taskNotPausable }
        // A standby pause under way finishes first, so the reply tells its outcome.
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

    // MARK: Context files

    /// Lists every context entry of the run's agent definition, one request after the other.
    /// An entry the guest answers `notFound`, `refused` or `failed` is returned with that
    /// status. An answer that breaks a limit, no answer within 10 seconds, or the end of the
    /// run fails the call.
    /// `only` keeps the entries with these ids; nil lists them all.
    public func contextFiles(
        runId id: RunID, only: Set<String>? = nil
    ) async throws(AviaryError) -> ContextFilesReply {
        var entries = try contextSession(id).0.launch.context?.files ?? []
        if let only { entries = entries.filter { only.contains($0.id) } }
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

    /// Reads the start of file `index` of the listing of entry `entry`. The entry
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
        // taken in between would clear the gate with nobody to resume.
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
    /// waiter was stored). `resumeContextRead` takes the waiter out, so a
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
            // A guest that floods the channel with answers fills the log. The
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

    /// A task has nobody who could wake it.
    static let taskNotPausable = AviaryError(
        .invalidState, message: "A task is not paused. Stop it instead.")

    public static func notPausable(_ id: RunID) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The run \(id.rawValue) is not Running. Only a Running run can be paused.")
    }

    /// A Pause while the agent works could cut its model request.
    static func agentWorking(_ id: RunID) -> AviaryError {
        AviaryError(.invalidState, message: "The agent is working. Pause when its turn ends.")
    }

    /// True while a run may go on standby: Running, and not being stopped or ended.
    private func standbyAllowed(_ s: RunSession) -> Bool {
        s.phase == .running && !s.isTask && !stoppingRuns.contains(s.id)
            && !endWorkRuns.contains(s.id) && s.standby?.hasEnded == false
    }

    /// The limit counts from the program's start.
    private func startTimeLimit(_ s: RunSession) {
        guard let minutes = s.maxMinutes else { return }
        let inbox = s.inbox
        s.timeLimit = RunTimeLimit(
            minutes: minutes, clock: parts.limitClock ?? RunTimeLimit.macClock,
            reached: { inbox.post(.timeLimitReached) })
    }

    /// The arguments that skip the agent's own questions, as this start takes them.

    private func makeStandby(_ s: RunSession) -> StandbyClock {
        let id = s.id
        let clock = StandbyClock(
            clock: parts.standbyClock ?? SuspendingTelemetryClock(),
            limit: parts.timings.standbyIdle,
            wake: { [weak self] in await self?.wakeForTurn(id) },
            fire: { [weak self] in await self?.standbyFired(id) })
        // A task run is never idle for its clock.
        clock.hold(s.keepsRunning || s.isTask)
        s.standby = clock
        return clock
    }

    /// A turn began while the run was on standby or going on it. A request sent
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
        guard standbyAllowed(s), !clock.isTurnOpen, !clock.isHeld, let vm = s.vm?.id else {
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
    /// The task clears `standbyPause` itself, as its last step on this actor. When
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
        s.standbyByHand = byHand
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
        // A run on standby forwards nothing; the listeners open again at the wake.
        await portRelays[s.id]?.close()
        let actor: EventActor = s.standbyByHand ? .macUser : .macSystem
        await parts.records.recordHostEvent(s.id, event, actor: actor)
        s.pauseActor = actor
        await standbyChanged(s, vm: vm, paused: true)
        s.pauseActor = nil
        return nil
    }

    /// After a standby change the run states follow the VM manager's own snapshot,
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

    /// Resumes run `id` from standby, when it is on standby. A pause for sleep or disk
    /// stays. Throws, with the run still on standby, when the resume failed.
    func wakeFromStandby(_ id: RunID, cause: RunWakeCause) async throws(AviaryError) {
        guard let s = sessions[id], let clock = s.standby else { return }
        // A standby pause under way finishes first, so the resume comes after it.
        while let pending = s.standbyPause { _ = await pending.value }
        guard s.onStandby else {
            // The clock decided, but the VM was never paused. No wake is recorded,
            // and the clock's call finds the run awake.
            if clock.isStanding, s.standbyPause == nil { clock.woke() }
            return
        }
        guard let vm = s.vm?.id else {
            s.onStandby = false
            clock.woke()
            return
        }
        // A wake the person causes also tries the log's Resume; when the log still
        // fails, the run stays paused for it and the person is told why after the wake.
        var logWhy: String?
        if cause == .attach || cause == .input, s.config.failClosed {
            logWhy = await parts.logResume()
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
        // is closed again.
        if let relay = portRelays[id] {
            await relay.open()
            if portRelays[id] !== relay { await relay.close(final: true) }
        }
        let actor: EventActor =
            switch cause {
            case .attach, .input, .kept: .macUser
            // A stop with nobody behind it is a limit or a lost keeper.
            case .stop: s.stopActor ?? .macSystem
            case .turn, .lateResume: .macSystem
            }
        await parts.records.recordHostEvent(id, .wake(cause), actor: actor)
        s.pauseActor = actor
        await standbyChanged(s, vm: vm, paused: !runs)
        s.pauseActor = nil
        if let logWhy {
            throw AviaryError(
                .invalidState,
                message: "The run stays paused: the log of Aviary still fails (\(logWhy)).")
        }
    }

    /// The run is ending: its clock stops for good, and a VM on standby is resumed:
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

    // MARK: Recovery

    /// After a restart: stops the VMs a dead daemon left, then marks every run found Queued,
    /// Starting or Running as Interrupted. A workspace that reached the VM's share is moved to
    /// the run's folder, as for a Stop. Returns the runs it changed. The VM disks of the runs
    /// marked to keep running stay; `restartKept` starts those runs again.
    @discardableResult
    public func recover() async throws(AviaryError) -> [RunID] {
        let kept = await markKeptAfterCrash(try await parts.records.activeRuns())
        _ = try await parts.vms.recoverAfterRestart(keeping: kept)
        var changed: [RunID] = []
        var firstError: AviaryError?
        // Each run is handled on its own, so one failure leaves the others marked.
        for run in try await parts.records.activeRuns() where sessions[run.id] == nil {
            do {
                try await recoverOne(run, keepsDisk: kept.contains(run.id))
                changed.append(run.id)
            } catch {
                firstError = firstError ?? error
            }
        }
        // A recovered run is measured, and cleaned up when it is ready, off the start.
        startCleanups(changed)
        if let firstError { throw firstError }
        return changed
    }

    /// Safe after a crash between any two steps of `finish`: a workspace that was moved out
    /// already is kept and never deleted.
    private func recoverOne(_ run: Run, keepsDisk: Bool) async throws(AviaryError) {
        if keepsDisk { keptVMs[run.id] = run.vmId }
        if run.filesystemMode == .direct {
            // Nothing of a Direct mount run is in the VM's folder but the inbox,
            // and there is no workspace or checkpoint to keep. The run folder stays.
            if let vm = run.vmId, !keepsDisk { try? await parts.workspaces.discardVMFolder(vm) }
            // With the run's `batch` loss and no end marker, in one transaction.
            try await parts.records.moveRecovered(run.id, endedAt: parts.now())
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
                    if keepsDisk { await giveUpKept(run.id, Self.workNotSaved) }
                }
            }
            if !moveFailed, !keepsDisk {
                try? await parts.workspaces.discardVMFolder(vm)
            } else {
                // The kept folder does not keep the clones of the further folders.
                try? await parts.workspaces.discardVolumes(vm: vm)
            }
        }
        if !kept {
            try? await parts.workspaces.discardRunFolder(run.id)
            await parts.history?.removeHistory(run: run.id)
        }
        // The workspace as it stands becomes an incomplete checkpoint and change set.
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
        // With the run's `batch` loss and no end marker, in one transaction.
        try await parts.records.moveRecovered(run.id, endedAt: parts.now())
    }

    // MARK: The run

    private func drive(_ s: RunSession) async {
        var finish: RunFinish
        do {
            try await launch(s)
            s.phase = .running
            s.reachedRunning = true
            keepBrowser(s)
            resolveStart(s, .success(startedRun(s)))
            // A VM paused while the run was starting makes the run Paused at once.
            await applyPause(s)
            finish = await supervise(s)
        } catch {
            finish = classify(error, s)
        }
        s.failedContinue = couldNotContinue(s, finish)
        // The cleanup runs in a task of its own, so a cancel of the run's task cannot cut it.
        let outcome = finish
        endWorkRuns.insert(s.id)
        // The browser profile is saved while the browser's connection is open.
        await saveBrowserProfile(s)
        // The shells end before the save and the flush.
        closeShells(s.id)
        // So do the forwarded ports.
        await closePortRelay(s.id)
        // An ending run never goes on standby, and the save of the agent's state and the
        // checkpoint need its VM awake. A VM that stays on standby is not asked
        // for the state.
        if !s.standbyWakeFailed, await !endStandby(s, cause: .stop) { s.standbyWakeFailed = true }
        await Task {
            // The save comes after the agent exits and before the VM stops.
            await self.saveState(s, outcome)
            // The checkpoint comes before the VM stops.
            await self.captureCheckpoint(s, outcome)
            await self.finish(s, outcome)
        }.value
    }

    private func startedRun(_ s: RunSession) -> RunLaunch {
        // The launch takes the client's end. The session keeps no copy, so the relay's end
        // sees the client's close.
        let client = s.terminal?.client
        s.terminal?.client = nil
        return RunLaunch(
            runId: s.id, banner: s.banner, warnings: s.warnings,
            terminal: client)
    }

    /// The sequence up to the running agent.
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
            // The free-disk refusal is the one that
            // stopping other runs can help, so it names the runs with no terminal attached.
            let hint = Self.unattachedHint(unattachedRuns(except: s.id))
            throw hint.isEmpty ? error : AviaryError(.capacity, message: error.message + " " + hint)
        }
        guard let image = s.image else {
            throw AviaryError(.internal, message: "The run has no image to boot.")
        }
        // The image id, version and digest are stored once, before the VM starts.
        try await parts.records.setImage(s.id, image: image)

        let project = try await openedProject(s)
        try project.verify()
        // A run of several roots shares them all; the first root is also the project.
        let directRoot: URL?
        let rootsShare: (any RunDirectRootsShare)?
        if let paths = s.request.directRoots {
            directRoot = nil
            rootsShare = try await openDirectRoots(s, paths)
        } else {
            directRoot = try await directMountRoot(s, project: project)
            rootsShare = nil
        }
        // The start snapshot, a record on the Mac that the VM never sees.
        if let root = directRoot, let checkpoints = parts.checkpoints,
            let text = await checkpoints.directSnapshot(
                run: s.id, projectRoot: root, limit: DirectSnapshotLimit.bytes)
        {
            note(s, text)
        }
        // A run of several roots has no snapshot; a live record of the changed
        // paths takes its place.
        if let share = rootsShare, let checkpoints = parts.checkpoints,
            let text = await checkpoints.directRootsStart(run: s.id, roots: share.urls)
        {
            note(s, text)
        }
        // A further folder that is refused stops the start before the VM boots.
        if !s.config.volumes.isEmpty {
            try await checkFurtherFolders(s, project: project)
        }
        try check(s)

        // The secrets are read now, just before the VM and its gateway start. The coordinator
        // keeps only the placeholders.
        let id = s.id
        var plan = try RunNetworkPlan.make(
            s.config.network,
            agentRules: RunModelGateway.named(s.launch.rules, run: s.id.rawValue),
            mcp: (s.hostMcp.rules, s.hostMcp.loopbackPorts),
            agentCredentials: s.launch.credentials)
        plan.mcpCredentials = RunMcpCredentials(s.hostMcp.credentials)
        plan.fold = s.config.agentFold
        plan.maxModelCalls = s.config.maxModelCalls
        plan.keyScope = RunKeyScope(
            project: s.project.id, policy: s.config.policy?.document,
            variables: Set(s.launch.defaultEnvironment.keys).union(s.launch.environment.keys))
        let document = s.config.policy?.document
        let effective = s.config.effectiveConfig
        plan.keyScope?.keepsKeyAnswers =
            PolicyGate.allowsAccessKind(.key, effective: effective, under: document)
            && PolicyGate.allowedAnswers(effective: effective, under: document)?
                .contains(.project) ?? true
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
                },
                modelCallLimit: { [inbox = s.inbox] in inbox.post(.modelCallLimitReached) },
                modelGatewayCeiling: { [inbox = s.inbox] of in
                    inbox.post(.modelGatewayCeilingReached(of))
                }))
        s.signInStart = parts.gateways.signInStart(run: id)
        for text in s.signInStart.notes { note(s, text) }
        try check(s)

        // The switch is stored before the VM boots, so the run's first lifecycle
        // event carries it, and the VM is exempt from the log pause from its first moment.
        if !s.config.failClosed { try await parts.records.setFailOpen(s.id) }
        // The policy the run starts with is stored before the move to Running.
        try await parts.records.setPolicy(s.id, s.config.policy.map(PolicyStamp.init))
        // The mark moves before the disk does. A crash from here on finds it on this run,
        // whose disk is either here or still with the run before.
        if let kept = s.kept {
            try await parts.records.moveKept(from: kept.run.id, to: s.id)
            s.markMoved = true
            // What the person chose while the run was starting wins over what moved.
            try await storeKeepChoice(s)
            try check(s)
        }
        let vm = try await startVM(
            s,
            RunVMStart(
                runId: s.id, image: image, cpus: s.config.cpus,
                memoryBytes: s.config.memoryBytes, rosetta: s.config.rosetta,
                share: rootsShare ?? project, directRoot: directRoot,
                directRoots: rootsShare?.urls ?? [],
                waitingForMemory: { [weak self, id = s.id] in
                    Task { await self?.waitingForMemory(id) }
                }, failOpen: !s.config.failClosed))
        s.vm = vm
        watchVM(s, vm.id)
        try await parts.records.setVM(s.id, vm: vm.id)
        await releaseOldDisk(s)
        if !s.config.failClosed { parts.logFailOpen(vm.id) }
        try check(s)
        if let pem = try parts.gateways.caCertificate(run: s.id) {
            guard !pem.isEmpty else {
                throw AviaryError(
                    .internal, message: "The run's network gateway has no CA certificate.")
            }
            s.caCertificate = pem
        }

        // A Direct mount shares the project itself. No copy, no history, no Mac copy.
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
        // The share holds the workspace now. A watcher that can't start costs the run only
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
        var terminal = try parts.relays.makeRelay(
            guest: s.isHeadless ? NoInputLink() as any TerminalGuestLink : vm.channels,
            handlers: relayHandlers(s.id),
            run: RunRelayContext(
                runId: s.id, columns: s.request.columns, rows: s.request.rows,
                // What a client types to a task is dropped, so it wakes and holds nothing either.
                standby: s.isHeadless
                    ? nil
                    : StandbyTerminalGate(
                        clock: standby,
                        wake: { [id = s.id] () async throws(AviaryError) in
                            try await self.wakeFromStandby(id, cause: .input)
                        },
                        applyHold: parts.standby.applyHold(run: s.id))))
        if s.isHeadless {
            // Every frame of the guest passes the bounded collector.
            let output = HeadlessOutput()
            s.headlessOutput = output
            terminal.relay = HeadlessRelay(terminal.relay, output: output)
        }
        s.terminal = terminal
        if s.request.detached == true {
            // Nobody holds the first terminal. Closing its client end leaves the relay
            // with no terminal, and the run goes on; a client attaches later with `attach`.
            try? s.terminal?.client?.close()
            s.terminal?.client = nil
        }
        // The terminal must be attached before the agent starts.
        await vm.channels.attachTerminal(terminal.relay)

        // A guest older than Direct mount would refuse it, or worse, take the
        // project for a workspace copy.
        if isDirect, (guestProtocols[s.id] ?? 0) < GuestProtocol.firstDirectProtocol {
            throw AviaryError(.invalidState, message: Self.noDirectMountMessage)
        }
        // Containers off needs a guest that can turn them off; an
        // older guest would keep Podman usable, so the run does not start (fail closed).
        if let refusal = Self.containersOffGate(
            on: s.config.features.isOn(.containers), guestProtocol: guestProtocols[s.id] ?? 0)
        {
            throw refusal
        }
        // Several roots need the guest of protocol 12.
        if let refusal = Self.directRootsGate(
            count: directRootMounts[s.id]?.count ?? 0, guestProtocol: guestProtocols[s.id] ?? 0)
        {
            throw refusal
        }
        // A guest older than further folders can't bind them (protocol 4).
        if !workspace.volumes.isEmpty,
            (guestProtocols[s.id] ?? 0) < GuestProtocol.firstVolumesProtocol
        {
            throw AviaryError(.invalidState, message: GuestProtocol.noVolumesMessage)
        }
        // A guest older than the system files cannot hold a hook set (protocol 6).
        if s.config.agentHookSet != nil, !sendsSystemFiles(s) {
            throw AviaryError(.invalidState, message: ManagedRunSettings.noHookSetMessage)
        }
        // The policy's pins travel in the same system file.
        if s.policyPins != .none, !sendsSystemFiles(s) {
            throw AviaryError(.invalidState, message: ManagedRunSettings.noPinsMessage)
        }
        // Say once why a run that asks for Sift has no hook.
        if s.wantsSift {
            if (guestProtocols[s.id] ?? 0) < GuestProtocol.firstSiftProtocol {
                restoreNote(s, ManagedRunSettings.noSiftNote)
            } else if let text = s.managedSiftNote {
                restoreNote(s, text)
            }
        }
        if let note = startPlan(s, workspace).wrapSift().note { restoreNote(s, note) }
        // Before the guide is made, which names the SSH socket only when the relay exists.
        await startSSHRelay(s)
        // The real check: the list that is sent, with the guest's protocol known.
        let others = startPlan(s, workspace).homeFilesBeforePrompt()
        if let message = PromptSplit.refusal(file: s.promptSplit?.homeFile, others: others)
            ?? HomeFileRoom.refusal(others + [s.promptSplit?.homeFile].compactMap { $0 })
        {
            throw AviaryError(.invalidState, message: message)
        }
        setTimer(s, .readyTimeout, after: parts.timings.readyWait)
        prepareSSH(s)
        try await vm.channels.send(.configureRun(configureRun(s, workspace)))
        try await awaitReady(s)
        s.timer?.cancel()
        try check(s)
        // The guest is ready, so the forwarded ports listen. A port that can't is
        // reported in its state; the run starts anyway.
        await startPortRelay(s, channels: vm.channels)

        // The restore comes after `ready` and before `startAgent`.
        let restored = try await restoreState(s, channels: vm.channels)
        try check(s)
        // The scope's sign-ins reach the gateway, and the profile the guest, before the
        // agent and the browser start.
        await startBrowserCookies(s)
        await restoreBrowserProfile(s, channels: vm.channels)
        try check(s)

        try await vm.channels.send(.startAgent(startAgent(s)))
        terminal.relay.start()
        // The program's standard input ends at once.
        if s.isHeadless { try await vm.channels.sendTerminal(.endOfInput) }

        let started = parts.now()
        try await parts.records.move(
            s.id, to: .running, startedAt: started, endedAt: nil,
            // A kept run that Aviary started again has nobody who asked for this start.
            actor: s.kept == nil ? .macUser : .macSystem)
        s.runningSince = started
        startTimeLimit(s)
        // The idle time counts from the agent's start.
        parts.standby.register(standby, run: s.id, vm: vm.id)
        standby.start()
        s.banner = RunBanner.lines(
            agent: s.launch.displayName, project: s.project.name, imageVersion: image.version,
            config: s.config, workspace: workspace, network: parts.network,
            restoredState: restored, imageLabel: image.label
        ).joined(separator: "\n")
    }

    /// The image was chosen before the run had a row, so a base
    /// retention in that moment did not see the run and may have deleted the version. Now the
    /// row holds it; when the version is gone or being deleted, the image is chosen once more.
    private func chooseAgainIfGone(_ s: RunSession) async throws {
        guard let chosen = s.image, await !parts.images.isUsable(chosen) else { return }
        try await chooseAgain(s)
    }

    /// Chooses the image of today for a run whose row says Starting already.
    private func chooseAgain(_ s: RunSession) async throws(AviaryError) {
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

    /// After the report time the coordinator says "No response from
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
            case .guest(.status(let status)) where status.state == "rosettaFailed":
                throw AviaryError(
                    .invalidState,
                    message: "The project sets image.rosetta: true, but Rosetta could not be set "
                        + "up in the VM, so the run did not start. The reason is in the VM's "
                        + "console log. Without the key the run starts and runs no Intel programs.")
            case .guest(.status(let status)) where status.state == "agentFormFailed":
                throw AviaryError(
                    .invalidState,
                    message: "The VM was not told about the agent, so Aviary's hooks and home "
                        + "files would be off. They protect you, so the run did not start. Update "
                        + "Aviary or rebuild the base image.")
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
            case .exit, .graceOver, .timeLimitReached, .modelCallLimitReached,
                .modelGatewayCeilingReached:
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
                s.endedByItself = true
                await drainTerminal(s)
                return .completed(code: exited.code, signal: exited.signal)
            case .exit(let code, let signal):
                s.endedByItself = true
                return .completed(code: code, signal: signal)
            case .guest(.status(let status)) where takeLateAnswer(s.id, status):
                continue
            case .guest(let message):
                return .failed("The guest sent \(message.typeName) while the agent was running.")
            case .vmStopped:
                // The gateway's death stops the VM; the stop may come before its own event.
                if gatewayEnded(s) { return .interrupted(.gatewayStopped, exit: nil) }
                s.endedByItself = true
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
            case .timeLimitReached:
                s.pausedAtLimit = pauseReason(s.id)
                return await stopAgent(s, .timeLimit)
            case .modelCallLimitReached:
                return await stopAgent(s, .modelCallLimit)
            case .modelGatewayCeilingReached(let of):
                // Another ceiling than that of the run can be raised while a person is there.
                guard of == RunModelGateway.ofRun || s.isTask else {
                    note(s, RunModelGateway.refused(of))
                    continue
                }
                s.ceilingReached = of
                return await stopAgent(s, .modelGatewayCeiling)
            case .readyTimeout, .graceOver:
                continue
            }
        }
        return .failed("The run's events ended.")
    }

    /// `signal TERM`, then up to the grace for the agent to exit.
    private func stopAgent(_ s: RunSession, _ cause: RunInterruption) async -> RunFinish {
        stoppingRuns.insert(s.id)
        // A Stop resumes the VM first, so the agent gets its signal. A VM
        // that stays on standby is not tried again at the run's end.
        if await !endStandby(s, cause: .stop) { s.standbyWakeFailed = true }
        try? await s.vm?.channels.send(.signal(.term))
        setTimer(s, .graceOver, after: parts.timings.stopGrace)
        while let event = await nextEvent(s) {
            switch event {
            case .guest(.agentExited(let exited)):
                // What a task's program said before it ended is part of its result.
                if s.isHeadless { await drainTerminal(s) }
                return .interrupted(cause, exit: (exited.code, exited.signal))
            case .exit(let code, let signal):
                return .interrupted(cause, exit: (code, signal))
            case .graceOver, .vmStopped, .relayFailed, .flood:
                return .interrupted(cause, exit: nil)
            case .guest, .clientClosed, .stopRequested, .readyTimeout, .gatewayStopped,
                .timeLimitReached, .modelCallLimitReached,
                .modelGatewayCeilingReached:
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
        settleFailedContinue(s)
        // Decided before the VM stops, so a crash from here on keeps the disk too.
        var comesBack = await endsForRestart(s, result)
        // The agent's own exit, kept even when a later step turns the end into a failure.
        var seenExit: (code: Int, signal: Int)?
        switch result {
        case .completed(let code, let signal): seenExit = (code, signal)
        case .interrupted(_, let exit): seenExit = exit
        case .failed: break
        }
        // What ended the run, when the end itself does not say it. A step below can turn the end
        // into a failure, and the limit is still what ended the run.
        var cause: RunEndReason?
        switch result {
        case .interrupted(.timeLimit, _): cause = .timeLimit
        case .interrupted(.modelCallLimit, _): cause = .modelCallLimit
        case .interrupted(.modelGatewayCeiling, _): cause = .modelGatewayCeiling
        default: break
        }
        let reachedLimit = cause != nil
        // The time limit counts while the VM is paused, so it can be what ends a waiting task.
        let pausedAtLimit = cause == .timeLimit ? s.pausedAtLimit : nil
        s.phase = .ending
        s.timeLimit?.end()
        // Nothing is signed after the run's end has begun.
        await sshAgents.removeValue(forKey: s.id)?.end()
        pausedRuns.remove(s.id)
        // The coordinator forgets the VM's pause; the manager's next snapshot no
        // longer holds it either.
        if let vm = s.vm?.id { pausedVMs.remove(vm) }
        stoppingRuns.remove(s.id)
        s.timer?.cancel()
        s.pump?.cancel()
        s.terminal?.relay.close()
        closeShells(s.id)
        // Every end, a failed start too, closes the forwarded ports.
        await closePortRelay(s.id)
        // The history stops with the run, before the VM does.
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
        // repeat, and a workspace that was moved out is never deleted.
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
        // The change set follows the checkpoint once the VM has stopped. Its notes come
        // before the report is made below.
        if s.reachedRunning, s.outputFolder != nil, let checkpoints = parts.checkpoints {
            for text in await checkpoints.makeChangeSet(run: s.id) { note(s, text) }
        }
        // A Direct mount run lists what changed since the start snapshot.
        if isDirect, s.request.directRoots == nil, s.reachedRunning, !vmMayRun,
            let checkpoints = parts.checkpoints, let root = s.projectShare?.rootURL
        {
            for text in await checkpoints.directEnd(run: s.id, projectRoot: root) {
                note(s, text)
            }
        }
        // A run of several roots lists the paths its live record saw. The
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
        if comesBack, workLeftInVM {
            // A new VM would take the disk and drop the folder with the work in it.
            comesBack = false
            await giveUpKept(s.id, Self.workNotSaved, keepsDisk: false)
        }
        if comesBack, vmMayRun, !shutdownRuns.contains(s.id) {
            comesBack = false
            await giveUpKept(s.id, "its VM could not be stopped")
        }
        if let vm = s.vm, !vmMayRun, !workLeftInVM {
            // A disk of an earlier run holds the only copy of the newest conversation until
            // the agent runs, so a failed start leaves it. A fresh disk of a start that never got
            // there holds nothing.
            let holdsWork = s.tookDisk || s.reachedRunning
            let failedStart = s.tookDisk && !s.reachedRunning && !personEnded.contains(s.id)
            if comesBack ? holdsWork : failedStart {
                keptVMs[s.id] = vm.id
                if !comesBack { try? await parts.records.setDiskKept(s.id, true) }
                if comesBack, s.diskUnsynced { note(s, Self.diskUnsyncedNote) }
                await releaseOldDisk(s)
                try? await parts.workspaces.discardVolumes(vm: vm.id)
            } else {
                try? await parts.workspaces.discardVMFolder(vm.id)
            }
        } else if let vm = s.vm, !vmMayRun, !s.config.volumes.isEmpty {
            // The kept folder does not keep the clones of the further folders.
            try? await parts.workspaces.discardVolumes(vm: vm.id)
        }
        // A Direct mount run that ran keeps its run folder (the recording, and the
        // start snapshot and run-end list). Its project was never in the VM's folder.
        if isDirect { releaseProtectedRoot(s.id) }
        if s.outputFolder == nil, !(isDirect && s.reachedRunning) {
            // The recorder's task may still be about to create `terminal.cast`. The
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

        // The result goes with the move below, in one transaction.
        var task: RunTaskEnd?
        if s.isTask {
            if case .interrupted(.stopped, _) = result, s.stoppedByDaemon { cause = .daemonStopped }
            task = RunTaskEnd(
                result: await HeadlessResult.make(
                    s.headlessOutput, s.launch.headless, result, seenExit, cause: cause),
                inTimeline: s.isHeadless && s.reachedRunning)
        }
        if cause == .modelCallLimit, let calls = s.config.maxModelCalls {
            await parts.records.recordModelCallLimit(s.id, calls: calls)
            note(s, "The run ended because " + RunModelCalls.reason(calls) + ".")
        }
        if cause == .modelGatewayCeiling {
            await parts.records.recordModelGatewayCeiling(s.id, of: s.ceilingReached)
            note(s, "The run ended because " + RunModelGateway.reason(s.ceilingReached) + ".")
        }
        if cause == .timeLimit, let minutes = s.maxMinutes {
            await parts.records.recordTimeLimit(s.id, minutes: minutes)
            note(s, "The run ended because " + RunTimeLimit.reason(minutes) + ".")
            if let paused = pausedAtLimit {
                note(s, "It was paused at that time: \(paused.words).")
            }
        }

        let ended = parts.now()
        let state: RunState
        var failure: String?
        // Nil for a run that ended by itself, also when it failed.
        var actor: EventActor? = reachedLimit ? .macSystem : nil
        switch result {
        case .completed: state = .completed
        case .interrupted(let how, _):
            state = .interrupted
            actor = how == .stopped ? s.stopActor ?? .macSystem : .macSystem
            if how == .gatewayStopped {
                // The run ends as a Stop does, with the reason kept.
                failure = RunGateway.stoppedMessage
                note(s, Self.gatewayStoppedNote)
            }
        case .failed(let reason, _):
            state = .failed
            failure = reason
        }
        await recordEnd(
            s.id,
            UnwrittenRunEnd(
                state: state, endedAt: ended,
                exitCode: seenExit.map { Self.exitCode($0.code, $0.signal) },
                failureReason: failure, task: task, actor: actor,
                reason: HeadlessResult.reason(
                    result, limit: cause, stoppedBy: s.stoppedByDaemon ? nil : actor)))

        // The last lines of the run say where it goes on, or why it does not.
        let next =
            comesBack && (s.endedByItself || s.retryReason != nil)
            ? await planComeback(s.id, failure: s.retryReason) : nil
        if failedContinues.contains(s.id), next == nil { note(s, Self.failedContinueNote) }
        let end = Self.end(of: result)
        let seconds = s.runningSince.map { Int(max(ended - $0, 0) / 1_000_000) } ?? 0
        s.phase = .ended
        s.end = end
        if case .failed(let reason, let code) = result {
            resolveStart(s, .failure(AviaryError(code, message: reason)))
        }
        resolveStart(s, .failure(AviaryError(.internal, message: "The run ended while starting.")))
        // The last Sift sums, whatever the write gap.
        await finishSiftSums(s)
        sessions[s.id] = nil
        shutdownRuns.remove(s.id)
        personEnded.remove(s.id)
        // The start may not have come back from its failure yet; the next try must not read this
        // ended run as the live one of the chain.
        for (root, run) in chainStarts where run == s.id { releaseChain(root, run) }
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
        // Once the state has moved, a run that kept its work is cleaned up when its
        // Changes are final, and measured. A run being deleted is neither. The
        // finish does not wait for it.
        // Every ended run releases its hold on a base version,
        // so base retention follows every end; the Changes clean-up only a run with its work.
        startCleanups([s.id], keptWork: s.outputFolder != nil)
        if let next { scheduleComeback(s.id, next) }
    }

    /// Starts the end-of-run clean-up of `ids`, one after the other, in a tracked task. The task checks for a cancel before each run. Nothing starts after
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
    /// close. No clean-up starts after this call.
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
        // The kind of the failure reaches the client (`capacity` is exit 69).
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

    /// The sentence added to a `capacity`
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

    /// The start waits for memory that other runs hold. The client hears it as
    /// progress, with the runs that hold memory while nobody is attached.
    private func waitingForMemory(_ id: RunID) {
        guard let s = sessions[id] else { return }
        s.progress(
            RunProgress(runId: id.rawValue, text: Self.memoryWaitText(unattachedRuns(except: id))))
    }

    /// The progress line of a start that waits for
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

    /// A run the agent's signal ended: the
    /// client 128 plus the signal number, and the run records the same number.
    static func exitCode(_ code: Int, _ signal: Int) -> Int {
        signal > 0 ? 128 + signal : code
    }

    // MARK: The Mac's copy

    /// Starts the watcher of the Mac's project folder and further folders, once their baseline
    /// copies exist. It runs through standby too: the Mac's folders can change while the VM
    /// is paused, and the notice is then ready when the person comes back. A watcher that
    /// can't start costs the run only the notice.
    private func startMacCopyWatch(_ s: RunSession, vm: VMID, volumes: [RunVolume]) {
        guard let watching = parts.macCopy else { return }
        var folders = parts.workspaces.macCopyFolders(
            run: s.id, vm: vm, projectPath: s.project.path, volumes: volumes)
        guard !folders.isEmpty else { return }
        // The watcher writes into a workspace only when the run syncs.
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
                await records.recordMacCopyChange(id, notice)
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

    /// Opens the listeners of the run's forwarded ports, with their states written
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
                await records.recordPortForwardState(id, state)
            }
        }
        let relay = PortRelay(
            runId: id.rawValue, entries: s.config.ports, guestProtocol: guestProtocols[id],
            opener: channels, emit: { continuation.yield($0) })
        portRelays[id] = relay
        portStates[id] = continuation
        await relay.open()
        // The run may have ended while `open()` ran with the actor free.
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

    /// True when nobody ended the run: the agent exited or the VM stopped by
    /// itself, with no Stop begun and the gateway alive. The daemon's own stop does not count
    /// against it.
    func nobodyEnded(_ s: RunSession) -> Bool {
        s.endedByItself && !gatewayEnded(s)
            && (!stoppingRuns.contains(s.id) || shutdownRuns.contains(s.id))
    }

    private func gatewayStopped(_ id: RunID, _ message: String) {
        guard let s = sessions[id] else { return }
        s.gatewayStopped = s.gatewayStopped ?? message
        deliver(id, .gatewayStopped(message))
    }

    /// The alert blocked the request; the run goes on with a note.
    private func gatewayAlert(_ id: RunID, _ text: String) {
        guard let s = sessions[id] else { return }
        note(s, text)
    }

    /// A notice of the run's gateway goes to the run's trace, as a
    /// `system` event of the daemon.
    private func gatewayNotice(_ id: RunID, _ notice: RunHostNotice) async {
        guard sessions[id] != nil else { return }
        await parts.records.recordHostNotice(id, notice)
    }

    /// Adds an allow rule to a live run's gateway. A run that is not live is
    /// refused with `invalidState`.
    public func push(allowRule rule: GatewayRule, run id: RunID) async throws(AviaryError) {
        guard let s = sessions[id], s.phase < .ending else {
            throw AviaryError(
                .invalidState,
                message: "The run \(id.rawValue) is not live, so the rule cannot be added to it.")
        }
        try await parts.gateways.push(allowRule: rule, run: id)
    }

    /// Takes a rule added during a live run out of its gateway. A run that is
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
                // Container frames go to their own bounded buffer, never to
                // the inbox, so a log flood cannot end the run.
                if containers.receive(message, at: Date().epochMicroseconds) { continue }
                // A context answer goes to the call that waits for it, never
                // to the run's events.
                switch message {
                case .contextListed, .contextData:
                    self.contextAnswer(id, message)
                    continue
                // A mode report is never one of the run's events, so
                // no wait of the run reads it as an unexpected message.
                case .permissionMode(let mode):
                    await self.permissionModeReported(id, mode)
                    continue
                // The agent's access request is answered on its own, never as an event.
                case .accessRequest(let request):
                    self.accessRequested(id, request, channels: channels)
                    continue
                // A request of the agent socket goes to the run's relay.
                case .sshAgentRequest(let request):
                    self.sshAgentRequested(id, request, channels: channels)
                    continue
                // Sift's sums are display data, never one of the run's events.
                case .siftReport(let report):
                    self.siftReported(id, report)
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

    /// What v1 refuses. The CLI refuses these first; the daemon does not trust it.
    private static func refuseUnsupported(_ request: StartRunRequest) throws(AviaryError) {
        if let user = request.guestUser, !user.isAgent {
            throw notInThisVersion("guest user \(user.name)")
        }
        if request.changeApply == .automatic {
            throw notInThisVersion("automatic apply")
        }
    }

    private static func refuseUnsupported(_ config: FrozenRunConfig) throws(AviaryError) {
        // A Direct mount run has no further folders: they are copies, and a Direct
        // mount shares only the project. The plainest reading.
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

    // MARK: Direct mount

    /// The paths of a Direct mount run that the guest binds read-only, when they exist: the files that run with no command from the person.
    public static let directProtectedPaths = [
        ".git/hooks", ".git/config", ".gitmodules", ".gitattributes",
        ".claude", ".codex", ".cursor", ".factory", ".mcp.json", ".vscode", ".idea", ".zed",
        ".husky", ".pre-commit-config.yaml", "lefthook.yml", ".lefthook.yml", ".envrc",
    ]

    /// Said when the guest is older than Direct mount (guest protocol 11).
    static let noContainersOffMessage =
        "The policy turns containers off, and this run's image is older than that switch. "
        + "Rebuild the image (aviary image build)."

    /// The refusal for a run with containers off whose guest is older than protocol 14, or nil.
    static func containersOffGate(on: Bool, guestProtocol: Int) -> AviaryError? {
        guard !on, guestProtocol < GuestProtocol.firstContainersOffProtocol else { return nil }
        return AviaryError(.invalidState, message: noContainersOffMessage)
    }

    static let noDirectMountMessage =
        "This run's image is older than Direct mount. Rebuild the image (aviary image build), "
        + "or use --fs isolated."

    private static func directKey(_ s: RunSession) -> String { "\(s.project.id)" }

    /// Refuses a second Direct mount run of the same project while one is active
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
    /// `ProtectedRoots` so no delete of Aviary reaches it, and the secret list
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
            // The person hears the count at the start, not only at the end.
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
        Self.overlapConflict(path, held: heldRoots(except: id))
    }

    /// The roots that runs other than `id` hold, and which of them are the Desktop run's.
    private func heldRoots(except id: RunID?) -> [HeldRoot] {
        var held: [HeldRoot] = []
        for (run, root) in protectedRoots where run != id {
            held.append(HeldRoot(run: run, path: root, desktop: sessions[run]?.isDesktop == true))
        }
        for (run, roots) in protectedMultiRoots where run != id {
            for root in roots {
                held.append(
                    HeldRoot(run: run, path: root, desktop: sessions[run]?.isDesktop == true))
            }
        }
        return held
    }

    private struct HeldRoot: Sendable {
        let run: RunID
        let path: String
        let desktop: Bool
    }

    private static func overlapConflict(_ path: String, held: [HeldRoot]) -> AviaryError? {
        guard let hit = held.first(where: { DirectRootRules.overlaps(path, $0.path) }) else {
            return nil
        }
        if hit.desktop {
            return AviaryError(
                .conflict,
                message: "\(path) overlaps \(hit.path), which the Desktop run (Claude Desktop, "
                    + "\(hit.run.rawValue)) shares. Stop it with `aviary stop \(hit.run.rawValue)`, "
                    + "or take the folder out of the Desktop run in Settings, then try again.")
        }
        return AviaryError(
            .conflict,
            message: "\(path) overlaps \(hit.path), which another Direct mount run "
                + "holds. Use --fs isolated or wait.")
    }

    /// Opens and checks the project off the actor. A run that was told to end while it was
    /// checked ends as one stopped, whatever the check said; the share then closes with it.
    private func openedProject(_ s: RunSession) async throws -> any RunProjectShare {
        let workspaces = parts.workspaces
        let path = s.project.path
        do {
            s.projectShare = try await FolderCheck.run { () throws(AviaryError) in
                try workspaces.openProject(path: path)
            }
        } catch {
            try check(s)
            throw error
        }
        try check(s)
        guard let share = s.projectShare else { throw RunAborted() }
        return share
    }

    private func checkFurtherFolders(
        _ s: RunSession, project: any RunProjectShare
    ) async throws {
        let workspaces = parts.workspaces
        let volumes = s.config.volumes
        let mountPath = s.project.path
        do {
            try await FolderCheck.run { () throws(AviaryError) in
                try workspaces.checkVolumes(volumes, project: project, mountPath: mountPath)
            }
        } catch {
            try check(s)
            throw error
        }
    }

    /// Opens the roots of a run of several folders, refuses any that overlaps a root
    /// another run holds, and puts them on `ProtectedRoots`, as `directMountRoot` does for one.
    private func openDirectRoots(
        _ s: RunSession, _ paths: [String]
    ) async throws -> any RunDirectRootsShare {
        let share: any RunDirectRootsShare
        if s.isDesktop, let opened = desktopPreopened {
            // The Desktop run opened each root once already (`startDesktopRun`).
            desktopPreopened = nil
            share = opened
        } else {
            let workspaces = parts.workspaces
            do {
                share = try await FolderCheck.run { () throws(AviaryError) in
                    try workspaces.openDirectRoots(paths: paths)
                }
            } catch {
                try check(s)
                throw error
            }
        }
        s.directRootsShare = share
        try check(s)
        // No wait from here to the protection, so two runs can not both pass.
        let urls = share.urls
        for url in urls {
            if let conflict = overlapConflict(url.path, except: s.id) { throw conflict }
        }
        if protectedMultiRoots[s.id] == nil {
            for url in urls { ProtectedRoots.shared.protect(url.path) }
            protectedMultiRoots[s.id] = urls.map(\.path)
        }
        // The folders the person chose "Always" for start writable.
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
    /// the relative part is taken against the resolved project root `mount`, so a root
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
            // The arguments of the user are not stored until the
            // redaction rules exist. The program of the agent's definition is.
            argv: Array(s.launch.argv.prefix(1)),
            profile: config.profile, filesystemMode: config.filesystemMode,
            guestUser: config.guestUser, guestUid: config.guestUser.isAgent ? 1000 : nil,
            guestPrivileged: config.guestUser.isRoot, networkMode: config.networkMode,
            changeApply: config.changeApply, effectiveConfig: config.effectiveConfig,
            configOrigins: config.configOrigins, configHash: config.configHash)
        // A Direct mount run has no change set. The run-end list adds the file
        // count, or sets `none`.
        if config.filesystemMode == .direct { run.changeStatus = .direct }
        // The Desktop run ignores `run.keepRunning` and `run.restart`.
        if !s.isDesktop {
            // A run that continues a kept one gets the mark when the old run loses it.
            run.keepRunning = config.keepRunning && s.kept == nil && !s.isTask
            run.restartRule = config.restartRule
            run.stats = RunStartFacts(s).stats
        }
        return run
    }

    // MARK: The guest's messages

    static let passedVariables: Set<String> = ["TERM", "COLORTERM", "LANG"]

    /// Only the variables pass from the client: `TERM`, `COLORTERM`, `LANG`
    /// and `LC_*`. The configuration's variables and the agent definition's come after them.
    /// The values this run's `configureRun` is made from.
    private func startPlan(_ s: RunSession, _ workspace: RunWorkspaceOutcome?) -> RunStartPlan {
        var choices = Self.startChoices(s)
        choices.guestProtocol = guestProtocols[s.id]
        choices.keepsState = keepsState(s)
        choices.vmLocalFolders = workspace?.vmLocalFolders ?? []
        choices.volumes = (workspace?.volumes ?? []).map {
            RunStartPlan.Mount(subpath: $0.subpath, mountPath: $0.mountPath)
        }
        choices.directRoots = (directRootMounts[s.id] ?? []).map {
            RunStartPlan.Mount(subpath: $0.subpath, mountPath: $0.mountPath, writable: $0.writable)
        }
        if s.config.filesystemMode == .direct {
            choices.allowedPaths = parts.allowedPaths(s.project.id)
        }
        // Set in `prepareSSH`, only for a guest that has the gate.
        choices.sshAuthorizedKey = sshKeys[s.id]
        choices.hasSSHAgent = sshAgents[s.id] != nil
        return RunStartPlan(
            definition: s.launch, config: RunStartPlan.Config(s.config), choices: choices)
    }

    /// What of the choices the session alone holds.
    static func startChoices(_ s: RunSession) -> RunStartPlan.Choices {
        var choices = RunStartPlan.Choices()
        choices.runId = s.id.rawValue
        choices.caCertificate = s.caCertificate
        choices.taskRoot = (s.taskRoot ?? s.id).rawValue
        choices.projectPath = s.project.path
        choices.workingFolder = s.workingFolder
        choices.requestEnvironment = s.request.environment
        choices.term = s.request.term
        choices.requestArguments = s.request.arguments
        choices.prompt = s.request.prompt?.text
        choices.isDesktop = s.isDesktop
        choices.isHeadless = s.isHeadless
        choices.ownImage = RunMemoryCopy.isOwnImage(s.image?.id)
        choices.resumeArguments = s.resumeArgs
        choices.mcpArguments = s.mcpArgs
        choices.mcpFile = s.mcpFile.map(RunStartPlan.File.init)
        choices.mcpKept = s.mcpKept
        choices.mcpAllow = s.mcpAllow
        choices.hookSetSettings = s.hookSetSettings
        choices.pins = s.managedPins
        choices.gatewayEnvironment = s.gatewayEnvironment
        choices.signInArguments = s.signInStart.launchArgs
        choices.signInFiles = s.signInStart.homeFiles.map(RunStartPlan.File.init)
        choices.notebook = s.memoryNotebook?.text
        choices.notebookIsCut = s.memoryNotebook?.cut ?? false
        return choices
    }

    private func configureRun(_ s: RunSession, _ workspace: RunWorkspaceOutcome) -> ConfigureRun {
        // A run that was queued for its image gets the note of the memory copy now.
        if (guestProtocols[s.id] ?? 0) >= GuestProtocol.firstPermissionModeProtocol,
            let text = s.managedReportNote
        {
            s.managedReportNote = nil
            restoreNote(s, text)
        }
        let plan = startPlan(s, workspace)
        startPlanObserver?(plan)
        let result = RunStartPlan.make(
            definition: plan.launch, config: plan.config, choices: plan.choices)
        if !s.memoryCopyNoted, let text = result.memoryNote {
            s.memoryCopyNoted = true
            restoreNote(s, text)
        }
        return result.configure
    }

    // MARK: SSH agent socket

    /// Whether `configureRun` carries `sshAgent`: a guest of protocol 17, a policy that keeps
    /// `ssh` in the access kinds, a network mode that lets SSH pass and a usable agent.
    static func sendsSSHAgent(
        guestProtocol: Int?, kindAllowed: Bool, mode: NetworkMode, agentUsable: Bool
    ) -> Bool {
        (guestProtocol ?? 0) >= GuestProtocol.firstSSHAgentProtocol && kindAllowed
            && mode != .blocked && mode != .agentMcp && agentUsable
    }

    /// The log line of a run that would get the socket but finds no key.
    static let noSSHKeyMessage =
        "No SSH key can be used. Choose one in Settings, Keys, and start a new run to use Git "
        + "over SSH."

    /// Whether the Mac's agent lists a key. One that fails, or does not answer within
    /// `limit`, has none; the start never waits longer.
    static func agentListsAKey(_ agent: any SSHAgentClient, limit: Duration = .seconds(3)) async
        -> Bool
    {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let reply = try? await agent.exchange(
                    [SSHAgentWire.requestIdentities], limit: limit)
                return reply.flatMap(SSHAgentWire.parseIdentities)?.isEmpty == false
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    /// Makes the run's relay when the run gets the socket.
    private func startSSHRelay(_ s: RunSession) async {
        guard let agent = parts.sshAgent, !s.isDesktop,
            Self.sendsSSHAgent(
                guestProtocol: guestProtocols[s.id],
                kindAllowed: PolicyGate.allowsAccessKind(
                    .ssh, effective: s.config.effectiveConfig,
                    under: s.config.policy?.document),
                mode: s.config.networkMode, agentUsable: true)
        else { return }
        var hasKey = false
        if agent.isUsable { hasKey = await Self.agentListsAKey(agent) }
        guard hasKey else {
            // The log only: most runs need no SSH, and the guide tells the agent to use HTTPS.
            parts.log("Run \(s.id.rawValue): \(Self.noSSHKeyMessage)")
            return
        }
        let id = s.id
        let openSessions = parts.openSSHSessions
        let signed = parts.sshSigned
        let ask = parts.sshAsk
        let maySign = parts.sshMaySign
        let log = parts.log
        sshAgents[id] = RunSSHAgent(
            parts: SSHRelayParts(
                agent: agent, openSessions: { openSessions(id) }, ask: { await ask(id, $0) },
                maySign: { await maySign(id) },
                log: { log("Run \(id.rawValue): \($0)") }, sleep: parts.sleep,
                signed: { await signed(id, $0) }))
    }

    /// One request of the VM's agent socket. A run without a relay gets failure.
    private func sshAgentRequested(
        _ id: RunID, _ request: GuestSSHAgentRequest, channels: any RunGuestChannels
    ) {
        let relay = sshAgents[id]
        Task {
            let reply = await relay?.handle(request.message)
            try? await channels.send(
                .sshAgentReply(GuestSSHAgentReply(id: request.id, message: reply)))
        }
    }

    /// `containersOff` is sent when the run's `features.containers` is
    /// off, and only to a guest of protocol 14 or newer (an older guest refuses the key and
    /// keeps its Podman).
    static func sendsContainersOff(on: Bool, guestProtocol: Int?) -> Bool {
        !on && (guestProtocol ?? 0) >= GuestProtocol.firstContainersOffProtocol
    }

    // MARK: Direct mount of several folders

    /// The guest's entries for the verified roots, in order: `root<N>` and the Mac path.
    /// `writable` are the Desktop run's always-writable folders; each
    /// goes to the root it lies in.
    static func directRootMounts(_ roots: [URL], writable: [String] = []) -> [DirectRootMount] {
        let byRoot = DesktopRun.writable(for: roots.map(\.path), listed: writable)
        return roots.enumerated().map {
            DirectRootMount(
                subpath: ConfigureRun.directRootSubpath($0.offset), mountPath: $0.element.path,
                writable: byRoot[$0.offset].isEmpty ? nil : byRoot[$0.offset])
        }
    }

    /// Sets the roots the run's `configureRun` carries (called once the roots are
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

    /// The guide of the run (`RunStartPlan.guide`), from what the session alone holds.
    static func guide(
        _ s: RunSession, folders: [String] = [], guestProtocol: Int? = nil,
        hasSubagents: Bool = false, hasSSHKey: Bool = false
    ) -> String? {
        RunStartPlan(
            definition: s.launch, config: .init(s.config), choices: startChoices(s)
        ).guide(
            folders: folders, guestProtocol: guestProtocol, hasSubagents: hasSubagents,
            hasSSHKey: hasSSHKey)
    }

    static func guideFacts(
        _ s: RunSession, folders: [String] = [], guestProtocol: Int? = nil,
        hasSubagents: Bool = false, hasSSHKey: Bool = false
    ) -> AgentGuide.Facts {
        RunStartPlan(
            definition: s.launch, config: .init(s.config), choices: startChoices(s)
        ).guideFacts(
            folders: folders, guestProtocol: guestProtocol, hasSubagents: hasSubagents,
            hasSSHKey: hasSSHKey)
    }

    /// True when files changed on the Mac reach the run's workspace:
    /// `run.filesystem.syncFromMac` is on and the workspace is a copy.
    static func syncsFromMac(_ s: RunSession) -> Bool {
        s.config.syncFromMac && s.config.filesystemMode == .isolated
    }

    /// `systemFiles` reach a guest of protocol 6 or later only.
    private func sendsSystemFiles(_ s: RunSession) -> Bool {
        (guestProtocols[s.id] ?? 0) >= GuestProtocol.firstSystemFilesProtocol
    }

    private func startAgent(_ s: RunSession) -> StartAgent {
        StartAgent(
            columns: s.request.columns, rows: s.request.rows, term: s.request.term,
            stdin: AgentStream(rawValue: s.request.stdin.rawValue) ?? .tty,
            stdout: AgentStream(rawValue: s.request.stdout.rawValue) ?? .tty,
            stderr: AgentStream(rawValue: s.request.stderr.rawValue) ?? .tty)
    }
}

// MARK: Saved agent state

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

    /// The run note of a resume that starts a new conversation.
    static let freshResumeNote = "No earlier conversation was saved, so the agent starts a new one."

    /// How long after its start an agent that ends with code 1 counts as one that could not
    /// continue: 10 seconds, in microseconds.
    static let continueFailWindow: EpochMicroseconds = 10_000_000

    /// The session files the daemon can look for in the saved state: those of an agent that
    /// keeps the folder of its sessions, or a folder above it, between runs. Nil otherwise.
    static func keptSessions(_ launch: RunAgentLaunch) -> AgentSessionPattern? {
        guard let sessions = launch.sessions else { return nil }
        let kept = launch.persist.contains { entry in
            guard entry.hasPrefix("~/") else { return false }
            let kept = String(entry.dropFirst(2))
            return !kept.isEmpty && (sessions.root == kept || sessions.root.hasPrefix(kept + "/"))
        }
        return kept ? sessions : nil
    }

    static let failedContinueNote =
        "The agent could not continue its earlier conversation. Resume this run to start a new one."

    /// The fallback: a run that continued a state the daemon cannot look into, and whose
    /// agent ended with code 1 within `continueFailWindow` of its start, is marked so that a
    /// resume of it starts the agent fresh (`settleFailedContinue`). A run VM starts one agent
    /// per boot, so the fresh start is the next resume, not a second start in this VM. A fresh
    /// run is never marked.
    fileprivate func couldNotContinue(_ s: RunSession, _ finish: RunFinish) -> Bool {
        guard uncheckedContinues.remove(s.id) != nil,
            case .completed(let code, let signal) = finish, code == 1, signal <= 0,
            let since = s.runningSince
        else { return false }
        return parts.now() - since < Self.continueFailWindow
    }

    /// Marks the run once its state was saved. A run from a kept disk whose saved state
    /// holds a conversation ended for another reason, so it is not started fresh.
    private func settleFailedContinue(_ s: RunSession) {
        guard s.failedContinue else { return }
        if s.kept != nil, let sessions = Self.keptSessions(s.launch),
            let states = parts.workspaces.agentStates,
            states.holdsConversation(
                projectID: s.project.id, agentID: s.request.agentId, sessions: sessions)
        {
            s.failedContinue = false
            return
        }
        failedContinues.insert(s.id)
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

    /// What is asked before a run resumes another: the checked arguments and the old run,
    /// the first run of its chain of resumes and the id the new run takes.
    struct ResumePlan {
        var source: Run
        var arguments: [String]
        var chainRoot: RunID
        var newRun: RunID
        /// The saved state holds no conversation, so the agent
        /// starts a new one and the run gets `freshResumeNote`.
        var fresh = false
        /// The arguments continue a saved state the daemon cannot look into.
        var unchecked = false
        /// The disk of the chain to boot from, and what an ordinary resume would do when
        /// the VM refuses it.
        var disk: KeptDisk?
        var fallback: ResumeAnswer?
        /// The ended runs of the chain that are still marked to come back.
        var marked: [RunID] = []
    }

    /// What `resumeCheck` found: a run of the chain is live, or the resume goes on.
    enum ResumeStep {
        case live(RunID)
        case plan(ResumePlan)
    }

    /// Checks `request.resumeOf` and builds the arguments. Nil when the request
    /// does not resume; `.live` when a run of the same chain of resumes is live or being
    /// started. Otherwise the resume goes on from the
    /// chain's newest ended run (`resumeTarget`) and the chain is reserved for it. Refuses with
    /// `notFound` for text that is not a run id and for a run that does not exist, `conflict`
    /// for a run of another project or agent, and `invalidState` for a run whose changes were
    /// carried already or whose undecided changes can't be carried, or that has no agent
    /// state to resume from.
    fileprivate func resumeCheck(
        _ request: StartRunRequest, project: ProjectRecord, launch: RunAgentLaunch,
        config: FrozenRunConfig, kept: KeptStart? = nil
    ) async throws(AviaryError) -> ResumeStep? {
        guard let text = request.resumeOf else { return nil }
        guard let id = RunID(rawValue: text) else {
            throw AviaryError(.notFound, message: "\"resumeOf\" is not a run id.")
        }
        guard var source = try await parts.records.storedRun(id) else {
            if sessions[id] != nil { return .live(id) }
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        guard source.projectId == project.id, source.agentId == request.agentId else {
            throw AviaryError(
                .conflict,
                message: "The run \(id.rawValue) belongs to another project or agent.")
        }
        var chain = try await chainRuns(of: source)
        // A run that is over must not read as the live one because its end was not stored.
        let held = chain.runs.map(\.id).filter { unwrittenEnds[$0] != nil }
        for run in held { try await settleEnd(run) }
        if !held.isEmpty {
            // The rows read before say Running still.
            source = try await parts.records.storedRun(id) ?? source
            chain = try await chainRuns(of: source)
        }
        if let live = liveRun(of: chain) { return .live(live) }
        let target = Self.resumeTarget(chain.runs, requested: source)
        let ordinary = try await resumeAnswer(target, request: request, launch: launch)
        var answer = ordinary
        var fallback: ResumeAnswer?
        var disk = kept?.disk
        if kept == nil {
            disk = await leftDisk(chain.runs, from: target, request: request, config: config)
        }
        if disk != nil {
            answer = try await resumeAnswer(
                target, request: request, launch: launch, onDisk: true)
            fallback = ordinary
            if kept == nil, case .refused = answer {
                answer = ordinary
                disk = nil
            }
        }
        let marked = chain.runs.filter(\.keepRunning).map(\.id)
        // Checked again after the last wait, then reserved with no wait between: two resumes
        // of one chain never both pass.
        if let live = liveRun(of: chain) { return .live(live) }
        var plan: ResumePlan
        switch answer {
        case .refused(let why): throw Self.resumeRefused(id, why)
        case .live(let live): return .live(live)
        case .resumes(let arguments):
            plan = reserve(chain.root, target, arguments, as: kept?.newRun)
        case .fresh:
            plan = reserve(chain.root, target, [], as: kept?.newRun)
            plan.fresh = true
        case .continuesUnchecked(let arguments):
            plan = reserve(chain.root, target, arguments, as: kept?.newRun)
            plan.unchecked = true
        }
        plan.disk = disk
        plan.fallback = fallback
        plan.marked = marked
        return .plan(plan)
    }

    /// The network mode a resume by hand keeps, or nil when the files' own holds. A mode the request
    /// names is the person's choice of this moment.
    private func resumeNetwork(
        _ request: StartRunRequest, config: FrozenRunConfig
    ) async throws(AviaryError) -> NetworkMode? {
        guard request.networkMode == nil, let text = request.resumeOf,
            let id = RunID(rawValue: text),
            let asked = try await parts.records.storedRun(id)
        else { return nil }
        let run = Self.resumeTarget(try await chainRuns(of: asked).runs, requested: asked)
        let last = try await parts.lastNetworkMode(run.id) ?? run.networkMode
        let mode = KeptRunLimits.resumeMode(settings: config.networkMode, last: last, of: run)
        return mode == config.networkMode ? nil : mode
    }

    /// Reserves the chain `root` for a new run that resumes `source` with `arguments`. `id` is
    /// the new run's when it was promised already.
    private func reserve(
        _ root: RunID, _ source: Run, _ arguments: [String], as id: RunID?
    ) -> ResumePlan {
        let newRun = id ?? parts.newRunID()
        chainStarts[root] = newRun
        return ResumePlan(source: source, arguments: arguments, chainRoot: root, newRun: newRun)
    }

    /// Ends the reservation of `root` if `newRun` still holds it.
    private func releaseChain(_ root: RunID, _ newRun: RunID) {
        if chainStarts[root] == newRun { chainStarts[root] = nil }
    }

    /// The stored runs of `source`'s chain of resumes and its first run. Runs of another
    /// project or agent are left out. Bounded, so a broken `resumeOf` loop ends.
    func chainRuns(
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

    /// The run a resume of `requested` goes on from: the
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

    /// What a resume of `source` would meet now, without starting anything: the
    /// checked arguments, or why it is refused. The checks after the run was found and matched
    /// `request`'s project and agent; `resumeCheck` and `resumeRefusals` share it. `.live` is
    /// the answer of a chain with a live run.
    enum ResumeAnswer: Equatable {
        case resumes([String])
        /// The agent starts a new conversation.
        case fresh
        /// The continue arguments, for a saved state the daemon cannot look into.
        case continuesUnchecked([String])
        case refused(String)
        case live(RunID)
    }

    /// `onDisk`: the VM boots from the run's own kept disk, so the conversation is there
    /// and no saved state is needed.
    fileprivate func resumeAnswer(
        _ source: Run, request: StartRunRequest, launch: RunAgentLaunch, onDisk: Bool = false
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
        if onDisk { return diskAnswer(source, launch: launch) }
        guard keepsState(request: request, launch: launch) else {
            return .refused("this run keeps no agent state")
        }
        // Without a saved state the agent would find no conversation to resume.
        guard let states = parts.workspaces.agentStates,
            states.hasState(projectID: source.projectId, agentID: request.agentId)
        else {
            return .refused("no agent state of this project is saved")
        }
        // Resume or continue only a state that holds a
        // conversation; otherwise the agent would stop at once with code 1.
        let sessions = Self.keptSessions(launch)
        if let sessions,
            !states.holdsConversation(
                projectID: source.projectId, agentID: request.agentId, sessions: sessions)
        {
            return .fresh
        }
        // The fallback: a continue of an uninspected state that ended at once, started fresh
        // once. The fresh run continues nothing, so it never comes here again.
        if failedContinues.contains(source.id) { return .fresh }
        if let stored = source.agentSessionId, let template = launch.resumeArgs,
            let arguments = AgentSessionId.substitute(template, sessionId: stored)
        {
            return .resumes(arguments)
        }
        if let arguments = launch.continueArgs {
            // `continue` opens the newest conversation of the stored state, which is
            // this run's only when no later run of the project and agent could have saved
            // its own. Otherwise refuse rather than open another run's conversation.
            if try await parts.records.hasNewerRun(than: source) {
                return .refused(
                    "it has no stored agent session and a later run of this project may have "
                        + "changed the saved state. Resume the newest run instead")
            }
            return sessions != nil ? .resumes(arguments) : .continuesUnchecked(arguments)
        }
        return .refused("it has no stored agent session")
    }

    /// The arguments that go on from a kept disk: the newest conversation of the disk is
    /// the run's own. A daemon that stopped the run itself saved its state first (the agent's
    /// exit is recorded), so an empty saved state then means an empty disk.
    private func diskAnswer(_ source: Run, launch: RunAgentLaunch) -> ResumeAnswer {
        if failedContinues.contains(source.id) { return .fresh }
        if source.exitCode != nil, let sessions = Self.keptSessions(launch),
            let states = parts.workspaces.agentStates,
            states.hasState(projectID: source.projectId, agentID: source.agentId),
            !states.holdsConversation(
                projectID: source.projectId, agentID: source.agentId, sessions: sessions)
        {
            return .fresh
        }
        if let arguments = launch.continueArgs { return .continuesUnchecked(arguments) }
        if let stored = source.agentSessionId, let template = launch.resumeArgs,
            let arguments = AgentSessionId.substitute(template, sessionId: stored)
        {
            return .resumes(arguments)
        }
        return .refused("it has no stored agent session")
    }

    /// Starts the VM, from the kept disk when the run has one. A VM that refuses the disk
    /// is started once more from the image of today, as an ordinary resume would, with a note.
    /// The refused disk stays for its 24 hours.
    fileprivate func startVM(
        _ s: RunSession, _ start: RunVMStart
    ) async throws(AviaryError) -> RunVMHandle {
        guard let disk = s.disk else { return try await parts.vms.start(start) }
        // Read first: the start deletes the folder the disk comes from, with the base in it.
        let states = parts.workspaces.agentStates
        let base = try? await StateIO.run { states?.keptBase(vm: disk.vm.rawValue) }
        var first = start
        first.takeOver = disk
        do {
            let vm = try await parts.vms.start(first)
            s.tookDisk = true
            await keepBase(s, base ?? nil, vm: vm.id)
            return vm
        } catch  where error.code == .invalidState && s.abort == nil {
            uncheckedContinues.remove(s.id)
            switch s.diskFallback {
            case .resumes(let arguments)?: s.resumeArgs = arguments
            case .fresh?: s.resumeArgs = []
            case .continuesUnchecked(let arguments)?:
                s.resumeArgs = arguments
                uncheckedContinues.insert(s.id)
            case .refused(let why)?:
                throw AviaryError(.invalidState, message: "\(error.message) Also, \(why).")
            case .live?, nil: throw error
            }
            restoreNote(s, "\(error.message) \(Self.diskRefused)")
            try await chooseAgain(s)
            guard let image = s.image else { throw error }
            try await parts.records.setImage(s.id, image: image)
            var second = start
            second.image = image
            return try await parts.vms.start(second)
        }
    }

    /// Adds a note to a run that may have ended, and to the daemon's log.
    func keptNote(_ id: RunID, _ text: String) {
        if reports[id] != nil {
            Self.append(text, to: &reports[id]!.notes)
        } else {
            Self.append(text, to: &stateNotes[id, default: []])
        }
        parts.log("Run \(id.rawValue): \(text)")
    }

    /// The message a resume of each ended run of `runs` would be refused with now, as
    /// `resumeCheck` would throw it, keyed by run id. Runs that have not ended,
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
            // Play on a chain with a live run attaches to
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
                    target, request: request, launch: launch,
                    onDisk: await leftDisk(
                        chain.runs, from: target, request: request, config: nil) != nil)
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
        // The kept disk is newer than the saved state.
        guard !s.tookDisk, keepsState(s), let store = parts.workspaces.agentStates else {
            return nil
        }
        let memoryPaths = Self.memoryPaths(s)
        let load: AgentStateLoad
        let projectID = s.project.id
        let agentID = s.request.agentId
        let persist = s.launch.persist
        do {
            // The file is read and checked off this actor.
            load = try await StateIO.run {
                LoadBox(
                    try store.load(
                        projectID: projectID, agentID: agentID, persist: persist,
                        memoryPaths: memoryPaths))
            }.load
        } catch {
            // A stored state that cannot be read now counts as a restore that
            // did not end well, so the save does not replace a file that may still be good.
            failedRestores.insert(s.id)
            restoreNote(s, Self.restoreWarning(Self.text(of: error)))
            return nil
        }
        let snapshot: AgentStateSnapshot
        switch load {
        case .none:
            await keepBase(s, AgentStateBase(), vm: s.vm?.id)
            return nil
        case .damaged(let warning):
            // The file was set aside as `state.bad`: this run still saves.
            restoreNote(s, warning)
            return nil
        case .ready(let ready): snapshot = ready
        }
        // Until the guest answers `stateRestored`, this restore counts as one that failed.
        failedRestores.insert(s.id)
        let summary = snapshot.summary
        let finder = AgentSessionFinder(sessions: s.launch.sessions)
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
                case .exit, .graceOver, .timeLimitReached, .modelCallLimitReached,
                    .modelGatewayCeilingReached:
                    continue
                }
            }
        }
        let written = await Self.endTransfer(channels, watchdog, feed, writer)
        // The guest's restoreFailed counts only when the host's own side was
        // whole. A writer that failed by itself (a read error of state.bin, an abort it sent,
        // a write that failed before the daemon closed the channel) or a time limit that fired
        // may have caused that answer, so the state is kept.
        let hostFailed = feed.failedByItself || limit.fired
        if problem == nil, answer == AgentStateStatus.restoreFailed, hostFailed {
            problem =
                limit.fired
                ? "the guest did not finish it in time" : (written ?? "the transfer failed")
        }
        // The guest itself said its work on the files failed. The same state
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
        await keepBase(s, snapshot.base, vm: s.vm?.id)
        return summary
    }

    /// Remembers what agent state the run's disk holds, for its save and, beside the disk, for a
    /// later run that goes on from it.
    private func keepBase(_ s: RunSession, _ base: AgentStateBase?, vm: VMID?) async {
        s.stateBase = base
        guard let base, let vm, let store = parts.workspaces.agentStates else { return }
        try? await StateIO.run { store.keepBase(base, vm: vm.rawValue) }
    }

    /// Which files of the agent's state are memory, as on the Memory page.
    private static func memoryPaths(_ s: RunSession) -> [String] {
        AgentStateMemoryReader.memoryPaths(
            (s.launch.context?.files ?? []).map {
                (id: $0.id, homeBased: $0.base == .home, path: $0.path)
            })
    }

    /// Takes the agent's state from the guest and stores it. Never changes how the run ended: a
    /// save that fails leaves the stored state as it was and adds a note.
    fileprivate func saveState(_ s: RunSession, _ result: RunFinish) async {
        guard s.reachedRunning, keepsState(s), let store = parts.workspaces.agentStates,
            let channels = s.vm?.channels
        else { return }
        // A run that failed keeps the state it had; its home may be half done.
        if case .failed = result { return }
        if s.vmStopped {
            note(s, "The agent's state was not saved: the VM had stopped.")
            return
        }
        // A frozen VM would hold the save until its limit.
        if s.standbyWakeFailed {
            let reason = "the VM could not be woken from standby"
            note(s, "The agent's state was not saved: \(reason).")
            await parts.records.recordHostEvent(s.id, .wakeFailed(reason))
            return
        }
        // A home whose restore did not end well may be empty or half filled.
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
        let base = s.stateBase
        let memoryPaths = Self.memoryPaths(s)
        let runID = s.id.rawValue
        let sink: StateSink
        let finder = sessionFinders[s.id] ?? AgentSessionFinder(sessions: s.launch.sessions)
        do {
            // The folder is opened and the temporary file made off this actor.
            sink = try await StateIO.run {
                StateSink(
                    try store.beginSave(
                        projectID: projectID, agentID: agentID, persist: persist,
                        now: Date(timeIntervalSince1970: seconds), base: base,
                        memoryPaths: memoryPaths, runID: runID),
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
                    .gatewayStopped, .timeLimitReached, .modelCallLimitReached,
                    .modelGatewayCeilingReached:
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
                    // Joined with what other runs saved since this one began.
                    let saved = try await sink.finish(totals)
                    for text in saved.notes { note(s, text) }
                    if let collected = saved.collected {
                        await keepBase(s, collected, vm: s.vm?.id)
                    }
                    // The id is kept only once the state is stored. A row that cannot be
                    // written costs the resume its session id, not the run its end.
                    if let id = finder.sessionId {
                        try? await parts.records.setAgentSession(s.id, sessionId: id)
                    }
                    // The saved memory becomes proposals for the pair's links. A
                    // failure is a note, never the run's end.
                    // None with `features.memory` off.
                    if s.config.features.isOn(.memory) {
                        for text in await parts.memoryOffer(s.id, projectID, agentID) {
                            note(s, text)
                        }
                    }
                    // The guest leaves out files it must not copy.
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

    /// The final checkpoint: only for a run that reached Running with
    /// a workspace. The guest's messages go to the checkpoint until the VM stops; a Stop that
    /// comes meanwhile waits for the run's end and starts no second checkpoint.
    fileprivate func captureCheckpoint(_ s: RunSession, _ result: RunFinish) async {
        // A Direct mount run has no checkpoint.
        guard let checkpoints = parts.checkpoints, s.reachedRunning, s.workspace != nil,
            s.config.filesystemMode != .direct, let vm = s.vm
        else { return }
        var stopped = false
        var cause: String?
        if case .interrupted(let why, _) = result {
            // The `stop` trigger only for a real Stop, not a closed client or an
            // ended gateway.
            stopped = why == .stopped
            if why == .gatewayStopped { cause = Self.gatewayCheckpointCause }
        }
        let (messages, feed) = AsyncStream.makeStream(of: GuestControlMessage.self)
        let id = s.id
        s.diskUnsynced = !s.vmStopped
        // Ends with the VM's stop, or when `finish` closes the inbox.
        Task {
            while let event = await self.nextEvent(s) {
                switch event {
                case .guest(.status(let status)) where self.takeLateAnswer(id, status):
                    continue
                case .guest(let message):
                    // Read for a note only; the guest's word decides nothing.
                    if case .flushed(let answer) = message, answer.synced { s.diskUnsynced = false }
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

    static let diskUnsyncedNote =
        "The newest writes on the VM's disk may be missing: the VM did not confirm that they were "
        + "saved before it stopped."

    /// A gateway that died makes the checkpoint incomplete.
    static let gatewayCheckpointCause = "The network gateway stopped during the run."

    /// After the limit the transfer is closed and the wait ends.
    /// The watchdog marks `limit` and posts the time limit before it closes the channel, so an
    /// answer the close caused never counts as the guest's own.
    private func startWatchdog(
        _ s: RunSession, channels: any RunGuestChannels, limit: TransferLimit = TransferLimit()
    ) -> Task<Void, Never> {
        let inbox = s.inbox
        let sleep = parts.sleep
        let wait = parts.timings.stateTransfer
        return Task {
            guard (try? await sleep(wait)) != nil else { return }
            // A cancel that came while the sleep returned ends the watchdog.
            guard !Task.isCancelled else { return }
            limit.fire()
            inbox.post(.readyTimeout)
            await channels.closeBulk()
        }
    }

    /// Closes the transfer, stops the writer and returns its error, if any. The feed is stopped
    /// before the channel closes, so a write that the close breaks is not the writer's own
    /// failure.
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

    /// A note about the save: the daemon log and the run's summary. The
    /// CLI prints the summary's notes before its result line, so the note is not sent as
    /// progress as well.
    /// At most `RunSummary.maxNotes` are kept, the first ones and the last,
    /// as `RunSummary.boundedNotes` keeps them; a newer note takes the last place.
    private func note(_ s: RunSession, _ text: String) {
        Self.append(text, to: &stateNotes[s.id, default: []])
        parts.log("Run \(s.id.rawValue): \(text)")
    }

    /// A note about the restore: the run's warnings, as before, and the daemon log and the
    /// run's summary, so a terminal that attaches later sees it too.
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

/// Set by the watchdog when the time limit of a transfer fired.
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
    /// Made with 0 and raised: a semaphore that goes away below the value it was made with ends
    /// the daemon, and a transfer that is cut leaves frames unsent.
    private let credit = DispatchSemaphore(value: 0)
    private let finder: AgentSessionFinder?

    init(_ snapshot: AgentStateSnapshot, finder: AgentSessionFinder? = nil) {
        self.snapshot = snapshot
        self.finder = finder
        for _ in 0..<4 { credit.signal() }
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
/// the save checks every record again before a byte of it is written.
private final class StateSink: @unchecked Sendable {
    struct Totals: Sendable {
        var files: UInt64
        var bytes: UInt64
        /// The files the guest left out.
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
                    // The end of a session file tells which one is newest.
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

    /// Joins the new file with the stored state, off the coordinator's actor. Answers what
    /// the run says about it and the base of a later run on the same disk.
    func finish(
        _ totals: Totals
    ) async throws(AviaryError) -> (notes: [String], collected: AgentStateBase?) {
        try await store { save in
            _ = try save.finish(
                count: totals.files, totalBytes: totals.bytes, skipped: totals.skipped)
            return (save.report.notes, save.collected)
        }
    }

    /// Deletes the new file; the stored state stays as it was.
    func abandon() async {
        nonisolated(unsafe) let save = self.save
        _ = try? await StateIO.run { save.abandon() }
    }

    /// Runs one write of the save on the state queue, never on the actor
    /// or a thread of the shared pool.
    private func store<T: Sendable>(
        _ body: @escaping @Sendable (AgentStateSave) throws -> T
    ) async throws(AviaryError) -> T {
        nonisolated(unsafe) let save = self.save
        do {
            return try await StateIO.run { try body(save) }
        } catch {
            throw (error as? AviaryError)
                ?? AviaryError(.invalidState, message: "\(error)")
        }
    }
}

/// The queue that reads and writes stored agent states. A file of up to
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

// The agent's live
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
        await parts.records.recordHostNotice(id, notice)
    }

    /// The most access requests of one run that wait for their answer at once. The book
    /// keeps at most `AccessRequests.maxOpenPerRun` open; a request over this bound is denied.
    public static let maxAccessInFlight = 32

    /// The agent's access request from the guest. Untrusted: the guest is run by the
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
    /// request carries a grant: `once` for this one command, `session` until the run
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
    /// the turn gate).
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
        // `/clear`). The relay's gate also gives back the apply gate's claim.
        terminal.relay.releaseTyping()
        s.permissionModeAsked = target
        s.permissionModeAskedTurns = s.standby?.turnsEnded
        // A stricter mode the person asked for holds after a restart, confirmed or not. A
        // more open one counts only once the agent reports it.
        if target != .bypassPermissions {
            try? await parts.records.setLiveMode(id, target.rawValue)
        }
        return (target, nil)
    }
}

// MARK: Containers of a run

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

    // MARK: The agent browser

    /// How long one message to the run's browser may wait to be written. After
    /// it the connection closes, so a guest that stops reading cannot hold a call.
    static let browserWriteWait: Duration = .seconds(10)
    /// The first and the longest wait before the browser channel is opened
    /// again. The wait is real time, not `parts.sleep`, so it never takes a
    /// sleeper that a test of another part counts.
    static let browserBackoff: (first: Duration, longest: Duration) = (.seconds(1), .seconds(30))

    /// True when the run's guest has the browser and the run's `features.browser` is on: off, no channel opens and no sign-ins or profile are loaded or saved.
    private func browserSupported(_ id: RunID) -> Bool {
        (guestProtocols[id] ?? 0) >= GuestProtocol.firstBrowserProtocol
            && sessions[id]?.config.features.isOn(.browser) ?? true
    }

    /// A Running run whose guest has the browser, checked like `openSSH`. A run that is not
    /// Running is refused like a shell; a guest older than protocol 13 gets
    /// `GuestProtocol.noBrowserMessage`.
    private func browserSession(_ id: RunID) throws(AviaryError) -> RunSession {
        let s = try shellSession(id)
        guard browserSupported(id) else {
            throw AviaryError(.invalidState, message: GuestProtocol.noBrowserMessage)
        }
        return s
    }

    /// The daemon keeps the browser channel of a Running run open for the whole run,
    /// whether or not the app watches. Every loss writes a `gap` event with its reason, and the
    /// channel opens again after a wait that doubles up to `browserBackoff.longest`.
    private func keepBrowser(_ s: RunSession) {
        guard browserSupported(s.id), browserKeepers[s.id] == nil else { return }
        let id = s.id
        let records = parts.records
        let log = parts.log
        s.browser.startWriter(
            record: { step in
                await records.recordBrowserStep(id, step)
            },
            gap: { reason in
                await records.recordBrowserGap(id, reason: reason)
            })
        let clock = s.standby
        s.browser.observeLock { held in
            if held { clock?.begin(.shell) } else { clock?.end(.shell) }
        }
        s.browser.observeLog { line in log("Run \(id.rawValue): \(line)") }
        browserKeepers[id] = Task { await self.keepBrowserOpen(s) }
    }

    private func keepBrowserOpen(_ s: RunSession) async {
        var wait = Self.browserBackoff.first
        while !Task.isCancelled, (try? shellSession(s.id)) === s {
            do throws(AviaryError) {
                _ = try await browserConnection(s)
            } catch {
                try? await Task.sleep(for: wait)
                wait = min(wait * 2, Self.browserBackoff.longest)
                continue
            }
            guard let reader = s.browser.reader else { continue }
            let reason = await reader.value
            guard !Task.isCancelled, (try? shellSession(s.id)) === s else { return }
            let summary = reason ?? RunBrowser.closedReason
            await parts.records.recordBrowserGap(s.id, reason: summary)
            parts.log("Run \(s.id.rawValue): \(summary)")
            try? await Task.sleep(for: wait)
            wait = min(wait * 2, Self.browserBackoff.longest)
        }
    }

    /// The run's browser connection and its number, opened when there is none. Opens at the
    /// same time share one attempt.
    private func browserConnection(_ s: RunSession) async throws(AviaryError)
        -> (connection: any GuestConnection, generation: Int)
    {
        if let current = s.browser.current { return current }
        let opening: Task<Result<Void, AviaryError>, Never>
        if let open = browserOpens[s.id] {
            opening = open
        } else {
            guard let opener = s.vm?.channels as? any BrowserOpening else {
                throw AviaryError(.invalidState, message: "This run's VM has no browser.")
            }
            let id = s.id
            let now = parts.now
            opening = Task { () async -> Result<Void, AviaryError> in
                let connection: any GuestConnection
                do throws(AviaryError) {
                    connection = try await opener.openBrowser()
                } catch {
                    return .failure(error)
                }
                // The run may have begun to end during the open.
                guard (try? self.shellSession(id)) === s, s.browser.attach(connection, now: now)
                else {
                    connection.close()
                    return .failure(Self.notRunningForShells(id))
                }
                return .success(())
            }
            browserOpens[id] = opening
        }
        let result = await opening.value
        if browserOpens[s.id] == opening { browserOpens[s.id] = nil }
        try result.get()
        guard let current = s.browser.current else { throw Self.notRunningForShells(s.id) }
        return current
    }

    /// Writes one message to the run's browser, checked first by `HostBrowserMessage`. A run
    /// on standby is woken first. Returns the number of the connection written.
    @discardableResult
    private func sendBrowser(_ id: RunID, _ message: HostBrowserMessage) async throws(AviaryError)
        -> Int
    {
        _ = try browserSession(id)
        let bytes = try message.encoded()
        try await wakeFromStandby(id, cause: .attach)
        let s = try browserSession(id)
        guard s.browser.beginWrite() else {
            throw AviaryError(.capacity, message: "The run's browser is busy. Try again.")
        }
        defer { s.browser.endWrite() }
        let (connection, generation) = try await browserConnection(s)
        do {
            try await writeWithin(connection, bytes)
        } catch {
            // A connection that takes no write is gone, though its end may not be read yet.
            s.browser.drop(generation)
            throw error
        }
        return generation
    }

    /// Writes on an open connection only, with the same place and time limit as
    /// `sendBrowser`.
    private func writeBrowser(
        _ s: RunSession, _ connection: any GuestConnection, _ bytes: [UInt8]
    )
        async throws(AviaryError)
    {
        guard s.browser.beginWrite() else {
            throw AviaryError(.capacity, message: "The run's browser is busy. Try again.")
        }
        defer { s.browser.endWrite() }
        try await writeWithin(connection, bytes)
    }

    private func writeWithin(_ connection: any GuestConnection, _ bytes: [UInt8])
        async throws(AviaryError)
    {
        let sleep = parts.sleep
        let deadline = Task {
            do { try await sleep(Self.browserWriteWait) } catch { return }
            connection.close()
        }
        defer { deadline.cancel() }
        do {
            try await connection.write(bytes)
        } catch {
            throw AviaryError(.invalidState, message: "The run's browser did not take the message.")
        }
    }

    /// The run's browser as the guest last reported it. A guest below protocol 13 answers
    /// `supported: false`. Never waits for the channel.
    public func browserState(runId id: RunID) throws(AviaryError) -> BrowserStateReply {
        let s = try shellSession(id)
        guard browserSupported(id) else {
            return BrowserStateReply(runId: id.rawValue, supported: false)
        }
        let now = s.browser.snapshot()
        return BrowserStateReply(
            runId: id.rawValue, supported: true, connected: now.connected,
            tabs: (now.tabs?.tabs ?? []).map(BrowserTabRow.init),
            agentTarget: now.tabs?.agentTarget ?? "", viewed: now.tabs?.viewed ?? "",
            focus: now.focus.map(BrowserFocusRow.init),
            dialog: now.dialog.map(BrowserDialogRow.init),
            downloads: now.downloads.map(BrowserDownloadRow.init), locked: now.locked,
            frameSeq: now.frameSeq, fileChooser: now.fileChooser.map(BrowserFileChooserRow.init),
            auth: now.auth.map(BrowserAuthRow.init), selection: now.selection,
            console: s.browser.takeConsole(),
            off: browserRuns[id]?.off == true ? true : nil)
    }

    /// The latest picture when it is newer than `afterSeq`; only the latest is kept. Never
    /// waits and never opens the channel.
    public func browserFrames(runId id: RunID, afterSeq: Int) throws(AviaryError)
        -> BrowserFramesReply
    {
        let s = try browserSession(id)
        let picture = s.browser.latestPicture(after: afterSeq)
        return BrowserFramesReply(
            runId: id.rawValue,
            frame: picture.map {
                BrowserFrameRow(
                    seq: $0.seq, target: $0.target, width: $0.width, height: $0.height,
                    jpeg: Data($0.jpeg))
            })
    }

    public func browserWatch(runId id: RunID, watch: BrowserWatch) async throws(AviaryError) {
        do {
            try await sendBrowser(id, .watch(watch))
        } catch  where error.code == .invalidState {
            // The view was opened again while the old channel was still closing: the failed
            // write dropped it, so this goes over a new one. A watch may be sent twice.
            try await sendBrowser(id, .watch(watch))
        }
    }

    public func browserInput(runId id: RunID, input: BrowserInput) async throws(AviaryError) {
        try await sendBrowser(id, .input(input))
        recordPerson(id, RunBrowser.personStep(input))
    }

    /// The daemon writes the person's step itself, trust `host`, once the guest
    /// has the call.
    private func recordPerson(_ id: RunID, _ step: BrowserStep) {
        sessions[id]?.browser.recordPerson(step, at: parts.now())
    }

    public func browserAction(runId id: RunID, action: BrowserAction) async throws(AviaryError) {
        if action.kind == .copySelection {
            // The one selection the daemon takes is the answer to this.
            try browserSession(id).browser.expectSelection(target: action.target, at: parts.now())
        }
        try await sendBrowser(id, .action(action))
        recordPerson(id, RunBrowser.personStep(action))
    }

    /// Answers the dialog that waits now; any other id is refused without being echoed.
    public func browserDialogAnswer(
        runId id: RunID, answer: BrowserDialogAnswer
    ) async throws(AviaryError) {
        let s = try browserSession(id)
        guard s.browser.hasDialog(answer.id) else {
            throw AviaryError(.notFound, message: "The run's browser has no dialog with that id.")
        }
        try await sendBrowser(id, .dialogAnswer(answer))
        recordPerson(id, RunBrowser.personStep(answer))
    }

    /// Answers the file chooser that waits now. First answer wins: a second answer gets
    /// "already answered", any other id is refused without being echoed. The step names no
    /// path.
    public func browserFileChooserAnswer(
        runId id: RunID, answer: BrowserFileChooserAnswer
    ) async throws(AviaryError) {
        try HostBrowserMessage.fileChooserAnswer(answer).validate()
        let s = try browserSession(id)
        let open = s.browser.openPrompt(.fileChooser, id: answer.id)
        try s.browser.takeAnswer(.fileChooser, id: answer.id)
        do {
            try await sendBrowser(id, .fileChooserAnswer(answer))
        } catch {
            // Not sent: the person can answer again. A refusal of the guest's
            // (a path) comes back as the chooser told again.
            s.browser.restore(open.0, open.1)
            throw error
        }
        recordPerson(id, RunBrowser.personStep(answer))
    }

    /// Answers the HTTP sign-in request that waits now, as `browserFileChooserAnswer`.
    /// The step names neither the user nor the password.
    public func browserAuthAnswer(
        runId id: RunID, answer: BrowserAuthAnswer
    ) async throws(AviaryError) {
        try HostBrowserMessage.authAnswer(answer).validate()
        // A sign-in answer's password must be a fake the secret path made for this run,
        // so no real password from any client reaches the VM.
        guard answer.cancel || browserFakes[id]?[answer.password] != nil else {
            throw AviaryError(
                .invalidState,
                message: "The sign-in password must be typed with secret typing in the "
                    + "Browser tab.")
        }
        let s = try browserSession(id)
        let open = s.browser.openPrompt(.auth, id: answer.id)
        try s.browser.takeAnswer(.auth, id: answer.id)
        do {
            try await sendBrowser(id, .authAnswer(answer))
        } catch {
            s.browser.restore(open.0, open.1)
            throw error
        }
        recordPerson(id, RunBrowser.personStep(answer))
    }

    /// A password the person typed in the app for the agent browser. The VM's
    /// page holds `fake`; the real value goes to the run's injector only, which swaps the fake
    /// for it on requests to the host's site, for this run. It is not kept in
    /// the Keychain, since no later run could use it (this
    /// touches the fewest files and leaves no real secret stored without a use).
    /// The step names the host only. Nothing here logs, traces or echoes `fake` or
    /// `secret`. A host made in the VM is refused: the app keeps its fake unbound and
    /// sends nothing.
    ///
    /// `target` is the tab the person typed in: its page must still be on `host`, so
    /// a redirect or a tab switch during typing does not bind the password to another site.
    /// An empty `target` is the HTTP sign-in sheet: `host` must be the host of the sign-in
    /// request that waits, and only such a fake is swapped inside `Authorization: Basic`, with
    /// `user`. Sites are computed in
    /// the gateway only, so the daemon compares hosts, which is stricter.
    ///
    /// `field` names the page field the person types into, one keystroke
    /// at a time; each call replaces the field's earlier fake in the injector, and `drop`
    /// removes it (the value became shorter than eight characters). The step is recorded
    /// once per field, not per keystroke.
    public func browserSecret(
        runId id: RunID, host: String, user: String, fake: String, secret: Secret,
        target: String = "", field: String = "", drop: Bool = false
    ) async throws(AviaryError) {
        let s = try browserSession(id)
        let host = host.lowercased()
        guard !BrowserSecretHosts.isMadeInVM(host) else {
            throw AviaryError(
                .invalidState, message: "A password for a page made in the VM is not kept.")
        }
        let now = s.browser.snapshot()
        let basic = target.isEmpty
        if basic {
            guard let auth = now.auth, BrowserAuthRow(auth).host.lowercased() == host else {
                throw AviaryError(
                    .invalidState, message: "No sign-in request for that host waits now.")
            }
        } else {
            let tab = now.tabs?.tabs.first { $0.id == target }
            let tabHost = tab.flatMap { URLComponents(string: $0.url)?.host?.lowercased() }
            // A field in a cross-site frame is bound to the frame's host, which the
            // guest's focus report names for that tab.
            let frameHost = now.focus.flatMap {
                $0.target == target && !$0.host.isEmpty ? $0.host.lowercased() : nil
            }
            // A drop only removes a field's fake, so it is taken after the page left.
            guard tabHost == host || frameHost == host || drop else {
                throw AviaryError(
                    .invalidState,
                    message: "The page left \(host) while the password was typed; nothing was kept."
                )
            }
            guard user.isEmpty else {
                throw AviaryError(
                    .invalidState, message: "A password typed into a page has no user name.")
            }
        }
        if basic, !field.isEmpty || drop {
            throw AviaryError(
                .invalidState, message: "An HTTP sign-in password is not typed in a field.")
        }
        let scope = browserScope(id)
        let item = GatewayBrowserSecret(
            scope: scope, site: host, fake: fake, secret: secret, user: basic ? user : "",
            basic: basic, field: field, drop: drop)
        do {
            try GatewayBrowserSecret.validate(item)
        } catch {
            throw AviaryError(.invalidState, message: "The typed password was refused: \(error)")
        }
        try await parts.gateways.push(browserSecret: item, run: id)
        if basic { browserFakes[id, default: [:]][fake] = host }
        if drop {
            browserFields[id]?.remove(field)
            return
        }
        if !field.isEmpty, browserFields[id, default: []].insert(field).inserted == false {
            return
        }
        recordPerson(
            id, BrowserStep(actor: .person, method: "secret typed", detail: host))
    }

    // MARK: Browser data scopes

    /// The browser data of a started run: its scope and the scope's generation, both
    /// fixed at the start, and whether the browser was turned off because the sign-ins could
    /// not be set up.
    struct BrowserRunData: Sendable {
        var scope: String
        var generation: UInt64
        var off: Bool
    }

    /// The scope of a run's sign-ins.
    func browserScope(_ id: RunID) -> String {
        browserRuns[id]?.scope ?? browserScopes[id] ?? BrowserSecretHosts.runScope(id)
    }

    /// The first run of `id`'s chain of resumes, whose run scope the chain shares.
    /// Bounded, so a broken `resumeOf` loop ends; runs of another project are not followed.
    private func chainRoot(_ id: RunID) async -> RunID {
        guard let first = try? await parts.records.storedRun(id) else { return id }
        var top = first
        var seen: Set<RunID> = [id]
        while seen.count < 10_000, let text = top.resumeOf, let parent = RunID(rawValue: text),
            !seen.contains(parent), let run = try? await parts.records.storedRun(parent),
            run.projectId == first.projectId
        {
            seen.insert(parent)
            top = run
        }
        return top.id
    }

    /// Fixes the run's scope, hands the scope's cookies to the run's av-injector with `run`
    /// set, which switches the cookie swap on, and sends the cookies sites set to the scope's
    /// encrypted store only. Fails closed: when the hand-over fails the browser
    /// stays off for the run, nothing is saved at its stop, and the trace says why.
    private func startBrowserCookies(_ s: RunSession) async {
        let id = s.id
        let scope: String
        if let chosen = browserScopes[id] {
            scope = chosen
        } else if (s.request.browserScope.flatMap(BrowserScopeChoice.init(rawValue:)) ?? .project)
            != .run
        {
            // The person's choice in the start request; no choice is "this project".
            let choice =
                s.request.browserScope.flatMap(BrowserScopeChoice.init(rawValue:)) ?? .project
            scope = BrowserScopes.id(choice, run: id, projectScope: s.project.browserScope)
        } else {
            scope = BrowserSecretHosts.runScope(await chainRoot(id))
        }
        guard let data = parts.browserData else {
            browserRuns[id] = BrowserRunData(scope: scope, generation: 0, off: false)
            return
        }
        // A scope in use does not expire.
        data.touch(scope: scope)
        if scope.hasPrefix("project-") { data.setFolder(s.project.path, scope: scope) }
        let generation = data.generation(scope)
        browserRuns[id] = BrowserRunData(scope: scope, generation: generation, off: false)
        var why: String?
        let allowed =
            scope.hasPrefix("run-")
            ? scope == BrowserSecretHosts.runScope(await chainRoot(id))
            : BrowserScopes.mayUse(scope, run: id, projectScope: s.project.browserScope)
        if !allowed {
            why = "the run may not use that browser data"
        } else {
            parts.gateways.setBrowserCookieSink(
                run: id,
                Self.cookieSink(
                    id, data: data, scope: scope, generation: generation,
                    log: parts.log, records: parts.records))
            do {
                try await parts.gateways.push(
                    browserCookies: try data.startFrames(scope: scope), run: id)
            } catch {
                why = error.message
            }
        }
        guard let why else { return }
        browserRuns[id]?.off = true
        parts.gateways.setBrowserCookieSink(run: id, nil)
        // Still try to switch the swap on with no cookies, so a cookie a site sets now never
        // reaches the VM with its real value.
        try? await parts.gateways.push(
            browserCookies: [GatewayBrowserCookies(scope: scope, run: true, items: [])], run: id)
        let reason = "The browser is off for this run: its sign-ins could not be set up (\(why))."
        parts.log("Run \(id.rawValue): \(reason)")
        await parts.records.recordBrowserGap(id, reason: reason)
    }

    /// The sink of a run's `browser-cookie-seen` records. It runs on the gateway's
    /// record reader, so it only counts and queues: the store work runs on a serial queue of
    /// the run. Past the cap the records are dropped and the trace says so once.
    private static func cookieSink(
        _ id: RunID, data: BrowserData, scope: String, generation: UInt64,
        log: @escaping @Sendable (String) -> Void, records: any RunRecords
    ) -> @Sendable (GatewayBrowserCookieSeen) -> Void {
        let queue = DispatchQueue(label: "aviary-browser-cookies-\(id.rawValue)")
        let rate = BrowserCookieRate()
        let name = id.rawValue
        return { seen in
            let bytes = seen.cookie.value?.withBytes { $0.count } ?? 0
            switch rate.admit(bytes: bytes, at: .now) {
            case .take:
                queue.async {
                    do throws(AviaryError) {
                        try data.keep(seen, runScope: scope, generation: generation)
                    } catch {
                        // The message names no value.
                        log("Run \(name): a sign-in cookie was not kept (\(error.message)).")
                    }
                }
            case .dropFirst:
                let reason = BrowserCookieRate.droppedReason
                log("Run \(name): \(reason)")
                Task { await records.recordBrowserGap(id, reason: reason) }
            case .drop: return
            }
        }
    }

    /// Sends `browserProfile` at the run's start or stop. The run is not Running then, so
    /// `sendBrowser`, which serves the person's calls, would refuse it.
    private func sendProfile(
        _ s: RunSession, _ action: BrowserProfileAction
    ) async throws(AviaryError) {
        guard browserSupported(s.id), s.vm != nil else {
            throw AviaryError(.invalidState, message: GuestProtocol.noBrowserMessage)
        }
        // The restore names the page the first tab opens (Settings > Browser).
        // A page the guest would refuse never goes; the tab is blank instead.
        let saved = parts.browserData?.startPage() ?? BrowserStartPage.standard
        let start =
            action != .restore
            ? ""
            : BrowserStartPage.isValid(saved)
                ? BrowserStartPage.wire(saved) : BrowserStartPage.blank
        let bytes = try HostBrowserMessage.profile(action, startPage: start).encoded()
        if s.browser.current == nil {
            // At the start the run is not Running yet, so `browserConnection` would close what
            // it opens. This connection stays as the run's browser channel.
            guard let opener = s.vm?.channels as? any BrowserOpening else {
                throw AviaryError(.invalidState, message: "This run's VM has no browser.")
            }
            let connection = try await opener.openBrowser()
            guard sessions[s.id] === s, s.browser.current == nil,
                s.browser.attach(connection, now: parts.now)
            else {
                connection.close()
                throw Self.notRunningForShells(s.id)
            }
        }
        guard let (connection, _) = s.browser.current else {
            throw Self.notRunningForShells(s.id)
        }
        try await writeBrowser(s, connection, bytes)
    }

    /// The longest a profile transfer may take. As the guest's wait.
    static let browserProfileWait: Duration = .seconds(120)

    /// Sends `browserProfile restore` and the scope's profile, decrypted chunk by chunk, or an
    /// empty tar, before Chromium starts (without it the guest holds
    /// agents for 2 minutes). A run whose sign-ins could not be set up gets `off` instead, so
    /// its browser never starts.
    private func restoreBrowserProfile(_ s: RunSession, channels: any RunGuestChannels) async {
        guard browserSupported(s.id) else { return }
        let id = s.id
        if browserRuns[id]?.off == true {
            do {
                try await sendProfile(s, .off)
            } catch {
                parts.log(
                    "Run \(id.rawValue): the browser was not told to stay off (\(error.message)).")
            }
            return
        }
        let scope = browserScope(id)
        let deadline = Task { [sleep = parts.sleep] in
            do { try await sleep(Self.browserProfileWait) } catch { return }
            await channels.closeBulk()
        }
        defer { deadline.cancel() }
        var reader: BrowserProfileReader?
        do {
            reader = try parts.browserData?.openProfile(scope)
        } catch {
            parts.log(
                "Run \(id.rawValue): the kept browser profile was not opened (\(error.message)).")
        }
        do {
            try await channels.openBulk(.toGuest, persist: s.launch.persist)
            try await sendProfile(s, .restore)
            if let reader {
                while let chunk = try reader.next() {
                    try await channels.writeBulkRaw(chunk)
                }
            } else {
                try await channels.writeBulkRaw([UInt8](repeating: 0, count: 1024))
            }
        } catch {
            parts.log(
                "Run \(id.rawValue): the browser profile was not restored (\(error.message)).")
        }
        await channels.closeBulk()
    }

    /// The free disk a profile save needs beyond the profile.
    static let browserProfileFreeBytes: Int64 = 4 << 30

    /// Asks the guest for the profile and keeps it, encrypted, in the scope fixed at the run's
    /// start. A run whose browser was off, or whose scope was cleared since its start,
    /// keeps nothing. A failed or refused save keeps the profile kept before; the log says so,
    /// and the guest's `Aviary.profile` step shows it in the Browser tab.
    private func saveBrowserProfile(_ s: RunSession) async {
        guard browserSupported(s.id), let data = parts.browserData, let channels = s.vm?.channels,
            let run = browserRuns[s.id], !run.off, data.generation(run.scope) == run.generation
        else { return }
        let id = s.id
        let free =
            (try? data.root.deletingLastPathComponent().resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        if let free, free < BrowserData.maxProfileBytes + Self.browserProfileFreeBytes {
            parts.log(
                "Run \(id.rawValue): the browser profile was not saved (the disk is nearly full).")
            return
        }
        // The plain tar lives here only until it is checked and sealed (owner only).
        let temp = data.root.appendingPathComponent(".profile-\(UUID().uuidString).tar")
        defer { try? FileManager.default.removeItem(at: temp) }
        let deadline = Task { [sleep = parts.sleep] in
            do { try await sleep(Self.browserProfileWait) } catch { return }
            await channels.closeBulk()
        }
        defer { deadline.cancel() }
        do {
            try FileManager.default.createDirectory(
                at: data.root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            guard
                FileManager.default.createFile(
                    atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]),
                let out = try? FileHandle(forWritingTo: temp)
            else {
                throw AviaryError(.internal, message: "no temporary file")
            }
            defer { try? out.close() }
            try await channels.openBulk(.fromGuest, persist: s.launch.persist)
            try await sendProfile(s, .save)
            var total: Int64 = 0
            while true {
                let chunk = try await channels.readBulkRaw()
                if chunk.isEmpty { break }
                total += Int64(chunk.count)
                guard total <= BrowserData.maxProfileBytes else {
                    throw AviaryError(.invalidState, message: "the profile is too large")
                }
                try out.write(contentsOf: chunk)
            }
            await channels.closeBulk()
            try data.keepProfile(temp, scope: run.scope, generation: run.generation)
        } catch let error as AviaryError {
            parts.log("Run \(id.rawValue): the browser profile was not saved (\(error.message)).")
        } catch {
            parts.log("Run \(id.rawValue): the browser profile was not saved.")
        }
        await channels.closeBulk()
    }

    /// Every kept sign-in, without values, for Settings > Browser.
    public func browserSignIns() throws(AviaryError) -> [BrowserSignIn] {
        try parts.browserData?.signIns() ?? []
    }

    /// The kept sign-ins and the times they stay. A `keep` is saved first; scopes past
    /// their time go, so the list never shows an expired one.
    public func browserSignInList(
        keep: BrowserKeepTimes?, startPage: String? = nil
    ) throws(AviaryError) -> BrowserSignInsReply {
        guard let data = parts.browserData else {
            return BrowserSignInsReply(
                entries: [], keep: BrowserKeepTimes(), startPage: BrowserStartPage.standard)
        }
        if let keep {
            try data.setKeep(.init(projectDays: keep.projectDays, allDays: keep.allDays))
        }
        if let startPage { try data.setStartPage(startPage) }
        try data.prune()
        let times = data.keep()
        return BrowserSignInsReply(
            entries: try data.signIns().map {
                BrowserSignInEntry(
                    scope: $0.scope, site: $0.site, cookies: $0.cookies,
                    passwords: $0.passwords, lastUsed: $0.lastUsed?.timeIntervalSince1970,
                    folder: data.folder(scope: $0.scope))
            },
            keep: BrowserKeepTimes(projectDays: times.projectDays, allDays: times.allDays),
            startPage: data.startPage())
    }

    /// Clears a scope's sign-ins (or one `site` of it): cookies, profile and Keychain
    /// passwords. The clear wins over a run of the scope: its later cookies and its save at
    /// stop are dropped (generation), and every running run of the scope gets
    /// `clear-browser-scope`, so its injector drops every cookie and password fake of the scope
    /// or site, whatever the store held, and the run's sign-in fakes go too. Returns how many
    /// stored cookies went. Throws, after clearing everything it can, when a run's gateway did
    /// not take the clear, naming the runs that may still hold the sign-ins.
    @discardableResult
    public func removeBrowserSignIns(
        scope: String, site: String? = nil
    ) async throws(AviaryError) -> Int {
        guard let data = parts.browserData else {
            throw AviaryError(
                .invalidState, message: "Browser sign-ins are not kept in this build.")
        }
        let gone: [GatewayBrowserCookie]
        if let site {
            gone = try data.remove(scope: scope, site: site)
        } else {
            gone = try data.remove(scope: scope)
        }
        let clear = GatewayBrowserClear(scope: scope, sites: site.map { [$0] } ?? [])
        let runs = browserRuns.filter { $0.value.scope == scope }.map(\.key).sorted {
            $0.rawValue < $1.rawValue
        }
        var held: [RunID] = []
        for id in runs {
            Self.dropFakes(&browserFakes[id], site: site)
            do {
                try await parts.gateways.push(clearBrowserScope: clear, run: id)
            } catch {
                parts.log(
                    "Run \(id.rawValue): the cleared sign-ins were not dropped from its gateway (\(error.message))."
                )
                held.append(id)
            }
        }
        guard held.isEmpty else {
            let names = held.map(\.rawValue).joined(separator: ", ")
            throw AviaryError(
                .invalidState,
                message: "The sign-ins were removed from this Mac, but the running "
                    + (held.count == 1 ? "run \(names) may" : "runs \(names) may")
                    + " still use them until stopped.")
        }
        return gone.count
    }

    /// Drops a run's sign-in fakes of `site` (a host or a registrable domain), or all of them.
    /// Sites are computed in the gateway only, so here a fake goes
    /// when its host is `site` or ends in `.site`.
    static func dropFakes(_ fakes: inout [String: String]?, site: String?) {
        guard let site = site?.lowercased() else {
            fakes = nil
            return
        }
        fakes = fakes?.filter { $0.value != site && !$0.value.hasSuffix("." + site) }
    }

    /// The person picks the scope of a run's sign-ins. A run may use its own run scope,
    /// its project's scope or `all`, never another project's. The scope is fixed at the run's
    /// start: a change after it is refused.
    public func setBrowserScope(_ id: RunID, _ choice: BrowserScopeChoice) async throws(AviaryError)
    {
        guard let s = sessions[id] else {
            throw AviaryError(.notFound, message: "The run is not running.")
        }
        guard browserRuns[id] == nil else {
            throw AviaryError(
                .invalidState, message: "The browser data of a run is fixed when the run starts.")
        }
        let projectScope = s.project.browserScope
        let scope =
            choice == .run
            ? BrowserSecretHosts.runScope(await chainRoot(id))
            : BrowserScopes.id(choice, run: id, projectScope: projectScope)
        guard browserRuns[id] == nil else {
            throw AviaryError(
                .invalidState, message: "The browser data of a run is fixed when the run starts.")
        }
        guard choice == .run || BrowserScopes.mayUse(scope, run: id, projectScope: projectScope)
        else {
            throw AviaryError(.invalidState, message: "This run cannot use that browser data.")
        }
        browserScopes[id] = scope
    }

    /// A run was deleted: its run scope goes, with its Keychain
    /// passwords. Runs resumed from it share the scope of their chain's first run, so only the
    /// deletion of that run removes it.
    public func runDeleted(_ id: RunID) async {
        unwrittenEnds[id] = nil
        // The row went, and the mark with it. A run on its way up from it ends too.
        if comebacks[id] != nil || restartAttempts[id] != nil { personEnded.insert(id) }
        await forgetComeback(id)
        await dropDisks(disksOfDeleted.removeValue(forKey: id) ?? [])
        _ = try? await stopSuccessors(of: id, by: .macUser, startingOnly: true)
        let scope = BrowserSecretHosts.runScope(id)
        do {
            if let data = parts.browserData {
                try data.remove(scope: scope)
            } else {
                try parts.browserSecrets.delete(scope: scope)
            }
        } catch {
            parts.log(
                "Run \(id.rawValue): the run's browser data was not removed (\(error.message)).")
        }
    }
    /// The person takes or gives back the browser. Calls for one run run one after the
    /// other, in the order they came. The state changes only once the guest has the
    /// message on the connection that is still open, so a lost channel reads as not held.
    /// Each Take control has a new epoch; the heartbeat repeats it, and the guest never locks
    /// again for an epoch it gave back. A release that fails is tried once
    /// more. A complete write confirms the lock; the guest's
    /// `browserLockState` echo is not waited for.
    public func browserLock(runId id: RunID, held: Bool) async throws(AviaryError) {
        _ = try browserSession(id)
        var epoch = 0
        if held {
            browserLockEpochCount += 1
            epoch = browserLockEpochCount
        }
        let previous = browserLockCalls[id]
        let call = Task { () async -> Result<Void, AviaryError> in
            _ = await previous?.value
            if !held {
                // The epoch of the lock as it is once the calls before this one are done.
                let current = self.sessions[id]?.browser.heldLock?.epoch
                epoch = current ?? max(self.browserLockEpochCount, 1)
            }
            var tries = held ? 1 : 2
            while true {
                do throws(AviaryError) {
                    let generation = try await self.sendBrowser(
                        id, .lock(held: held, epoch: epoch))
                    try self.browserSession(id).browser.setLocked(
                        held, epoch: epoch, generation: generation)
                    self.recordPerson(id, RunBrowser.personStep(lock: held))
                    self.keepBrowserHeartbeat(id, held: held)
                    return .success(())
                } catch {
                    tries -= 1
                    if tries == 0 { return .failure(error) }
                }
            }
        }
        browserLockCalls[id] = call
        let result = await call.value
        if browserLockCalls[id] == call { browserLockCalls[id] = nil }
        try result.get()
    }

    /// While the person holds the browser, the lock goes to the guest again every
    /// `timings.browserHeartbeat`, so a guest whose host is gone gives it back. It stops
    /// when the lock is released or given back by the guest, the channel ends or the run ends.
    private func keepBrowserHeartbeat(_ id: RunID, held: Bool) {
        browserHeartbeats.removeValue(forKey: id)?.task.cancel()
        guard held, let lock = sessions[id]?.browser.heldLock else { return }
        browserHeartbeatCount += 1
        let number = browserHeartbeatCount
        let sleep = parts.sleep
        let every = parts.timings.browserHeartbeat
        let task = Task {
            while !Task.isCancelled {
                guard (try? await sleep(every)) != nil, !Task.isCancelled else { break }
                guard await self.browserHeartbeat(id, lock) else { break }
            }
            if self.browserHeartbeats[id]?.number == number {
                self.browserHeartbeats[id] = nil
            }
        }
        browserHeartbeats[id] = (number, task)
    }

    /// True while the heartbeat task of run `id` exists. It ends only after a write it had
    /// begun is done, so a test that sees false knows no heartbeat can still arrive.
    func hasBrowserHeartbeat(_ id: RunID) -> Bool {
        browserHeartbeats[id] != nil
    }

    /// Sends one heartbeat in order with the person's lock calls, so it never passes a
    /// release. It goes only on the open connection the lock was taken on, and never opens
    /// one. False when that lock is no longer held there.
    private func browserHeartbeat(_ id: RunID, _ lock: (epoch: Int, generation: Int)) async
        -> Bool
    {
        func same() -> Bool {
            guard let now = sessions[id]?.browser.heldLock else { return false }
            return now == lock
        }
        guard same() else { return false }
        let previous = browserLockCalls[id]
        let call = Task { () async -> Result<Void, AviaryError> in
            _ = await previous?.value
            guard same(), let s = self.sessions[id], let open = s.browser.current,
                open.generation == lock.generation
            else { return .success(()) }
            do throws(AviaryError) {
                let bytes = try HostBrowserMessage.lock(held: true, epoch: lock.epoch).encoded()
                try await self.writeBrowser(s, open.connection, bytes)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        browserLockCalls[id] = call
        _ = await call.value
        if browserLockCalls[id] == call { browserLockCalls[id] = nil }
        return same()
    }

    private static var unknownContainer: AviaryError {
        AviaryError(.notFound, message: "The run has no container with that id.")
    }

    /// Sends the frames due now and keeps a ticker that sends them again every
    /// `ContainerDemand.resend` until nothing is wanted or on.
    private func watchContainers(_ s: RunSession) {
        // With `features.containers` off no frame is sent and no ticker
        // starts.
        guard s.config.features.isOn(.containers) else { return }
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

// MARK: The Desktop run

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

    /// The folders the Desktop run shares, and whether the person's own list is in force. While the Desktop run is running these are the roots it opened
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

    /// True while `id` is the live Desktop run.
    public func isDesktopRun(_ id: RunID) -> Bool {
        sessions[id]?.isDesktop == true
    }

    /// The roots of the Desktop run `id`, or nil when `id` is not the Desktop run. The request
    /// book uses it to judge a Desktop folder request.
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

    /// The folders Claude Desktop can always change.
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

    /// Saves the person's list. Each folder must pass the share rules, as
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
        // The folders are checked off the actor first; the list is then saved with no wait, so
        // nothing else changes the file in between.
        var refused: [String: AviaryError] = [:]
        if roots.count <= DesktopRun.maxRoots {
            refused = try await FolderCheck.run { () throws(AviaryError) in
                var refused: [String: AviaryError] = [:]
                for path in roots where path.hasPrefix("/") {
                    do throws(AviaryError) {
                        try workspaces.openDirectRoots(paths: [path]).close()
                    } catch {
                        refused[path] = error
                        break
                    }
                }
                return refused
            }
        }
        try DesktopRun.save(
            roots: roots, setup: setup,
            accept: { (path: String) throws(AviaryError) in
                if let error = refused[path] { throw error }
            })
        return try await desktopRoots()
    }

    private func startDesktopRun(_ setup: DesktopRunSetup) async throws -> RunID {
        let workspaces = parts.workspaces
        let log = parts.log
        // Each root is opened once; the run keeps the opened share. A root that another run
        // holds is left out and listed, not a reason to refuse the whole run.
        // What other runs hold now; `openDirectRoots` asks again when this run takes the roots.
        let held = heldRoots(except: nil)
        let opened = try await FolderCheck.run { () throws(AviaryError) in
            try DesktopRun.open(
                setup: setup,
                openRoot: { (path: String) throws(AviaryError) in
                    try workspaces.openDirectRoots(paths: [path])
                },
                heldBy: { Self.overlapConflict($0, held: held)?.message },
                log: { log($0) })
        }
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
        let stopping = Task<Void, Never> {
            try? await self.stop(id, by: .macSystem)
        }
        desktopStopping = stopping
        await stopping.value
        if desktopStopping == stopping { desktopStopping = nil }
    }
}

// MARK: Sift sums (the tally is RunSiftSums.swift)

extension RunCoordinator {
    /// A `siftReport` of the guest. Untrusted: the frame passed the limits of the guest
    /// protocol, and the sum is checked again. A run that is not running (not ready yet, or
    /// ending, or gone) is ignored. The report is only added in memory (bounded: a fixed rule
    /// list and saturating sums), so the message pump never waits for the database.
    /// The run's one writer task writes the sums at most once per
    /// `RunSiftSums.writeGap`, also when no later report comes.
    func siftReported(_ id: RunID, _ report: GuestSiftReport) {
        guard let s = sessions[id], s.phase == .running,
            let sum = SiftRuleSum(report: report)
        else { return }
        guard s.siftSums.add(sum, now: parts.now()) else {
            if !s.siftSums.droppedNoted {
                s.siftSums.droppedNoted = true
                parts.log("Run \(id.rawValue): Sift reports above their rate are dropped")
            }
            return
        }
        guard s.siftSums.writer == nil else { return }
        s.siftSums.writer = Task { await self.runSiftWriter(s) }
    }

    /// The writer of one run: while sums wait, it waits out the write gap and writes them. One
    /// per run, so at most one write is in flight. A failed write keeps the sums for the next
    /// pass and never stops the run.
    private func runSiftWriter(_ s: RunSession) async {
        defer { s.siftSums.writer = nil }
        while !s.siftSums.pending.isEmpty, !Task.isCancelled {
            let wait = s.siftSums.wait(now: parts.now())
            if wait > 0 {
                do { try await parts.sleep(.microseconds(wait)) } catch { return }
            }
            await writeSiftSums(s, force: true)
        }
    }

    /// Stops the run's writer and writes what is left, at the run's end.
    func finishSiftSums(_ s: RunSession) async {
        if let writer = s.siftSums.writer {
            writer.cancel()
            await writer.value
        }
        await writeSiftSums(s, force: true)
    }

    /// Writes the pending sums of `s`; `force` ignores the write gap.
    func writeSiftSums(_ s: RunSession, force: Bool) async {
        let sums = s.siftSums.take(now: parts.now(), force: force)
        guard !sums.isEmpty else { return }
        do throws(AviaryError) {
            try await parts.records.addSiftSums(s.id, sums)
            s.siftSums.wrote(true)
        } catch {
            s.siftSums.wrote(false)
            s.siftSums.restore(sums)
            if !s.siftSums.failureNoted {
                s.siftSums.failureNoted = true
                parts.log("Run \(s.id.rawValue): the Sift sums were not written: \(error.message)")
            }
        }
    }

    /// The Sift sums of run `id`, the rule that left out most bytes first: the stored sums and,
    /// for a live run, those not written yet. The numbers are the agent's side's.
    public func siftSums(of id: RunID) async throws(AviaryError) -> [SiftRuleSum] {
        var byRule: [String: SiftRuleSum] = [:]
        for sum in try await parts.records.siftSums(id) { byRule[sum.rule] = sum }
        for sum in sessions[id]?.siftSums.pending.values.map({ $0 }) ?? [] {
            byRule[sum.rule] = byRule[sum.rule].map { $0.adding(sum) } ?? sum
        }
        return byRule.values.sorted {
            ($0.bytesIn - $0.bytesOut, $1.rule) > ($1.bytesIn - $1.bytesOut, $0.rule)
        }
    }
}
