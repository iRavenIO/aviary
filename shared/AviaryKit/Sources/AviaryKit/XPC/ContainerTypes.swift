import Foundation

// The containers of a run and the Mac's container image cache (next version plan, K5).
// Protocol 43.

/// The limits of the container calls.
public enum ContainerLimits {
    /// The most log bytes one `containerLog` reply carries.
    public static let logReplyBytes = 256 * 1024
    /// The log bytes the daemon keeps per container, newest last.
    public static let logKeptBytes = 256 * 1024
    /// Spec is silent: the most containers of one run whose logs the daemon keeps at once.
    public static let logsKept = 16
    /// The most logs the guest follows at once (the guest's `ContainerLogWatches`).
    public static let logsWatched = 4
}

/// The state of a container, as the guest reported it.
public enum ContainerState: String, Codable, Sendable, Equatable, CaseIterable {
    case running
    case exited
    case created
}

/// One container of a run. Every text comes from the run's VM: show it as plain text.
public struct ContainerRow: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var image: String
    public var ports: String
    /// The Compose project, empty when none.
    public var project: String
    public var state: ContainerState
    /// -1 when there is none.
    public var exitCode: Int
    /// Unix seconds; 0 means never started.
    public var startedAt: Int

    public init(
        id: String, name: String, image: String, ports: String, project: String,
        state: ContainerState, exitCode: Int, startedAt: Int
    ) {
        self.id = id
        self.name = name
        self.image = image
        self.ports = ports
        self.project = project
        self.state = state
        self.exitCode = exitCode
        self.startedAt = startedAt
    }

    public init(_ row: GuestContainerRow) {
        self.init(
            id: row.id, name: row.name, image: row.image, ports: row.ports, project: row.project,
            state: ContainerState(rawValue: row.state.rawValue) ?? .exited,
            exitCode: row.exitCode, startedAt: row.startedAt)
    }
}

/// `containers(ContainersRequest) -> ContainersReply`.
public struct ContainersRequest: Codable, Sendable, Equatable {
    public var runId: String

    public init(runId: String) {
        self.runId = runId
    }
}

/// The last list the run's VM sent. A call keeps the list coming for about ten seconds, so a
/// client that shows it asks again every few seconds.
public struct ContainersReply: Codable, Sendable, Equatable {
    public var runId: String
    /// False when the run's image is older than containers (guest protocol below 10); the
    /// list is then empty.
    public var supported: Bool
    public var containers: [ContainerRow]
    /// When the list came, in microseconds since 1970; nil before the first list.
    public var listedAt: Int64?

    public init(runId: String, supported: Bool, containers: [ContainerRow], listedAt: Int64?) {
        self.runId = runId
        self.supported = supported
        self.containers = containers
        self.listedAt = listedAt
    }
}

/// `containerLog(ContainerLogRequest) -> ContainerLogReply`.
public struct ContainerLogRequest: Codable, Sendable, Equatable {
    public var runId: String
    /// A container of the last list.
    public var id: String
    /// The `next` of the previous reply; 0 for the start of what the daemon keeps.
    public var after: Int

    public init(runId: String, id: String, after: Int = 0) {
        self.runId = runId
        self.id = id
        self.after = after
    }
}

/// The log bytes after `after`, at most `ContainerLimits.logReplyBytes`. The bytes are the
/// container's own: show them as plain text, never through a terminal.
public struct ContainerLogReply: Codable, Sendable, Equatable {
    public var runId: String
    public var id: String
    public var supported: Bool
    public var data: Data
    /// Pass this as `after` in the next call.
    public var next: Int
    /// True when bytes after `after` are no longer kept, or the log began again: the client
    /// clears what it shows before it adds `data`.
    public var missed: Bool

    public init(runId: String, id: String, supported: Bool, data: Data, next: Int, missed: Bool) {
        self.runId = runId
        self.id = id
        self.supported = supported
        self.data = data
        self.next = next
        self.missed = missed
    }
}

/// What `containerAction` asks for.
public enum ContainerActionKind: String, Codable, Sendable, Equatable, CaseIterable {
    case start
    case stop
    case restart
    case remove
}

/// `containerAction(ContainerActionRequest) -> ContainerActionReply`. Only an id of the last
/// list is sent to the run's VM.
public struct ContainerActionRequest: Codable, Sendable, Equatable {
    public var runId: String
    public var id: String
    public var action: ContainerActionKind

    public init(runId: String, id: String, action: ContainerActionKind) {
        self.runId = runId
        self.id = id
        self.action = action
    }
}

/// The action was sent. Its outcome shows in the next list.
public struct ContainerActionReply: Codable, Sendable, Equatable {
    public var runId: String
    public var id: String
    public var action: ContainerActionKind

    public init(runId: String, id: String, action: ContainerActionKind) {
        self.runId = runId
        self.id = id
        self.action = action
    }
}

/// One image in the Mac's container image cache.
public struct ContainerImage: Codable, Sendable, Equatable {
    public var repository: String
    public var tag: String
    public var digest: String
    public var sizeBytes: Int64
    /// Microseconds since 1970.
    public var lastUsed: Int64

    public init(repository: String, tag: String, digest: String, sizeBytes: Int64, lastUsed: Int64)
    {
        self.repository = repository
        self.tag = tag
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.lastUsed = lastUsed
    }
}

/// `containerImages() -> ContainerImagesReply`.
public struct ContainerImagesReply: Codable, Sendable, Equatable {
    public var images: [ContainerImage]
    /// Every byte of the cache, shared layers counted once.
    public var totalBytes: Int64

    public init(images: [ContainerImage], totalBytes: Int64) {
        self.images = images
        self.totalBytes = totalBytes
    }
}

/// `removeContainerImage(RemoveContainerImageRequest) -> ContainerImagesReply`.
public struct RemoveContainerImageRequest: Codable, Sendable, Equatable {
    public var repository: String
    public var tag: String

    public init(repository: String, tag: String) {
        self.repository = repository
        self.tag = tag
    }
}
