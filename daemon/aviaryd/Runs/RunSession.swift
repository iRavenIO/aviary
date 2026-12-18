import AviaryKit
import AviaryTelemetry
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
    /// detached start (H2): no terminal exists, and none goes over XPC.
    public var terminal: FileHandle?
    /// True when a resume started nothing: `runId` is the live run of the same chain of
    /// resumes (owner's rule of 11 December 2026). No terminal; the client attaches.
    public var liveRun = false
}

/// Why a run ended Interrupted.
public enum RunInterruption: Sendable, Equatable {
    /// `stop(_:)` was called.
    case stopped
    /// The client closed its terminal. The fan-out no longer reports this (E77): a run goes on
    /// without its terminals; the case stays for relays that still report it.
    case clientClosed
    /// The daemon restarted (`recover()`).
    case daemonRestarted
    /// The run's network gateway ended on its own (ADR 0007): the run ends as a Stop does.
    case gatewayStopped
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
    /// The run's network gateway ended on its own, with its message (ADR 0007).
    case gatewayStopped(String)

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
    /// Spec is silent: how many guest messages may wait. The guest sends a handful in a run.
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
    /// The reason and the error kind the client sees (R10: exit 69 for `capacity`).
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
    /// The container frames (K5): kept apart from `inbox`, so they never count as a flood.
    let containers = RunContainers()
    /// Which container watches the clients want (K5), and the task that sends them.
    var containerDemand = ContainerDemand()
    var containerTicker: Task<Void, Never>?
    /// The last send of container watch frames; the next one waits for it.
    var containerSend: Task<Void, Never>?

    var phase: Phase
    /// Amendment C66, tier 2: the agent's permission mode as its last hook reported it, and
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
    var warnings: [String] = []
    /// The arguments that resume an earlier run, already checked (ruling E81). Empty for a fresh run.
    var resumeArgs: [String] = []
    /// The run this one resumes when that run's Changes are not decided: the workspace is built
    /// from its saved copies and its change set is carried into this run (migration 11).
    var carrySource: RunID?
    /// True once the carry from `carrySource` was recorded, so the end settles it.
    var carried = false
    /// The arguments that choose the agent's model and effort level, checked against the
    /// definition when the run was made (amendment C33). Empty when neither is set or valid.
    var modelArgs: [String] = []
    /// The MCP allowlist's arguments (amendment C46), after `modelArgs` in the argv. Empty
    /// when `run.agent.mcp.allow` is not set or the agent has no `mcpArgs`.
    var mcpArgs: [String] = []
    /// The MCP allowlist's file for the agent's home (amendment C46). Nil when not sent.
    var mcpFile: RunHomeFile?
    /// The gateway's part of the Mac's MCP servers (amendment C71). The credentials are
    /// emptied once the gateway's plan holds them.
    var hostMcp = HostMcpNetwork.none
    /// The rendered managed settings file (context plan, rulings S2, S3). Nil when the
    /// definition names none. Sent only to a guest of protocol 6 or later.
    var managedFile: RunSystemFile?
    /// Amendment C66, tier 2: `managedFile` with the `report-mode` hook, for a guest of
    /// protocol 8 or later; nil when the run has none or the hook does not fit.
    var managedFileWithReport: RunSystemFile?
    /// The note when the hook did not fit; given once, when a guest of protocol 8 configures.
    var managedReportNote: String?
    /// The notebook text of the pair's memory links (design C72). Nil without a link.
    var memoryNotebook: (text: String, cut: Bool)?
    /// True once the copy's note (design C72) was given, at start or, for a queued run, at
    /// configure.
    var memoryCopyNoted = false
    var image: RunImage?
    var vm: RunVMHandle?
    var vmStopped = false
    /// The variables that carry the gateway's placeholders. Never logged.
    var gatewayEnvironment: [String: String] = [:]
    /// What the run's sign-in way adds to the start (next version plan, F4). No secret.
    var signInStart = RunSignInStart.none
    /// The run CA certificate in PEM, empty when this setup has no gateway.
    var caCertificate = ""
    /// The gateway's message when it ended on its own (ADR 0007).
    var gatewayStopped: String?
    var projectShare: (any RunProjectShare)?
    /// True for the per-user Desktop run (task D3c): it runs a program that waits, with no
    /// credential, and its arguments are the launch's alone.
    var isDesktop = false
    /// The roots of a Direct mount run of several folders (task D3c), held open until the run
    /// ends.
    var directRootsShare: (any RunDirectRootsShare)?
    var terminal: RunTerminal?
    var workspace: RunWorkspaceOutcome?
    /// Spec 9.12 step 3: the secret list of a Direct mount run, made before the VM starts.
    var secretScan: SecretScan.Result?
    var outputFolder: URL?
    var reachedRunning = false
    var abort: RunEvent?
    var driveTask: Task<Void, Never>?
    var pump: Task<Void, Never>?
    var timer: Task<Void, Never>?
    var runningSince: EpochMicroseconds?
    /// The run's standby clock (E82), from the terminal's start to the run's end.
    var standby: StandbyClock?
    /// A standby pause in progress: a wake waits for it, so it never resumes before the pause.
    var standbyPause: Task<AviaryError?, Never>?
    /// True from a standby pause that worked until the wake that ended it (W6-D8 review L3):
    /// only then is a wake recorded.
    var onStandby = false
    /// Wakes from standby under way (review L1).
    var standbyWakes = 0
    /// The run is ending and its VM could not be woken from standby (review L2).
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
}
