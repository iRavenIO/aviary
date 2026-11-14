import Foundation

public enum ImageKind: String, Sendable, Codable, CaseIterable {
    case base, project
}

public enum ImageState: String, Sendable, Codable, CaseIterable {
    case ready, superseded, deleting
}

/// Spec 13.10, table `images`.
public struct Image: Sendable, Equatable, Codable {
    // Spec is silent: the id type. A base image uses `base_`, a project image `img_`;
    // the column is one text key, so it is kept as text.
    public var id: String
    public var kind: ImageKind
    public var baseDefinition: String?
    public var projectId: String?
    public var agentId: String?
    public var guest: GuestOS
    public var version: Int
    public var imageKey: String
    public var digest: String?
    public var baseImageId: String?
    public var configSchema: Int?
    public var configHash: String?
    public var state: ImageState
    public var current: Bool
    public var path: String
    public var sizeBytes: Int64?
    public var builtAt: EpochMicroseconds?
    public var buildId: String?
    public var manifest: RecordJSON?

    public init(
        id: String, kind: ImageKind, baseDefinition: String? = nil, projectId: String? = nil,
        agentId: String? = nil, guest: GuestOS, version: Int, imageKey: String,
        digest: String? = nil, baseImageId: String? = nil, configSchema: Int? = nil,
        configHash: String? = nil, state: ImageState, current: Bool, path: String,
        sizeBytes: Int64? = nil, builtAt: EpochMicroseconds? = nil, buildId: String? = nil,
        manifest: RecordJSON? = nil
    ) {
        self.id = id
        self.kind = kind
        self.baseDefinition = baseDefinition
        self.projectId = projectId
        self.agentId = agentId
        self.guest = guest
        self.version = version
        self.imageKey = imageKey
        self.digest = digest
        self.baseImageId = baseImageId
        self.configSchema = configSchema
        self.configHash = configHash
        self.state = state
        self.current = current
        self.path = path
        self.sizeBytes = sizeBytes
        self.builtAt = builtAt
        self.buildId = buildId
        self.manifest = manifest
    }
}
