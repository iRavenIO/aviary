import Foundation

/// Spec 13.10, table `projects`.
public struct Project: Sendable, Equatable, Codable {
    // Spec is silent: the id type; kept as text.
    public var id: String
    public var path: String
    public var name: String
    public var volumeId: String?
    public var fileId: String?
    public var configHash: String?
    public var configValid: Bool
    public var createdAt: EpochMicroseconds
    public var lastRunAt: EpochMicroseconds?

    public init(
        id: String, path: String, name: String, volumeId: String? = nil, fileId: String? = nil,
        configHash: String? = nil, configValid: Bool, createdAt: EpochMicroseconds,
        lastRunAt: EpochMicroseconds? = nil
    ) {
        self.id = id
        self.path = path
        self.name = name
        self.volumeId = volumeId
        self.fileId = fileId
        self.configHash = configHash
        self.configValid = configValid
        self.createdAt = createdAt
        self.lastRunAt = lastRunAt
    }
}
