import Foundation

public enum BuildTrigger: String, Sendable, Codable, CaseIterable {
    case config, base, age, manual
    case guestUpdate = "guest-update"
}

public enum BuildState: String, Sendable, Codable, CaseIterable {
    case queued, running, succeeded, failed, cancelled
    // Not in the 13.10 list (queued, running, succeeded, failed, cancelled), but spec 3.12
    // (work cut by a crash or host shutdown is Interrupted) and 8.4 ("A failed, cancelled or
    // interrupted build stops at the failing step") both name it.
    case interrupted
}

/// Spec 13.10, table `image_builds`.
public struct ImageBuild: Sendable, Equatable, Codable {
    // Spec is silent: the id type; kept as text.
    public var id: String
    public var kind: ImageKind
    public var projectId: String?
    public var agentId: String?
    public var baseDefinition: String?
    public var trigger: BuildTrigger
    public var state: BuildState
    public var imageKey: String?
    public var startedAt: EpochMicroseconds?
    public var endedAt: EpochMicroseconds?
    public var failedStep: String?
    public var logBlob: String?
    public var imageId: String?

    public init(
        id: String, kind: ImageKind, projectId: String? = nil, agentId: String? = nil,
        baseDefinition: String? = nil, trigger: BuildTrigger, state: BuildState,
        imageKey: String? = nil, startedAt: EpochMicroseconds? = nil,
        endedAt: EpochMicroseconds? = nil,
        failedStep: String? = nil, logBlob: String? = nil, imageId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.projectId = projectId
        self.agentId = agentId
        self.baseDefinition = baseDefinition
        self.trigger = trigger
        self.state = state
        self.imageKey = imageKey
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.failedStep = failedStep
        self.logBlob = logBlob
        self.imageId = imageId
    }
}
