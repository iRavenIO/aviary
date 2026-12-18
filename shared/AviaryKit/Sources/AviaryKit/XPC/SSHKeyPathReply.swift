import Foundation

/// The answer of `sshKeyPath` (desktop SSH plan, D4): where the person's private SSH key is.
public struct SSHKeyPathReply: Codable, Sendable, Equatable {
    public var path: String

    public init(path: String) { self.path = path }
}
