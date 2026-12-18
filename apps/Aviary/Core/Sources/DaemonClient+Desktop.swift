import AviaryKit
import Foundation

// MARK: Claude Desktop (desktop SSH plan, D8, protocol 45)

/// The calls of the Claude Desktop section of Settings. Tests use a fake.
public protocol DesktopClient: Sendable {
    /// The path of the person's private SSH key for the SSH gate (the daemon makes the pair
    /// when it is missing). Only the path, never a key byte.
    func sshKeyPath() async throws -> String
    /// The folders the Desktop run shares and whether the person's own list is in force.
    func desktopRoots() async throws -> DesktopRootsReply
    /// Saves the person's list; an empty list returns to the default. The daemon's refusal
    /// comes as an `AviaryError` with its message.
    func setDesktopRoots(_ roots: [String]) async throws -> DesktopRootsReply
    /// Takes one folder out of the list Claude Desktop can always change (desktop SSH plan, 9.4).
    /// It counts from the next start of the Desktop run.
    func removeDesktopWritable(_ path: String) async throws -> DesktopRootsReply
}

/// The key path and the list are reads and are tried again; a save is not.
extension LiveDaemonClient: DesktopClient {
    public func sshKeyPath() async throws -> String {
        try await perform { try await $0.sshKeyPath() }
    }

    public func desktopRoots() async throws -> DesktopRootsReply {
        try await perform { try await $0.desktopRoots() }
    }

    public func setDesktopRoots(_ roots: [String]) async throws -> DesktopRootsReply {
        try await perform(retry: false) { try await $0.setDesktopRoots(roots) }
    }

    public func removeDesktopWritable(_ path: String) async throws -> DesktopRootsReply {
        try await perform(retry: false) { try await $0.removeDesktopWritable(path) }
    }
}
