import AviaryKit
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Foundation
import Synchronization

// The state of one run inside the coordinator. Nothing here is shared between tasks except the
// inbox, which is thread safe. Everything else is touched only from the coordinator's actor.

/// The result of `RunCoordinator.start`: the run is Running.
public struct RunLaunch: Sendable {
    public var runId: RunID
    public var banner: String
    public var warnings: [String]
    /// The client's end of the terminal socket pair. This is the only reference the daemon
    /// keeps; whoever receives the launch closes it once the reply is sent (or fails). Nil for a
    /// detached start: no terminal exists, and none goes over XPC.
    public var terminal: FileHandle?
    /// True when a resume started nothing: `runId` is the live run of the same chain of
    /// resumes. No terminal; the client attaches.
    public var liveRun = false

    public init(
        runId: RunID, banner: String, warnings: [String], terminal: FileHandle?,
        liveRun: Bool = false
    ) {
        self.runId = runId
        self.banner = banner
        self.warnings = warnings
        self.terminal = terminal
        self.liveRun = liveRun
    }
}

/// Why a run ended Interrupted.
public enum RunInterruption: Sendable, Equatable {
    /// `stop(_:)` was called.
    case stopped
    /// The client closed its terminal. The fan-out no longer reports this: a run goes on
    /// without its terminals; the case stays for relays that still report it.
    case clientClosed
    /// The daemon restarted (`recover()`).
    case daemonRestarted
    /// The run's network gateway ended on its own: the run ends as a Stop does.
    case gatewayStopped
    /// The run reached `run.maxMinutes`: it ends as a Stop ends it.
    case timeLimit
    /// The run reached `run.maxModelCalls`: it ends as a Stop ends it.
    case modelCallLimit
    /// The model gateway lets the run cost no more: it ends as a Stop ends it.
    case modelGatewayCeiling
}

/// How a run ended.
public enum RunEnd: Sendable, Equatable {
    /// The agent exited by itself, with any code.
    case completed(code: Int, signal: Int)
    case interrupted(RunInterruption)
    case failed(String)
}

/// Everything that can happen to a run after the guest channels exist.
enum RunEvent: Sendable {
    case guest(GuestControlMessage)
    case vmStopped
    case clientClosed
    case relayFailed(String)
    case exit(code: Int, signal: Int)
    case stopRequested
    case readyTimeout
    case graceOver
    case flood
    /// The run's network gateway ended on its own, with its message.
    case gatewayStopped(String)
    /// The run reached its time limit.
    case timeLimitReached
    /// The run asked for one more call to a model than its limit.
    case modelCallLimitReached
    /// The model gateway refused a call because of a ceiling, with whose it is.
    case modelGatewayCeilingReached(String)

    /// An event that ends a run which has not reached Running.
    var abortsStart: Bool {
        switch self {
        case .vmStopped, .clientClosed, .relayFailed, .stopRequested, .flood, .gatewayStopped:
            true
        default: false
        }
    }
}

/// The events of one run, in the order they came. Posts are thread safe; one task reads. The
/// guest's messages are counted, so a guest that floods the control channel while nobody reads
/// is cut off instead of filling memory.
final class RunInbox: Sendable {
    /// How many guest messages may wait. The guest sends a handful in a run.
    static let guestLimit = 64

    private struct State {
        var queue: [RunEvent] = []
        var waiter: CheckedContinuation<RunEvent?, Never>?
        var finished = false
        var guestWaiting = 0
    }
    private let state = Mutex(State())

    func post(_ event: RunEvent) {
        let waiter = state.withLock { state -> CheckedContinuation<RunEvent?, Never>? in
            guard !state.finished else { return nil }
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.queue.append(event)
            return nil
        }
        waiter?.resume(returning: event)
    }

    /// False when too many guest messages wait already; the message is dropped.
    func postGuest(_ message: GuestControlMessage) -> Bool {
        let accepted = state.withLock { state -> Bool in
            guard state.guestWaiting < Self.guestLimit else { return false }
            state.guestWaiting += 1
            return true
        }
        if accepted { post(.guest(message)) }
        return accepted
    }

    /// The next event, or nil once the inbox is finished and empty.
    func next() async -> RunEvent? {
        let event: RunEvent? = await withCheckedContinuation { continuation in
            enum Take {
                case event(RunEvent)
                case end, wait
            }
            let take = state.withLock { state -> Take in
                if !state.queue.isEmpty { return .event(state.queue.removeFirst()) }
                if state.finished { return .end }
                state.waiter = continuation
                return .wait
            }
            switch take {
            case .event(let event): continuation.resume(returning: event)
            case .end: continuation.resume(returning: nil)
            case .wait: break
            }
        }
        if case .guest? = event {
            state.withLock { $0.guestWaiting = max($0.guestWaiting - 1, 0) }
        }
        return event
    }

    func finish() {
        let waiter = state.withLock { state -> CheckedContinuation<RunEvent?, Never>? in
            state.finished = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: nil)
    }
}

/// How a run ends, before it is recorded.
enum RunFinish: Sendable {
    case completed(code: Int, signal: Int)
    case interrupted(RunInterruption, exit: (code: Int, signal: Int)?)
    /// The reason and the error kind the client sees (exit 69 for `capacity`).
    case failed(String, code: AviaryError.Code = .invalidState)
}

/// Thrown inside the start sequence when something outside asked to end the run.
struct RunAborted: Error {}

final class RunSession {
    enum Phase: Int, Comparable {
        case queued, starting, running, ending, ended
        static func < (lhs: Phase, rhs: Phase) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let id: RunID
    let request: StartRunRequest
    let project: ProjectRecordSnapshot
    let config: FrozenRunConfig
    let launch: RunAgentLaunch
    let workingFolder: String
    let progress: @Sendable (RunProgress) -> Void
    let inbox: RunInbox
    /// The container frames: kept apart from `inbox`, so they never count as a flood.
    let containers = RunContainers()
    /// The agent browser: its state, latest picture and channel, apart from `inbox`.
    let browser = RunBrowser()
    /// Sift's sums not written yet: display data from the agent's side of the VM.
    let siftSums = RunSiftSums()
    /// Which container watches the clients want, and the task that sends them.
    var containerDemand = ContainerDemand()
    var containerTicker: Task<Void, Never>?
    /// The last send of container watch frames; the next one waits for it.
    var containerSend: Task<Void, Never>?

    var phase: Phase
    /// The agent's permission mode as its last hook reported it, and
    /// the mode a live set asked for that no report has answered yet.
    var permissionMode: AgentLiveMode?
    var permissionModeAsked: AgentLiveMode?
    /// The standby clock's count of ended turns when the live set typed: the wait ends at the
    /// next turn end even when no report comes.
    var permissionModeAskedTurns: Int?
    /// The "Permission mode" events written for this run, bounded by
    /// `RunCoordinator.maxPermissionModeEvents`.
    var permissionModeEvents = 0
    var pendingDecision: RunImageDecision?
    /// The kept run this one continues after a restart; nil for any other run.
    var kept: KeptStart?
    /// The disk of an earlier VM of the chain to boot from: that of `kept`, or for a resume by
    /// hand the one a failed start left.
    var disk: KeptDisk?
    /// What the run does when the VM refuses the disk: the answer of an ordinary resume.
    var diskFallback: RunCoordinator.ResumeAnswer?
    /// The VM booted from `disk`, so no saved agent state goes over it.
    var tookDisk = false
    /// The agent state the run was given, or that of the kept disk it began on; its save joins by
    /// it. Nil when it is not known: the save then joins with an empty one.
    var stateBase: AgentStateBase?
    /// The mark of `kept` is on this run now.
    var markMoved = false
    /// The run is marked to keep running, so its standby clock is held; and the number of the
    /// last call that changed it.
    var keepsRunning = false
    /// The VM is about to be cut from its power without the guest's word that its disk is synced.
    var diskUnsynced = false
    var keepRunningCalls = 0
    /// What the person last chose for a run that continues a kept one. It wins over the mark that
    /// moves to this run.
    var keepChoice: (on: Bool, rule: RestartRule?)?
    /// The end has decided whether the run comes back; a mark set later would mean nothing.
    var markSettled = false
    /// Why the start of a run that continues a kept one failed, when it is tried again.
    var retryReason: String?
    /// The credential slots the run's rules name, and its copied MCP programs with the names of
    /// their variables, for `KeptRunAccess`.
    var slots: [String] = []
    var hostPrograms: [String: [String]] = [:]
    /// The agent ended by itself, or the VM stopped by itself while the agent ran.
    var endedByItself = false
    /// The agent ended with code 1 at once after it was told to continue a conversation.
    var failedContinue = false
    var warnings: [String] = []
    /// The arguments that resume an earlier run, already checked. Empty for a fresh run.
    var resumeArgs: [String] = []
    /// The run this one resumes when that run's Changes are not decided: the workspace is built
    /// from its saved copies and its change set is carried into this run (migration 11).
    var carrySource: RunID?
    /// True once the carry from `carrySource` was recorded, so the end settles it.
    var carried = false
    /// The MCP allowlist's arguments, after `modelArgs` in the argv. Empty
    /// when `run.agent.mcp.allow` is not set or the agent has no `mcpArgs`.
    var mcpArgs: [String] = []
    /// The allowlist, the hook set's settings and the policy's pins, which the managed
    /// settings file is made from at configure (`RunStartPlan`).
    var mcpAllow: [String]?
    var hookSetSettings: String?
    var managedPins = ManagedRunSettings.PolicyPins.none
    /// The MCP allowlist's file for the agent's home. Nil when not sent.
    var mcpFile: RunHomeFile?
    /// The server names the MCP file holds.
    var mcpKept: [String] = []
    /// The task text split into the agent's argument and an optional home file.
    /// Decided once, when the run is made. Nil without a prompt or when the
    var promptSplit: PromptSplit?
    /// The first run of the conversation this run goes on with, or this run: it names the task
    /// folder. Nil until the run is made.
    var taskRoot: RunID?
    /// The gateway's part of the Mac's MCP servers. The credentials are
    /// emptied once the gateway's plan holds them.
    var hostMcp = HostMcpNetwork.none
    /// What the policy pins in the managed file; `.none` when the run has no such file.
    var policyPins = ManagedRunSettings.PolicyPins.none
    /// The note when the hook did not fit; given once, when a guest of protocol 8 configures.
    var managedReportNote: String?
    /// The run asks for Sift, so an older guest gets a note.
    var wantsSift = false
    /// Why the Sift hook is in no file, when it did not fit.
    var managedSiftNote: String?
    /// The notebook text of the pair's memory links. Nil without a link.
    var memoryNotebook: (text: String, cut: Bool)?
    /// True once the copy's note was given, at start or, for a queued run, at
    /// configure.
    var memoryCopyNoted = false
    var image: RunImage?
    var vm: RunVMHandle?
    var vmStopped = false
    /// The variables that carry the gateway's placeholders. Never logged.
    var gatewayEnvironment: [String: String] = [:]
    /// What the run's sign-in way adds to the start. No secret.
    var signInStart = RunSignInStart.none
    /// The run CA certificate in PEM, empty when this setup has no gateway.
    var caCertificate = ""
    /// The gateway's message when it ended on its own.
    var gatewayStopped: String?
    var projectShare: (any RunProjectShare)?
    /// True for the per-user Desktop run: it runs a program that waits, with no
    /// credential, and its arguments are the launch's alone.
    var isDesktop = false
    /// The output of a run with nobody there; nil for any other run.
    var headlessOutput: HeadlessOutput?
    /// The run ends with its program and is never paused for being idle.
    var isTask: Bool { request.life == .task }
    /// The agent runs on pipes, with nobody to answer it.
    var isHeadless: Bool { request.interaction == .nobody }
    /// The longest the run may last, or nil.
    /// The Desktop run has `desktop.idleMinutes` and no other limit.
    var maxMinutes: Int? {
        isDesktop ? nil : RunTimeLimit.minutes(config.maxMinutes, isTask: isTask)
    }
    /// The clock of `maxMinutes`, from the program's start to the run's end.
    var timeLimit: RunTimeLimit?
    /// Why the run was paused when it reached its limit; nil when it was not.
    var pausedAtLimit: RunPauseReason?
    /// Whose ceiling of the model gateway ended the run.
    var ceilingReached = ""
    /// The daemon's own end asked this run to stop, before anybody else did.
    var stoppedByDaemon = false
    /// Who asked first for the stop of this run (record contract, section 5).
    var stopActor: EventActor?
    /// Who caused the standby change under way, for the pause or resume it brings.
    var pauseActor: EventActor?
    /// The roots of a Direct mount run of several folders, held open until the run
    /// ends.
    var directRootsShare: (any RunDirectRootsShare)?
    var terminal: RunTerminal?
    var workspace: RunWorkspaceOutcome?
    /// The secret list of a Direct mount run, made before the VM starts.
    var secretScan: SecretScan.Result?
    var outputFolder: URL?
    var reachedRunning = false
    var abort: RunEvent?
    var driveTask: Task<Void, Never>?
    var pump: Task<Void, Never>?
    var timer: Task<Void, Never>?
    var runningSince: EpochMicroseconds?
    /// The run's standby clock, from the terminal's start to the run's end.
    var standby: StandbyClock?
    /// A standby pause in progress: a wake waits for it, so it never resumes before the pause.
    var standbyPause: Task<AviaryError?, Never>?
    /// True from a standby pause that worked until the wake that ended it:
    /// only then is a wake recorded.
    var onStandby = false
    /// The last standby was a Pause by hand.
    var standbyByHand = false
    /// Wakes from standby under way.
    var standbyWakes = 0
    /// The run is ending and its VM could not be woken from standby.
    var standbyWakeFailed = false
    var banner = ""

    var startResult: Result<RunLaunch, AviaryError>?
    /// True once the result went to the waiter; the session then keeps no copy of it.
    var startResolved = false
    var startWaiter: CheckedContinuation<Result<RunLaunch, AviaryError>, Never>?
    var end: RunEnd?
    var endWaiters: [CheckedContinuation<RunEnd, Never>] = []

    init(
        id: RunID, request: StartRunRequest, project: ProjectRecordSnapshot,
        config: FrozenRunConfig, launch: RunAgentLaunch, workingFolder: String, phase: Phase,
        progress: @escaping @Sendable (RunProgress) -> Void
    ) {
        self.id = id
        self.request = request
        self.project = project
        self.config = config
        self.launch = launch
        self.workingFolder = workingFolder
        self.phase = phase
        self.progress = progress
        self.inbox = RunInbox()
    }
}

/// The part of the project record a run needs.
struct ProjectRecordSnapshot: Sendable, Equatable {
    var id: String
    var path: String
    var name: String
    /// The folder's identity when the run started.
    var volumeID: UInt64 = 0
    var fileID: UInt64 = 0
    /// The volume's UUID, which stays over a restart of the Mac; nil for a volume without one.
    var volumeUUID: String?

    /// The project's browser data scope.
    var browserScope: String {
        BrowserScopes.project(
            id: id, volumeUUID: volumeUUID, volumeID: volumeID, fileID: fileID)
    }
}
