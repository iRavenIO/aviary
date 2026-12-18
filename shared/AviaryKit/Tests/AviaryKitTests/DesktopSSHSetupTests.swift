import Foundation
import Testing

@testable import AviaryKit

/// Desktop SSH plan, D7. Every test uses a temporary home folder; none touches the real one.
@Suite struct DesktopSSHSetupTests {
    let block = "Host aviary\n    HostName aviary\n    User agent"
    let marked =
        "# BEGIN Aviary (added by aviary desktop enable)\nInclude ~/.aviary/ssh/config\n"
        + "# END Aviary\n"

    func makeHome() throws -> String {
        let path =
            FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
            + "/aviary-desktop-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func bytes(_ path: String) -> Data? { FileManager.default.contents(atPath: path) }

    func put(_ content: Data, _ path: String, mode: Int = 0o644) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: path, contents: content, attributes: [.posixPermissions: mode])
    }

    /// True when the error is a refusal, not an input or output failure.
    static func refused(_ error: any Error) -> Bool {
        if case .refused = error as? DesktopSSHSetup.Failure { return true }
        return false
    }

    func mode(_ path: String) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return (attributes?[.posixPermissions] as? Int) ?? -1
    }

    @Test func enableOnAnEmptyHome() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let setup = DesktopSSHSetup(home: home)
        #expect(try setup.status() == .notEnabled)
        try setup.enable(block: block)
        #expect(bytes(home + "/.ssh/config") == Data(marked.utf8))
        #expect(bytes(home + "/.aviary/ssh/config") == Data((block + "\n").utf8))
        #expect(mode(home + "/.ssh") == 0o700)
        #expect(mode(home + "/.ssh/config") == 0o600)
        #expect(mode(home + "/.aviary/ssh") == 0o700)
        #expect(mode(home + "/.aviary/ssh/config") == 0o600)
        #expect(try setup.status() == .enabled)
    }

    @Test func theBlockGoesFirstAndTheRestKeepsItsBytes() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        // Invalid UTF-8 and no final newline: the rest must survive byte for byte.
        var original = Data("Host work\n    HostName w.example\n\nMatch all\n  User x".utf8)
        original.append(contentsOf: [0xFF, 0xFE])
        try put(original, home + "/.ssh/config", mode: 0o640)
        let setup = DesktopSSHSetup(home: home)
        try setup.enable(block: block)
        #expect(bytes(home + "/.ssh/config") == Data(marked.utf8) + original)
        #expect(mode(home + "/.ssh/config") == 0o640)
        try setup.disable()
        #expect(bytes(home + "/.ssh/config") == original)
        #expect(mode(home + "/.ssh/config") == 0o640)
        #expect(bytes(home + "/.aviary/ssh/config") == nil)
        #expect(try setup.status() == .notEnabled)
    }

    @Test func enableTwiceIsTheSameAsOnce() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try put(Data("Host a\n".utf8), home + "/.ssh/config", mode: 0o600)
        let setup = DesktopSSHSetup(home: home)
        try setup.enable(block: block)
        let once = bytes(home + "/.ssh/config")
        try setup.enable(block: block)
        #expect(bytes(home + "/.ssh/config") == once)
        try setup.disable()
        #expect(bytes(home + "/.ssh/config") == Data("Host a\n".utf8))
    }

    @Test func disableOnAnEmptyHomeRemovesTheFilesItMade() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let setup = DesktopSSHSetup(home: home)
        try setup.enable(block: block)
        try setup.disable()
        #expect(!FileManager.default.fileExists(atPath: home + "/.ssh/config"))
        #expect(!FileManager.default.fileExists(atPath: home + "/.aviary/ssh"))
        try setup.disable()  // nothing to do is not an error
    }

    @Test func disableKeepsOtherFilesInOurFolder() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let setup = DesktopSSHSetup(home: home)
        try setup.enable(block: block)
        try put(Data("keep".utf8), home + "/.aviary/ssh/other")
        try setup.disable()
        #expect(bytes(home + "/.aviary/ssh/other") == Data("keep".utf8))
    }

    @Test func statusSaysDamagedForHalfStates() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let setup = DesktopSSHSetup(home: home)
        try put(Data(marked.utf8), home + "/.ssh/config")  // marker without file
        #expect(try setup.status() == .damaged)
        try FileManager.default.removeItem(atPath: home + "/.ssh/config")
        try put(Data("x".utf8), home + "/.aviary/ssh/config")  // file without marker
        #expect(try setup.status() == .damaged)
        try put(
            Data("# BEGIN Aviary (added by aviary desktop enable)\nHost a\n".utf8),
            home + "/.ssh/config")  // a marker that is not a block
        #expect(try setup.status() == .damaged)
    }

    // MARK: - Security negatives

    /// Review finding 8: the app moved, so the ProxyCommand program is gone. Not "enabled".
    @Test func statusSaysDamagedWhenTheProxyProgramIsGone() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let program = home + "/App/aviary"
        try put(Data("#!/bin/sh\n".utf8), program, mode: 0o755)
        let withProgram = block + "\n    ProxyCommand \"\(program)\" ssh-proxy desktop"
        let setup = DesktopSSHSetup(home: home)
        try setup.enable(block: withProgram)
        #expect(try setup.status() == .enabled)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: program)
        #expect(try setup.status() == .damaged)  // not executable
        try FileManager.default.removeItem(atPath: program)
        #expect(try setup.status() == .damaged)  // moved away
        // Repair: the block again with the new path.
        let moved = home + "/Moved/aviary"
        try put(Data("#!/bin/sh\n".utf8), moved, mode: 0o755)
        try setup.enable(block: block + "\n    ProxyCommand \"\(moved)\" ssh-proxy desktop")
        #expect(try setup.status() == .enabled)
    }

    /// Review finding 9: the block turns client-side forwarding off whatever `Host *` says.
    @Test func theHostBlockTurnsForwardingOff() throws {
        let text = try #require(
            SSHHostBlock.make(
                runId: "desktop", isDesktop: true, executable: "/App/aviary",
                keyPath: "/data/ssh/id_ed25519"))
        let lines = Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        for line in [
            "ForwardAgent no", "ForwardX11 no", "ClearAllForwardings yes",
            "PermitLocalCommand no", "IdentityAgent none",
        ] {
            #expect(lines.contains(line))
        }
        #expect(SSHHostBlock.proxyProgram(inConfig: text) == "/App/aviary")
    }

    /// A symlink to a file of the person is followed and stays a symlink; the target changes.
    @Test func aSymlinkToARegularFileIsFollowed() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let real = home + "/dotfiles/ssh_config"
        try put(Data("Host a\n".utf8), real, mode: 0o600)
        try FileManager.default.createDirectory(
            atPath: home + "/.ssh", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: home + "/.ssh/config", withDestinationPath: real)
        let setup = DesktopSSHSetup(home: home)
        try setup.enable(block: block)
        #expect(bytes(real) == Data(marked.utf8) + Data("Host a\n".utf8))
        #expect(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: home + "/.ssh/config"))
                == real)
        try setup.disable()
        #expect(bytes(real) == Data("Host a\n".utf8))
    }

    /// Negative: a symlink to a folder, to nothing, or to a device is refused and nothing is
    /// written, not even ~/.aviary/ssh/config.
    @Test func aSymlinkThatIsNotARegularFileIsRefused() throws {
        for target in ["/dev/null", "/tmp", "/nonexistent-\(UUID().uuidString)"] {
            let home = try makeHome()
            defer { try? FileManager.default.removeItem(atPath: home) }
            try FileManager.default.createDirectory(
                atPath: home + "/.ssh", withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                atPath: home + "/.ssh/config", withDestinationPath: target)
            let setup = DesktopSSHSetup(home: home)
            #expect { try setup.enable(block: block) } throws: { Self.refused($0) }
            #expect { try setup.disable() } throws: { Self.refused($0) }
            #expect(!FileManager.default.fileExists(atPath: home + "/.aviary/ssh/config"))
        }
    }

    /// Negative: a symlink to a regular file that another user owns is refused. /etc/hosts is
    /// owned by root; the test is skipped where it is not.
    @Test func aSymlinkToAFileOfAnotherUserIsRefused() throws {
        var info = stat()
        guard stat("/etc/hosts", &info) == 0, info.st_uid != getuid() else { return }
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(
            atPath: home + "/.ssh", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: home + "/.ssh/config", withDestinationPath: "/etc/hosts")
        #expect {
            try DesktopSSHSetup(home: home).enable(block: block)
        } throws: { Self.refused($0) }
    }

    /// Negative: a marker that is not exactly our three lines is never edited around.
    @Test func aBrokenMarkerIsRefusedAndLeftAlone() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let broken = Data(
            ("# BEGIN Aviary (added by aviary desktop enable)\nHost mine\n# END Aviary\n").utf8)
        try put(broken, home + "/.ssh/config")
        let setup = DesktopSSHSetup(home: home)
        #expect { try setup.enable(block: block) } throws: { Self.refused($0) }
        #expect { try setup.disable() } throws: { Self.refused($0) }
        #expect(bytes(home + "/.ssh/config") == broken)
    }

    @Test func aLeftoverTemporaryFileIsNotUsed() throws {
        // The temporary name is unique per write, so a planted name cannot be written through.
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try put(Data("Host a\n".utf8), home + "/.ssh/config", mode: 0o600)
        try put(Data("planted".utf8), home + "/.ssh/config.aviary-tmp")
        try DesktopSSHSetup(home: home).enable(block: block)
        #expect(bytes(home + "/.ssh/config.aviary-tmp") == Data("planted".utf8))
    }

    /// Protocol 45 stays: a reply from a daemon without the new fields still decodes.
    @Test func anOlderRootsReplyStillDecodes() throws {
        let old = Data(#"{"roots":["/a"],"custom":true}"#.utf8)
        let reply = try JSONDecoder().decode(DesktopRootsReply.self, from: old)
        #expect(reply == DesktopRootsReply(roots: ["/a"], custom: true))
        #expect(reply.skipped.isEmpty && !reply.running)
    }
}
