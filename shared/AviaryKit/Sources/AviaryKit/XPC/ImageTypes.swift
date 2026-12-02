import Foundation

/// The state of an image as a screen shows it (spec 5.13 and 8.6): one of the five statuses of
/// 8.6, or In use.
///
/// Spec is silent: the name. `ImageState` already names the stored state of an `images` row
/// (`ready`, `superseded`, `deleting`), so this one is `ImageDisplayState`.
public enum ImageDisplayState: String, Sendable, Codable, CaseIterable {
    case ready
    case building
    case outdated
    case buildFailed
    case missing
    case inUse
}

/// One line of images, as `listImages` reports it (S9 of the M6 plan): the current version of a
/// base image or of a project's image for one agent.
public struct ImageSummary: Codable, Sendable, Equatable {
    public var kind: ImageKind
    public var agentId: String
    public var projectId: String?
    /// The version number. 0 when the line has no version yet (a build is running or failed).
    public var version: Int
    public var status: ImageDisplayState
    public var digest: String?
    public var sizeBytes: Int64?
    public var builtAt: EpochMicroseconds?

    public init(
        kind: ImageKind, agentId: String, projectId: String? = nil, version: Int,
        status: ImageDisplayState, digest: String? = nil, sizeBytes: Int64? = nil,
        builtAt: EpochMicroseconds? = nil
    ) {
        self.kind = kind
        self.agentId = agentId
        self.projectId = projectId
        self.version = version
        self.status = status
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.builtAt = builtAt
    }
}
