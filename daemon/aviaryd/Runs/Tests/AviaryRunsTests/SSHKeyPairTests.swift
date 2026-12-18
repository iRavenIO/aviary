import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The person's SSH key pair (desktop SSH plan, D3b). The key maker is a fake, so no test needs
/// `ssh-keygen`.
@Suite struct SSHKeyPairTests {
    static let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest aviary"

    final class Counter: Sendable {
        let made = Mutex(0)
    }

    private func temp() -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-ssh-\(UUID().uuidString)").path
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func fake(_ counter: Counter, pub: String = SSHKeyPairTests.line)
        -> SSHKeyPair.Generator
    {
        { path throws(AviaryError) in
            counter.made.withLock { $0 += 1 }
            FileManager.default.createFile(
                atPath: path, contents: Data("private".utf8), attributes: [.posixPermissions: 0o644]
            )
            FileManager.default.createFile(atPath: path + ".pub", contents: Data((pub + "\n").utf8))
        }
    }

    private func mode(_ path: String) -> mode_t {
        var info = stat()
        _ = lstat(path, &info)
        return info.st_mode & 0o777
    }

    @Test func theKeyIsMadeOnceWithTheRightModesAndReused() throws {
        let root = temp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let counter = Counter()
        let pair = SSHKeyPair(dataRoot: root, generate: fake(counter))
        #expect(try pair.publicKey() == Self.line)
        #expect(try pair.publicKey() == Self.line)
        #expect(counter.made.withLock { $0 } == 1)
        #expect(mode(root + "/ssh") == 0o700)
        #expect(mode(pair.privateKeyPath) == 0o600)
    }

    @Test func aHalfPairIsMadeAgainWhole() throws {
        let root = temp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let counter = Counter()
        let pair = SSHKeyPair(dataRoot: root, generate: fake(counter))
        _ = try pair.publicKey()
        try FileManager.default.removeItem(atPath: pair.publicKeyPath)
        #expect(try pair.publicKey() == Self.line)
        #expect(counter.made.withLock { $0 } == 2)
    }

    /// Security negative: a symlink in place of the private key is refused and never followed,
    /// and the maker does not run.
    @Test func aSymlinkedPrivateKeyIsRefused() throws {
        let root = temp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(
            atPath: root + "/ssh", withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let target = root + "/elsewhere"
        FileManager.default.createFile(atPath: target, contents: Data("x".utf8))
        try FileManager.default.createSymbolicLink(
            atPath: root + "/ssh/id_ed25519", withDestinationPath: target)
        let counter = Counter()
        let pair = SSHKeyPair(dataRoot: root, generate: fake(counter))
        #expect(throws: AviaryError.self) { _ = try pair.publicKey() }
        #expect(counter.made.withLock { $0 } == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == Data("x".utf8))
    }

    /// Security negative: a symlinked public key and a symlinked folder are refused.
    @Test func aSymlinkedPublicKeyOrFolderIsRefused() throws {
        let root = temp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let counter = Counter()
        let pair = SSHKeyPair(dataRoot: root, generate: fake(counter))
        _ = try pair.publicKey()
        try FileManager.default.removeItem(atPath: pair.publicKeyPath)
        try FileManager.default.createSymbolicLink(
            atPath: pair.publicKeyPath, withDestinationPath: pair.privateKeyPath)
        #expect(throws: AviaryError.self) { _ = try pair.publicKey() }

        let other = temp()
        defer { try? FileManager.default.removeItem(atPath: other) }
        try FileManager.default.createDirectory(
            atPath: other + "/real", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: other + "/ssh", withDestinationPath: other + "/real")
        let linked = SSHKeyPair(dataRoot: other, generate: fake(counter))
        #expect(throws: AviaryError.self) { _ = try linked.publicKey() }
    }

    /// Security negative: an entry that is not owned by the user is refused.
    @Test func anEntryOfAnotherUserIsRefused() throws {
        let root = temp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let counter = Counter()
        _ = try SSHKeyPair(dataRoot: root, generate: fake(counter)).publicKey()
        let other = SSHKeyPair(dataRoot: root, owner: getuid() &+ 1, generate: fake(counter))
        #expect(throws: AviaryError.self) { _ = try other.publicKey() }
        #expect(counter.made.withLock { $0 } == 1)
    }

    /// Security negative: a public key file that is not one ed25519 line is refused.
    @Test func aBadPublicKeyLineIsRefused() throws {
        for bad in ["ssh-rsa AAAA aviary", "ssh-ed25519 AAAA\nssh-ed25519 BBBB", ""] {
            let root = temp()
            defer { try? FileManager.default.removeItem(atPath: root) }
            let pair = SSHKeyPair(dataRoot: root, generate: fake(Counter(), pub: bad))
            #expect(throws: AviaryError.self) { _ = try pair.publicKey() }
        }
    }

    /// A folder that is too open is closed to 0700.
    @Test func anOpenFolderIsTightened() throws {
        let root = temp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(
            atPath: root + "/ssh", withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        _ = try SSHKeyPair(dataRoot: root, generate: fake(Counter())).publicKey()
        #expect(mode(root + "/ssh") == 0o700)
    }

    /// Desktop SSH plan, D4: the private path is given after the pair is made, and only that.
    @Test func thePrivatePathIsGivenAfterThePairIsMade() throws {
        let root = temp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let counter = Counter()
        let pair = SSHKeyPair(dataRoot: root, generate: fake(counter))
        let path = try pair.privateKeyPathMakingPair()
        #expect(path == root + "/ssh/id_ed25519")
        #expect(FileManager.default.fileExists(atPath: path + ".pub"))
        #expect(mode(path) == 0o600)
        #expect(try pair.privateKeyPathMakingPair() == path)
        #expect(counter.made.withLock { $0 } == 1)
    }

    /// Security negative: no path is given from a folder that is a symlink.
    @Test func noPathComesFromASymlinkedFolder() throws {
        let other = temp()
        defer { try? FileManager.default.removeItem(atPath: other) }
        try FileManager.default.createDirectory(
            atPath: other + "/real", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: other + "/ssh", withDestinationPath: other + "/real")
        let linked = SSHKeyPair(dataRoot: other, generate: fake(Counter()))
        #expect(throws: AviaryError.self) { _ = try linked.privateKeyPathMakingPair() }
    }

    /// Security negative (review finding 10): two copies asking at once make the pair once, and
    /// both get the same key. Without the lock, both see a missing pair and run the maker.
    @Test func twoCallsAtOnceMakeThePairOnce() async throws {
        let root = temp()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let counter = Counter()
        let slow: SSHKeyPair.Generator = { path throws(AviaryError) in
            usleep(200_000)
            try self.fake(counter)(path)
        }
        let first = SSHKeyPair(dataRoot: root, generate: slow)
        let second = SSHKeyPair(dataRoot: root, generate: slow)
        async let one = Task.detached { try first.publicKey() }.value
        async let two = Task.detached { try second.privateKeyPathMakingPair() }.value
        let key = try await one
        _ = try await two
        #expect(key == Self.line)
        #expect(counter.made.withLock { $0 } == 1)
    }
}
