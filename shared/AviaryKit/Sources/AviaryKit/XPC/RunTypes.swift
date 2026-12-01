import Foundation

/// The request of `startRun` (spec 14.1 L6060-6063): the agent, project root, working folder,
/// terminal size and environment of section 3.3, the agent's arguments, which standard streams
/// are terminals (B1), and the run-level overrides of 13.4.
public struct StartRunRequest: Codable, Sendable, Equatable {
    public var agentId: String
    public var projectRoot: String
    public var workingFolder: String
    public var columns: Int
    public var rows: Int
    public var term: String
    public var environment: [String: String]
    public var arguments: [String]
    public var stdin: StreamKind
    public var stdout: StreamKind
    public var stderr: StreamKind

    // The run-level overrides of 13.4, named as in spec 14.1. Nil means "not overridden".
    public var profile: String?
    public var filesystemMode: FilesystemMode?
    public var guestUser: GuestUser?
    public var networkMode: NetworkMode?
    public var allow: [String]?
    public var changeApply: ChangeApplyMode?
    public var vmProfile: String?
    public var cpus: Int?
    /// Spec is silent: the type of `memory`; the configuration holds it as a string (`4GiB`).
    public var memory: String?
    public var imageVersion: Int?
    public var waitForImage: Bool?

    public init(
        agentId: String, projectRoot: String, workingFolder: String,
        columns: Int = 80, rows: Int = 24, term: String = "xterm-256color",
        environment: [String: String] = [:], arguments: [String] = [],
        stdin: StreamKind = .tty, stdout: StreamKind = .tty, stderr: StreamKind = .tty,
        profile: String? = nil, filesystemMode: FilesystemMode? = nil,
        guestUser: GuestUser? = nil, networkMode: NetworkMode? = nil, allow: [String]? = nil,
        changeApply: ChangeApplyMode? = nil, vmProfile: String? = nil, cpus: Int? = nil,
        memory: String? = nil, imageVersion: Int? = nil, waitForImage: Bool? = nil
    ) {
        self.agentId = agentId
        self.projectRoot = projectRoot
        self.workingFolder = workingFolder
        self.columns = columns
        self.rows = rows
        self.term = term
        self.environment = environment
        self.arguments = arguments
        self.stdin = stdin
        self.stdout = stdout
        self.stderr = stderr
        self.profile = profile
        self.filesystemMode = filesystemMode
        self.guestUser = guestUser
        self.networkMode = networkMode
        self.allow = allow
        self.changeApply = changeApply
        self.vmProfile = vmProfile
        self.cpus = cpus
        self.memory = memory
        self.imageVersion = imageVersion
        self.waitForImage = waitForImage
    }
}

/// The reply of `startRun`: run id, banner text and warnings. The terminal travels beside it
/// as a `FileHandle`.
public struct StartRunReply: Codable, Sendable, Equatable {
    public var runId: String
    public var banner: String
    public var warnings: [String]
    /// Whether the terminal filter is on for this run (`security.terminalFilter`). Nil, from an
    /// older daemon, means on.
    public var terminalFilter: Bool?

    public init(
        runId: String, banner: String = "", warnings: [String] = [], terminalFilter: Bool? = nil
    ) {
        self.runId = runId
        self.banner = banner
        self.warnings = warnings
        self.terminalFilter = terminalFilter
    }
}

extension AviaryError {
    /// The message of the refusal a daemon gives while it stops. Spec is silent: the error codes
    /// are a closed list, so the CLI knows this refusal (exit 75) by code and this text.
    public static let daemonStoppingMessage = "The Aviary daemon is stopping. Try again later."

    /// The refusal of a `startRun` that arrives while the daemon stops.
    public static var daemonStopping: AviaryError {
        AviaryError(.invalidState, message: daemonStoppingMessage)
    }

    /// Whether this is the refusal of a daemon that is stopping.
    public var isDaemonStopping: Bool {
        code == .invalidState && message == Self.daemonStoppingMessage
    }
}

/// One line of progress for a Queued run, sent through the `RunProgressSink`.
public struct RunProgress: Codable, Sendable, Equatable {
    public var runId: String?
    public var text: String

    public init(runId: String? = nil, text: String) {
        self.runId = runId
        self.text = text
    }
}

/// What `listRuns` and `getRun` return for one run.
public struct RunSummary: Codable, Sendable, Equatable {
    public var id: String
    public var projectId: String
    public var agentId: String
    public var state: RunState
    public var exitCode: Int?
    public var startedAt: EpochMicroseconds?
    public var endedAt: EpochMicroseconds?
    public var cwd: String
    public var profile: String
    /// The absolute path of `runs/<run-id>/workspace/` when that folder exists, else nil.
    public var outputFolder: String?

    public init(
        id: String, projectId: String, agentId: String, state: RunState, exitCode: Int? = nil,
        startedAt: EpochMicroseconds? = nil, endedAt: EpochMicroseconds? = nil,
        cwd: String, profile: String, outputFolder: String? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.agentId = agentId
        self.state = state
        self.exitCode = exitCode
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.cwd = cwd
        self.profile = profile
        self.outputFolder = outputFolder
    }
}

/// The filter and page of `listRuns`. Spec is silent: the fields; these are the plainest.
public struct RunListRequest: Codable, Sendable, Equatable {
    public var projectId: String?
    public var states: [RunState]?
    public var limit: Int
    public var offset: Int

    public init(
        projectId: String? = nil, states: [RunState]? = nil, limit: Int = 50, offset: Int = 0
    ) {
        self.projectId = projectId
        self.states = states
        self.limit = limit
        self.offset = offset
    }
}

/// Whether one of the agent's standard streams is a terminal on the Mac or a pipe (B1). Same
/// two values as the guest's `StreamKind`, which is not `Codable`.
public enum StreamKind: String, Codable, Sendable, Equatable, CaseIterable {
    case tty
    case pipe
}
