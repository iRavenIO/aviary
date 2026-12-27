import Foundation

/// The answer of `sshKeyPath`: where the person's private SSH key is.
public struct SSHKeyPathReply: Codable, Sendable, Equatable {
    public var path: String

    public init(path: String) { self.path = path }
}
