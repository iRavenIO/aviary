import Foundation

/// Spec 13.10, table `credentials`. The secret itself is in the Keychain, never here.
public struct Credential: Sendable, Equatable, Codable {
    // Spec is silent: the id type; the credential slot name, kept as text.
    public var id: String
    public var label: String
    public var header: String
    /// For example `Bearer {secret}`.
    public var format: String
    public var hosts: [String]
    public var createdAt: EpochMicroseconds
    public var lastUsedAt: EpochMicroseconds?

    public init(
        id: String, label: String, header: String, format: String, hosts: [String],
        createdAt: EpochMicroseconds, lastUsedAt: EpochMicroseconds? = nil
    ) {
        self.id = id
        self.label = label
        self.header = header
        self.format = format
        self.hosts = hosts
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
    }
}
