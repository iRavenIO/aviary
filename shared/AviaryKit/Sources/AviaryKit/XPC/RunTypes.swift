import Foundation

/// The request of `startRun`: the agent, project root, working folder,
/// terminal size and environment, the agent's arguments, which standard streams
/// are terminals, and the run-level overrides of 13.4.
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

    // The run-level overrides of 13.4, named. Nil means "not overridden".
    public var profile: String?
    public var filesystemMode: FilesystemMode?
    public var guestUser: GuestUser?
    public var networkMode: NetworkMode?
    public var allow: [String]?
    public var changeApply: ChangeApplyMode?
    public var vmProfile: String?
    public var cpus: Int?
    /// The type of `memory`; the configuration holds it as a string (`4GiB`).
    public var memory: String?
    public var imageVersion: Int?
    public var waitForImage: Bool?
    /// `aviary run --no-saved-state`: true restores nothing, saves nothing and
    /// leaves the stored state as it is. Nil and false keep the agent's state.
    public var noSavedState: Bool?
    /// True starts the run with no terminal (120 x 40); clients attach later with
    /// `attachRun`. Nil and false give the caller the first terminal as before.
    public var detached: Bool?
    /// The id of an ended run of the same project and agent to resume. The daemon checks
    /// it and refuses a run that cannot be resumed. Nil starts a fresh run. A daemon that does
    /// not know the field ignores it.
    public var resumeOf: String?
    /// `run.filesystem.volumes` for this run: absolute Mac paths, at most 8. It
    /// replaces the project's list. Nil leaves the list of the files. Protocol 16.
    public var volumes: [String]?
    /// `run.agent.model` for this run only. Nil leaves the files'.
    public var model: String?
    /// `run.agent.effort` for this run only. Nil leaves the files'.
    public var effort: String?
    /// `run.ports` for this run: `guestPort` or `macPort:guestPort`, at most
    /// 16, no Mac port below 1024. It replaces the project's list. Nil leaves the files'.
    /// Protocol 17.
    public var ports: [String]?
    /// `run.network.deny` at the run level: host patterns, added to the other
    /// levels' (a union). Nil adds none. Protocol 17.
    public var deny: [String]?
    /// `run.network.blockAddresses` at the run level: addresses or CIDR ranges,
    /// added to the other levels' (a union). Nil adds none. Protocol 17.
    public var blockAddresses: [String]?
    /// `run.network.blockCountries` at the run level: ISO 3166 two-letter codes. It
    /// replaces the lower levels' list, so an empty list lifts the default `KP`. Nil leaves the
    /// files'. Protocol 17.
    public var blockCountries: [String]?
    /// `run.network.tlsPassthrough` at the run level (the bypass list): host
    /// patterns, added to the other levels' (a union). Nil adds none. Protocol 17.
    public var bypass: [String]?
    /// `run.agent.mcp.allow` for this run only: MCP server names of the
    /// project's `.mcp.json` (`ProjectSettingLimits.isMcpServerName`, at most
    /// `ProjectSettingLimits.maxMcpServers`). It replaces the project's list; an empty list
    /// means no server. Nil leaves the files'. Protocol 20.
    public var mcpAllow: [String]?
    /// `run.agent.signIn` for this run only: the id of a sign-in way of the
    /// agent's definition. The daemon refuses an id the definition does not name. Nil leaves
    /// the files'. Protocol 21.
    public var signIn: String?
    /// The golden image to run on, by tag: the newest ready
    /// version of that tag for the project and agent. Nil leaves the stored choice. A tag that
    /// breaks the tag rule fails the decode. Protocol 26.
    public var imageTag: CustomImageTag?
    /// The task text as its own field, so the daemon can tell it apart from
    /// the agent's other arguments and the advisor may read it on this Mac (grant P4). A text
    /// over `RunPrompt.maxBytes`, empty or with a NUL fails the decode. Nil: no prompt, and a
    /// request of an older client. Protocol 32.
    public var prompt: RunPrompt?
    /// True gives the run the SSH gate: the daemon sends the person's
    /// public key to a guest that has the gate. Nil and false: no gate, and a request of an
    /// older client. Protocol 45.
    public var ssh: Bool?
    /// Several Mac folders shared with Direct mount, each shown in the VM at its own Mac path. A separate field from the single-root Direct run: a run with
    /// `directRoots` is a Direct run of several roots (so `filesystemMode` `direct` is implied)
    /// and has no single project copy and no volumes. The single-root path
    /// (`filesystemMode` `direct` with `projectRoot`) is unchanged. Absolute Mac paths, at most
    /// 32; the daemon checks each before the VM boots. Nil: not a multi-root run, and a request
    /// of an older client.
    public var directRoots: [String]?
    /// Where the run's browser sign-ins live: `run`, `project` or
    /// `all`. Nil is `project`, as for a client that does not choose. The daemon refuses any
    /// other text before a run exists.
    public var browserScope: String?
    /// `run.keepRunning` for this run. Nil leaves the files'. Protocol 53.
    public var keepRunning: Bool?
    /// `run.restart` for this run, as text (`restartRule` reads it). Nil leaves the files'.
    /// Protocol 53.
    public var restart: String?
    /// `restart` as a rule; nil when it is not set or not known to this version.
    public var restartRule: RestartRule? { restart.flatMap(RestartRule.init(rawValue:)) }
    /// Who can answer the agent. Nil means `terminal`, and a request of an
    /// older client. An unknown word fails the decode. Protocol 55.
    public var interaction: RunInteraction?
    /// How long the run lives. Nil means `session`, and a request of an older client.
    /// An unknown word fails the decode. Protocol 55.
    public var life: RunLife?
    /// The run is on a cluster. Nil: on this Mac. Protocol 70.
    public var place: StartRunPlace?

    public init(
        agentId: String, projectRoot: String, workingFolder: String,
        columns: Int = 80, rows: Int = 24, term: String = "xterm-256color",
        environment: [String: String] = [:], arguments: [String] = [],
        stdin: StreamKind = .tty, stdout: StreamKind = .tty, stderr: StreamKind = .tty,
        profile: String? = nil, filesystemMode: FilesystemMode? = nil,
        guestUser: GuestUser? = nil, networkMode: NetworkMode? = nil, allow: [String]? = nil,
        changeApply: ChangeApplyMode? = nil, vmProfile: String? = nil, cpus: Int? = nil,
        memory: String? = nil, imageVersion: Int? = nil, waitForImage: Bool? = nil,
        noSavedState: Bool? = nil, detached: Bool? = nil, resumeOf: String? = nil,
        volumes: [String]? = nil, model: String? = nil, effort: String? = nil,
        ports: [String]? = nil, deny: [String]? = nil, blockAddresses: [String]? = nil,
        blockCountries: [String]? = nil, bypass: [String]? = nil,
        mcpAllow: [String]? = nil, signIn: String? = nil,
        imageTag: CustomImageTag? = nil, prompt: RunPrompt? = nil, ssh: Bool? = nil,
        directRoots: [String]? = nil, browserScope: String? = nil,
        keepRunning: Bool? = nil, restart: RestartRule? = nil,
        interaction: RunInteraction? = nil, life: RunLife? = nil, place: StartRunPlace? = nil
    ) {
        self.place = place
        self.interaction = interaction
        self.life = life
        self.keepRunning = keepRunning
        self.restart = restart?.rawValue
        self.browserScope = browserScope
        self.directRoots = directRoots
        self.ssh = ssh
        self.imageTag = imageTag
        self.prompt = prompt
        self.mcpAllow = mcpAllow
        self.signIn = signIn
        self.ports = ports
        self.deny = deny
        self.blockAddresses = blockAddresses
        self.blockCountries = blockCountries
        self.bypass = bypass
        self.volumes = volumes
        self.model = model
        self.effort = effort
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
        self.noSavedState = noSavedState
        self.detached = detached
        self.resumeOf = resumeOf
    }
}

/// Who can answer the agent of a run.
public enum RunInteraction: String, Codable, Sendable, Equatable, CaseIterable {
    /// A person at a terminal, now or later.
    case terminal
    /// Nobody: the agent runs on pipes with its input closed. The case is not called `none`,
    /// which Swift reads as nil on an optional.
    case nobody = "none"
}

/// How long a run lives.
public enum RunLife: String, Codable, Sendable, Equatable, CaseIterable {
    /// Until it is stopped.
    case session
    /// Until its program exits. It never goes on standby and is never kept running.
    case task
}

/// Why a run ended.
public enum RunEndReason: String, Codable, Sendable, Equatable, CaseIterable {
    /// The program ended by itself, with any status or signal.
    case exited
    /// Somebody stopped the run.
    case stopped
    /// The daemon stopped the run because it ended itself, for example for an update.
    case daemonStopped = "daemon-stopped"
    case clientClosed = "client-closed"
    /// The daemon ended without ending the run; its result was lost.
    case daemonRestarted = "daemon-restarted"
    case gatewayStopped = "gateway-stopped"
    /// The run reached `run.maxMinutes`.
    case timeLimit = "time-limit"
    /// The run reached `run.maxModelCalls`.
    case modelCallLimit = "model-call-limit"
    /// The model gateway of `run.agent.modelGateway.address` lets the run cost no more.
    case modelGatewayCeiling = "model-gateway-ceiling"
    /// The run could not start or could not go on.
    case failed
    /// The run was interrupted and stored no reason.
    case interrupted
}

/// How a run ended and what its program said, stored with the run.
public struct RunResult: Codable, Sendable, Equatable {
    /// The program's exit status, or 128 plus the signal that ended it. Nil when it is not known.
    public var exitStatus: Int?
    /// The signal that ended the program. Nil when none did.
    public var signal: Int?
    public var endReason: RunEndReason
    /// The program's last message, cut at `maxMessageBytes`. Untrusted text. Nil for a run with a
    /// terminal, and when the output held none.
    public var lastMessage: String?
    /// The program itself called the result an error.
    public var isError: Bool
    /// How many tool calls were refused. Nil when the program's output does not say.
    public var refusedToolCalls: Int?
    /// The program's own error message when its result form has one, else the end of its error
    /// output: at most `maxErrorTailBytes`, without escape sequences and control characters. Only for a program that failed and left no message.
    /// Untrusted text.
    public var errorTail: String?
    /// The bytes of standard output and of error output that were not kept.
    public var droppedOutputBytes: Int64
    public var droppedErrorBytes: Int64
    /// The last message was longer than `maxMessageBytes` and lost its end. Nil when it is whole,
    /// and in a result without the key. Protocol 56.
    public var messageCut: Bool?
    /// What the program called its result is not known, so `isError` says nothing: its output was
    /// cut and could not be read, or its result could not be stored. Nil when it is known, and in a
    /// result without the key. Protocol 56.
    public var isUnknown: Bool?

    /// The longest last message, in bytes.
    public static let maxMessageBytes = 256 << 10
    /// The longest `errorTail`, in bytes.
    public static let maxErrorTailBytes = 2 << 10

    public init(
        exitStatus: Int? = nil, signal: Int? = nil, endReason: RunEndReason,
        lastMessage: String? = nil, isError: Bool = false, refusedToolCalls: Int? = nil,
        errorTail: String? = nil, droppedOutputBytes: Int64 = 0, droppedErrorBytes: Int64 = 0,
        messageCut: Bool? = nil, isUnknown: Bool? = nil
    ) {
        self.messageCut = messageCut
        self.isUnknown = isUnknown
        self.exitStatus = exitStatus
        self.signal = signal
        self.endReason = endReason
        self.lastMessage = lastMessage
        self.isError = isError
        self.refusedToolCalls = refusedToolCalls
        self.errorTail = errorTail
        self.droppedOutputBytes = droppedOutputBytes
        self.droppedErrorBytes = droppedErrorBytes
    }
}

/// The reply of `runResult`. Protocol 55.
public struct RunResultReply: Codable, Sendable, Equatable {
    public var runId: String
    /// An end state: a run that has not ended has no result.
    public var state: RunState
    public var result: RunResult
    /// Why the run failed or was interrupted, as the daemon stored it. It can carry words of the
    /// guest, so it is untrusted text. Nil when no reason is stored. Protocol 56.
    public var failureReason: String?

    public init(
        runId: String, state: RunState, result: RunResult, failureReason: String? = nil
    ) {
        self.failureReason = failureReason
        self.runId = runId
        self.state = state
        self.result = result
    }
}

/// The task text of a start request. Checked when made and when decoded: 1 to
/// `maxBytes` bytes of UTF-8 and no NUL, so no request carries a larger one out of a decode.
/// The text may start with `-`; the daemon passes it as the definition's `launch.promptArgs`
/// say, never as an option.
public struct RunPrompt: Sendable, Hashable, Codable {
    /// The longest prompt, in bytes. 64 KiB, far above a typed task and well
    /// below the daemon's request limit of 1 MiB.
    public static let maxBytes = 64 << 10

    /// The refusal of a prompt the rule refuses. It does not repeat the text.
    public static let ruleMessage =
        "The prompt must be 1 to 65536 bytes and hold no NUL character."

    public let text: String

    /// Nil for a text the rule refuses.
    public init?(_ text: String) {
        guard Self.isValid(text) else { return nil }
        self.text = text
    }

    /// Throws `.configInvalid` with `ruleMessage` for a text the rule refuses.
    public static func parse(_ text: String) throws(AviaryError) -> RunPrompt {
        guard let prompt = RunPrompt(text) else {
            throw AviaryError(.configInvalid, message: ruleMessage)
        }
        return prompt
    }

    /// True when `text` is 1 to `maxBytes` bytes and holds no NUL.
    public static func isValid(_ text: String) -> Bool {
        let count = text.utf8.count
        return (1...maxBytes).contains(count) && !text.utf8.contains(0)
    }

    public init(from decoder: Decoder) throws {
        text = try Self.parse(decoder.singleValueContainer().decode(String.self)).text
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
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
    /// True when a resume started nothing because a run of the same chain of resumes is still
    /// live: `runId` is that live run, there is
    /// no terminal, and the client attaches to it. Nil, from an older daemon, means false.
    public var liveRun: Bool?

    public init(
        runId: String, banner: String = "", warnings: [String] = [], terminalFilter: Bool? = nil,
        liveRun: Bool? = nil
    ) {
        self.runId = runId
        self.banner = banner
        self.warnings = warnings
        self.terminalFilter = terminalFilter
        self.liveRun = liveRun
    }
}

extension AviaryError {
    /// The message of the refusal a daemon gives while it stops. The error codes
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
    /// Notes about the restore and the save of the agent's state, printed by `aviary run` and `aviary attach` before the result line. At most
    /// `maxNotes` notes of at most `maxNoteBytes` bytes each; longer lists and notes are cut,
    /// when made and when decoded. A reply without the key (an older daemon) has none.
    public var notes: [String] {
        didSet { notes = Self.boundedNotes(notes) }
    }
    /// True while a run recorded Running or Paused is ending: its Stop has begun, or its end
    /// work (the save of the agent's state, the stop of the VM) is in progress. A terminal cut
    /// then waits for the final state. Nil in a reply without the key (an older daemon).
    public var ending: Bool?
    /// The name the person gave the run. Nil when none, and in a reply without the
    /// key (an older daemon).
    public var title: String?
    /// Whether the run is pinned. Nil in a reply without the key.
    public var pinned: Bool?
    /// The run's real size on disk in bytes, its private bytes. Nil before the
    /// first measure, and in a reply without the key (an older daemon).
    public var diskBytes: Int64?
    /// The allocated size, shared blocks counted in full. Nil as `diskBytes`.
    public var diskApparentBytes: Int64?
    /// When the size was measured. Nil as `diskBytes`.
    public var diskMeasuredAt: EpochMicroseconds?
    /// When the run's folder was cleaned up. Nil when it was not, and in a reply
    /// without the key.
    public var cleanedAt: EpochMicroseconds?
    /// What Sift left out, in the reply of `getRun` only. Nil for an agent with
    /// no Sift, and in a reply without the key (an older daemon).
    public var sift: RunSiftSummary?
    /// True while a run recorded Paused is on standby: idle, or paused by hand. A
    /// frame from a terminal, an attach or a Stop wakes it. False while it is paused only for
    /// the Mac's sleep or low disk space. Nil for a run that is not Paused, and in a reply
    /// without the key (an older daemon). Protocol 11.
    public var standby: Bool?
    /// The id of the run this one resumed, from the stored run. Nil
    /// for a run that resumed none, and in a reply without the key (an older daemon).
    /// Protocol 27.
    public var resumeOf: String?
    /// The run's network mode now: the mode of the last live switch, else the
    /// mode the run started with. Nil in a reply without the key (an older daemon).
    /// Protocol 28.
    public var networkMode: NetworkMode?
    /// The permission mode the agent started with, recorded at launch. It is
    /// not the agent's live mode: the agent can change its own mode (shift+tab). Nil for a run
    /// recorded before protocol 29, and in a reply without the key. Protocol 29.
    public var startPermissionMode: AgentPermissionMode?
    /// The agent's live permission mode as its last hook reported it.
    /// Nil when no report came: an agent without the hook, a guest older than protocol 8, a
    /// run that is not Running, or a reply without the key. Protocol 36.
    public var permissionMode: AgentLiveMode?
    /// The mode a live set asked for with shift+tab and that no report has confirmed yet. Nil
    /// when none waits. Protocol 36.
    public var permissionModeAsked: AgentLiveMode?
    /// Why the daemon would refuse to resume this ended run now: the same message a
    /// resume would get. Nil when it can be resumed, for a run that has not ended, and in a
    /// reply without the key (an older daemon). Protocol 37.
    public var resumeRefusal: String?
    /// The hash of the run's last chained event. Nil for a run with
    /// no chain: one from before the chain, and one that has no event yet. The app shows a
    /// `legacy` tag for an ended run with none. Nil in a reply without the key.
    public var chainHead: String?
    /// Whether the run is marked to stay up. Nil in a reply without the key.
    /// Protocol 53.
    public var keepRunning: Bool?
    /// The stored restart rule. Nil for a run without one, for a rule this version does not
    /// know, and in a reply without the key. Protocol 53.
    public var restartRule: RestartRule?
    /// Who can answer the agent. `nobody`: the agent's input is closed, so nothing typed
    /// reaches it. Nil in a reply without the key, and for a word this version does not know.
    /// Protocol 56.
    public var interaction: RunInteraction?
    /// How long the run lives. A `task` is never paused by hand. Nil as `interaction`.
    /// Protocol 56.
    public var life: RunLife?
    /// Why a Paused run is paused, in the reply of `getRun` only. Nil for a run that is not
    /// Paused, for a reason not known, and in a reply without the key. Protocol 56.
    public var pauseReason: RunPauseReason?
    /// Why an ended run ended. Nil for a run of an older version, in a reply without the key, and
    /// for a word this version does not know.
    public var endReason: RunEndReason?
    /// Set for a run on a cluster. Nil: on this Mac, and in a reply without the key. Protocol 70.
    public var place: RunPlaceState?

    /// The bounds of `notes`: 8 and 512.
    public static let maxNotes = 8
    public static let maxNoteBytes = 512

    public init(
        id: String, projectId: String, agentId: String, state: RunState, exitCode: Int? = nil,
        startedAt: EpochMicroseconds? = nil, endedAt: EpochMicroseconds? = nil,
        cwd: String, profile: String, outputFolder: String? = nil, notes: [String] = [],
        ending: Bool? = nil, title: String? = nil, pinned: Bool? = nil,
        diskBytes: Int64? = nil, diskApparentBytes: Int64? = nil,
        diskMeasuredAt: EpochMicroseconds? = nil, cleanedAt: EpochMicroseconds? = nil,
        standby: Bool? = nil, resumeOf: String? = nil, networkMode: NetworkMode? = nil,
        startPermissionMode: AgentPermissionMode? = nil, permissionMode: AgentLiveMode? = nil,
        permissionModeAsked: AgentLiveMode? = nil, resumeRefusal: String? = nil,
        chainHead: String? = nil, keepRunning: Bool? = nil, restartRule: RestartRule? = nil,
        interaction: RunInteraction? = nil, life: RunLife? = nil,
        pauseReason: RunPauseReason? = nil, endReason: RunEndReason? = nil,
        place: RunPlaceState? = nil
    ) {
        self.place = place
        self.interaction = interaction
        self.life = life
        self.pauseReason = pauseReason
        self.endReason = endReason
        self.keepRunning = keepRunning
        self.restartRule = restartRule
        self.resumeRefusal = resumeRefusal
        self.chainHead = chainHead
        self.startPermissionMode = startPermissionMode
        self.permissionMode = permissionMode
        self.permissionModeAsked = permissionModeAsked
        self.standby = standby
        self.resumeOf = resumeOf
        self.networkMode = networkMode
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
        self.notes = Self.boundedNotes(notes)
        self.ending = ending
        self.title = title
        self.pinned = pinned
        self.diskBytes = diskBytes
        self.diskApparentBytes = diskApparentBytes
        self.diskMeasuredAt = diskMeasuredAt
        self.cleanedAt = cleanedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectId, agentId, state, exitCode, startedAt, endedAt, cwd, profile
        case outputFolder, notes, ending, title, pinned
        case diskBytes, diskApparentBytes, diskMeasuredAt, cleanedAt, standby
        case resumeOf, networkMode, startPermissionMode, permissionMode, permissionModeAsked
        case resumeRefusal, chainHead, sift, keepRunning, restartRule
        case interaction, life, pauseReason, endReason, place
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        projectId = try c.decode(String.self, forKey: .projectId)
        agentId = try c.decode(String.self, forKey: .agentId)
        state = try c.decode(RunState.self, forKey: .state)
        exitCode = try c.decodeIfPresent(Int.self, forKey: .exitCode)
        startedAt = try c.decodeIfPresent(EpochMicroseconds.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(EpochMicroseconds.self, forKey: .endedAt)
        cwd = try c.decode(String.self, forKey: .cwd)
        profile = try c.decode(String.self, forKey: .profile)
        outputFolder = try c.decodeIfPresent(String.self, forKey: .outputFolder)
        notes = Self.boundedNotes(try c.decodeIfPresent([String].self, forKey: .notes) ?? [])
        ending = try c.decodeIfPresent(Bool.self, forKey: .ending)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned)
        diskBytes = try c.decodeIfPresent(Int64.self, forKey: .diskBytes)
        diskApparentBytes = try c.decodeIfPresent(Int64.self, forKey: .diskApparentBytes)
        diskMeasuredAt = try c.decodeIfPresent(EpochMicroseconds.self, forKey: .diskMeasuredAt)
        cleanedAt = try c.decodeIfPresent(EpochMicroseconds.self, forKey: .cleanedAt)
        standby = try c.decodeIfPresent(Bool.self, forKey: .standby)
        resumeOf = try c.decodeIfPresent(String.self, forKey: .resumeOf)
        // A mode this version does not know reads as absent, so the summary still decodes.
        networkMode = (try? c.decodeIfPresent(NetworkMode.self, forKey: .networkMode)) ?? nil
        // As `networkMode`: a mode this version does not know reads as absent.
        startPermissionMode =
            (try? c.decodeIfPresent(AgentPermissionMode.self, forKey: .startPermissionMode)) ?? nil
        permissionMode =
            (try? c.decodeIfPresent(AgentLiveMode.self, forKey: .permissionMode)) ?? nil
        permissionModeAsked =
            (try? c.decodeIfPresent(AgentLiveMode.self, forKey: .permissionModeAsked)) ?? nil
        resumeRefusal = try c.decodeIfPresent(String.self, forKey: .resumeRefusal)
        chainHead = try c.decodeIfPresent(String.self, forKey: .chainHead)
        // A part this version cannot read is left out, so the summary still decodes.
        sift = (try? c.decodeIfPresent(RunSiftSummary.self, forKey: .sift)) ?? nil
        keepRunning = try c.decodeIfPresent(Bool.self, forKey: .keepRunning)
        restartRule = (try? c.decodeIfPresent(RestartRule.self, forKey: .restartRule)) ?? nil
        interaction = (try? c.decodeIfPresent(RunInteraction.self, forKey: .interaction)) ?? nil
        life = (try? c.decodeIfPresent(RunLife.self, forKey: .life)) ?? nil
        pauseReason = (try? c.decodeIfPresent(RunPauseReason.self, forKey: .pauseReason)) ?? nil
        endReason =
            (try? c.decodeIfPresent(RunEndReason.self, forKey: .endReason)) ?? nil
        place = try c.decodeIfPresent(RunPlaceState.self, forKey: .place)
    }

    /// At most `maxNotes` notes: the first `maxNotes - 1` and the last one, which is often the
    /// note about the save. Each is cut to at most `maxNoteBytes` bytes
    /// of UTF-8 on a character boundary.
    public static func boundedNotes(_ notes: [String]) -> [String] {
        let kept =
            notes.count > maxNotes
            ? notes.prefix(maxNotes - 1) + [notes[notes.count - 1]] : notes[...]
        return kept.map { note in
            guard note.utf8.count > maxNoteBytes else { return note }
            var kept = ""
            var bytes = 0
            for character in note {
                let size = character.utf8.count
                if bytes + size > maxNoteBytes { break }
                kept.append(character)
                bytes += size
            }
            return kept
        }
    }
}

/// Why a run recorded Paused is paused.
public enum RunPauseReason: String, Codable, Sendable, Equatable, CaseIterable {
    /// The Mac has too little free disk space.
    case lowDisk = "low-disk"
    /// The Mac sleeps.
    case macSleep = "mac-sleep"
    /// The run was idle, or a person paused it.
    case standby

    /// The reason as words after "paused: ".
    public var words: String {
        switch self {
        case .lowDisk: "the Mac has too little free disk space"
        case .macSleep: "the Mac sleeps"
        case .standby: "the run is on standby"
        }
    }
}

/// When a run marked to keep running comes back (`run.restart`).
public enum RestartRule: String, Codable, Sendable, Equatable, CaseIterable {
    /// After a restart of the Mac or the daemon.
    case afterRestart = "after-restart"
    /// Also after the agent exits or the VM crashes.
    case always
    case never
}

/// `setKeepRunning`: marks a live run to stay up, or takes the mark off. `rule` is text, so
/// the daemon can refuse one it does not know; nil keeps the stored rule.
public struct SetKeepRunningRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var on: Bool
    public var rule: String?

    public init(runId: String, on: Bool, rule: String? = nil) {
        self.runId = runId
        self.on = on
        self.rule = rule
    }
}

/// The reply of `runDiskUse`: the size just measured and stored. Protocol 10.
public struct RunDiskUseReply: Codable, Sendable, Equatable {
    public var runId: String
    /// The private bytes: what deleting the run gives back.
    public var diskBytes: Int64
    /// The allocated bytes, shared blocks counted in full.
    public var diskApparentBytes: Int64
    public var measuredAt: EpochMicroseconds

    public init(
        runId: String, diskBytes: Int64, diskApparentBytes: Int64, measuredAt: EpochMicroseconds
    ) {
        self.runId = runId
        self.diskBytes = diskBytes
        self.diskApparentBytes = diskApparentBytes
        self.measuredAt = measuredAt
    }
}

/// What `setRunLabel` changes. `title` nil leaves the title unless `clearTitle` is
/// true. An empty title, after cleaning, clears it. `pinned` nil leaves the pin.
public struct SetRunLabelRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var title: String?
    public var clearTitle: Bool
    public var pinned: Bool?

    public init(runId: String, title: String? = nil, clearTitle: Bool = false, pinned: Bool? = nil)
    {
        self.runId = runId
        self.title = title
        self.clearTitle = clearTitle
        self.pinned = pinned
    }

    /// The longest title, in characters.
    public static let maxTitleCharacters = 200

    /// The title as stored: control characters removed, trimmed, cut to 200 characters. Nil
    /// when nothing is left.
    public static func cleanTitle(_ text: String) -> String? {
        let kept = String(
            String.UnicodeScalarView(
                text.unicodeScalars.filter { !$0.properties.generalCategory.isControl }))
        let trimmed = kept.trimmingCharacters(in: .whitespacesAndNewlines)
        let cut = String(trimmed.prefix(maxTitleCharacters))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cut.isEmpty ? nil : cut
    }
}

extension Unicode.GeneralCategory {
    fileprivate var isControl: Bool {
        self == .control || self == .format || self == .lineSeparator
            || self == .paragraphSeparator
    }
}

/// The filter and page of `listRuns`. The fields; these are the plainest.
public struct RunListRequest: Codable, Sendable, Equatable {
    public var projectId: String?
    public var states: [RunState]?
    /// Only runs that are marked to keep running (true) or only the others (false). Nil gives both.
    public var keepRunning: Bool?
    public var limit: Int
    public var offset: Int

    public init(
        projectId: String? = nil, states: [RunState]? = nil, keepRunning: Bool? = nil,
        limit: Int = 50, offset: Int = 0
    ) {
        self.projectId = projectId
        self.states = states
        self.keepRunning = keepRunning
        self.limit = limit
        self.offset = offset
    }
}

/// Whether one of the agent's standard streams is a terminal on the Mac or a pipe. Same
/// two values as the guest's `StreamKind`, which is not `Codable`.
public enum StreamKind: String, Codable, Sendable, Equatable, CaseIterable {
    case tty
    case pipe
}
