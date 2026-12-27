import Foundation

/// The run states; Queued carries its reason in the UI, not in the state.
public enum RunState: String, Sendable, Codable, CaseIterable {
    case queued, starting, running, paused, completed, failed, interrupted

    /// True for an end state, which never moves again.
    public var isEnded: Bool {
        self == .completed || self == .failed || self == .interrupted
    }

    /// The moves allowed: Queued to Starting; Starting to Running;
    /// Running to Completed; any live state to Failed or Interrupted. A run that reached Running
    /// cannot become Failed after Starting, but the VM can fail while Running, so Running may
    /// fail. Running may move to Paused and back, and a Paused run may end as
    /// Completed, Failed or Interrupted. An end state never moves again.
    public func canMove(to next: RunState) -> Bool {
        switch (self, next) {
        case (.queued, .starting), (.starting, .running), (.running, .completed):
            return true
        case (.queued, .failed), (.starting, .failed), (.running, .failed):
            return true
        case (.queued, .interrupted), (.starting, .interrupted), (.running, .interrupted):
            return true
        case (.running, .paused), (.paused, .running), (.paused, .completed),
            (.paused, .failed), (.paused, .interrupted):
            return true
        default:
            return false
        }
    }
}

/// `run.filesystem.mode`. `direct` is deferred in v1 but kept in the model.
public enum FilesystemMode: String, Sendable, Codable, CaseIterable {
    case isolated, direct
}

/// `run.network.mode`. `blocked` lets the agent reach
/// only its own model service: only the agent's own rules hold, and the DNS answers only their
/// hosts.
///
/// `agentMcp` is `blocked` plus the hosts and the Mac loopback
/// forwards of the run's MCP servers with the way `copy` or `connect`, nothing else.
public enum NetworkMode: String, Sendable, Codable, CaseIterable {
    case allowlist, open, blocked
    case agentMcp = "agent-mcp"
}

/// `run.changes.apply`. `automatic` is deferred in v1 but kept in the model.
public enum ChangeApplyMode: String, Sendable, Codable, CaseIterable {
    case manual, automatic
}

/// The change status chip.
public enum RunChangeStatus: String, Sendable, Codable, CaseIterable {
    case none, pending, partial, applied, discarded, direct
    /// The undecided changes went on in the run that resumed this one (`carriedInto`); they
    /// are no longer applied, discarded or undone here.
    case carried
}

/// `run.guest.user`: `agent`, `root`, or a declared user name. Only `agent` is
/// accepted in v1, and that is a validation matter, not a matter of this type.
public struct GuestUser: Sendable, Hashable, Codable, ExpressibleByStringLiteral {
    public static let agent = GuestUser("agent")
    public static let root = GuestUser("root")

    public let name: String

    public init(_ name: String) { self.name = name }
    public init(stringLiteral value: String) { self.name = value }

    public var isAgent: Bool { name == "agent" }
    public var isRoot: Bool { name == "root" }

    public init(from decoder: Decoder) throws {
        name = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(name)
    }
}

/// Table `runs`.
public struct Run: Sendable, Equatable, Codable {
    public var id: RunID
    public var projectId: String
    public var agentId: String
    public var agentVersion: String?
    public var vmId: VMID?
    public var state: RunState
    public var exitCode: Int?
    public var startedAt: EpochMicroseconds?
    public var endedAt: EpochMicroseconds?
    public var cwd: String
    /// Redacted before it is stored.
    public var argv: [String]
    public var imageId: AnyImageID?
    public var imageVersion: Int?
    public var imageDigest: String?
    public var profile: String
    public var filesystemMode: FilesystemMode
    public var guestUser: GuestUser
    public var guestUid: Int?
    public var guestPrivileged: Bool
    public var networkMode: NetworkMode
    /// Nil when the filesystem mode is `direct` (not applicable: only meaningful with
    /// isolated).
    public var changeApply: ChangeApplyMode?
    public var changeStatus: RunChangeStatus
    public var snapshotTaken: Bool
    public var effectiveConfig: RecordJSON?
    public var configOrigins: RecordJSON?
    public var configHash: String?
    public var coverage: RecordJSON?
    public var gapCount: Int
    public var chainHead: String?
    public var stats: RecordJSON?
    /// The name the person gave the run, or nil.
    public var title: String?
    /// Whether the run sits in the pinned section of the list.
    public var pinned: Bool
    /// The run this one resumes, or nil.
    public var resumeOf: String?
    /// The id of the agent's own session, found when its state was saved.
    public var agentSessionId: String?
    /// The run's real size on disk in bytes, its private bytes, or nil before the
    /// first measure.
    public var diskBytes: Int64?
    /// The allocated size of the run's files, shared blocks counted in full. It
    /// explains what Finder shows. Nil before the first measure.
    public var diskApparentBytes: Int64?
    /// When the size was measured, or nil.
    public var diskMeasuredAt: EpochMicroseconds?
    /// When the run's folder was cleaned up after its Changes became final, or nil.
    public var cleanedAt: EpochMicroseconds?
    /// The run is marked to stay up until the person stops it.
    public var keepRunning: Bool
    /// The stored `run.restart`, or nil for a run recorded without one.
    public var restartRule: String?
    /// Restarts counted in the window that began at `restartWindowStart`.
    public var restartCount: Int
    public var restartWindowStart: EpochMicroseconds?
    /// The run's VM disk is kept for a restart.
    public var vmDiskKept: Bool

    public init(
        id: RunID, projectId: String, agentId: String, agentVersion: String? = nil,
        vmId: VMID? = nil, state: RunState, exitCode: Int? = nil,
        startedAt: EpochMicroseconds? = nil,
        endedAt: EpochMicroseconds? = nil, cwd: String, argv: [String] = [],
        imageId: AnyImageID? = nil,
        imageVersion: Int? = nil, imageDigest: String? = nil, profile: String,
        filesystemMode: FilesystemMode, guestUser: GuestUser, guestUid: Int? = nil,
        guestPrivileged: Bool = false, networkMode: NetworkMode,
        changeApply: ChangeApplyMode? = nil,
        changeStatus: RunChangeStatus = .none, snapshotTaken: Bool = false,
        effectiveConfig: RecordJSON? = nil, configOrigins: RecordJSON? = nil,
        configHash: String? = nil, coverage: RecordJSON? = nil, gapCount: Int = 0,
        chainHead: String? = nil, stats: RecordJSON? = nil, title: String? = nil,
        pinned: Bool = false, resumeOf: String? = nil, agentSessionId: String? = nil,
        diskBytes: Int64? = nil, diskApparentBytes: Int64? = nil,
        diskMeasuredAt: EpochMicroseconds? = nil, cleanedAt: EpochMicroseconds? = nil,
        keepRunning: Bool = false, restartRule: String? = nil, restartCount: Int = 0,
        restartWindowStart: EpochMicroseconds? = nil, vmDiskKept: Bool = false
    ) {
        self.keepRunning = keepRunning
        self.restartRule = restartRule
        self.restartCount = restartCount
        self.restartWindowStart = restartWindowStart
        self.vmDiskKept = vmDiskKept
        self.id = id
        self.projectId = projectId
        self.agentId = agentId
        self.agentVersion = agentVersion
        self.vmId = vmId
        self.state = state
        self.exitCode = exitCode
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.cwd = cwd
        self.argv = argv
        self.imageId = imageId
        self.imageVersion = imageVersion
        self.imageDigest = imageDigest
        self.profile = profile
        self.filesystemMode = filesystemMode
        self.guestUser = guestUser
        self.guestUid = guestUid
        self.guestPrivileged = guestPrivileged
        self.networkMode = networkMode
        self.changeApply = changeApply
        self.changeStatus = changeStatus
        self.snapshotTaken = snapshotTaken
        self.effectiveConfig = effectiveConfig
        self.configOrigins = configOrigins
        self.configHash = configHash
        self.coverage = coverage
        self.gapCount = gapCount
        self.chainHead = chainHead
        self.stats = stats
        self.title = title
        self.pinned = pinned
        self.resumeOf = resumeOf
        self.agentSessionId = agentSessionId
        self.diskBytes = diskBytes
        self.diskApparentBytes = diskApparentBytes
        self.diskMeasuredAt = diskMeasuredAt
        self.cleanedAt = cleanedAt
    }
}
