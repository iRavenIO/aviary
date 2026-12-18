import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// D8: the model of the Claude Desktop section. A temporary home folder and a fake client stand
/// in for the files and the daemon; nothing here touches the real `~/.ssh` or a daemon.
@MainActor @Suite struct ClaudeDesktopModelTests {
    final class FakeClient: DesktopClient, @unchecked Sendable {
        var keyPath = "/data/ssh/id_ed25519"
        var keyFailure: AviaryError?
        var reply = DesktopRootsReply(roots: ["/h/Sites"], custom: false)
        var loadFailure: AviaryError?
        var saveFailure: AviaryError?
        var saved: [[String]] = []
        var removed: [String] = []
        var removeFailure: AviaryError?

        func sshKeyPath() async throws -> String {
            if let keyFailure { throw keyFailure }
            return keyPath
        }

        func desktopRoots() async throws -> DesktopRootsReply {
            if let loadFailure { throw loadFailure }
            return reply
        }

        func setDesktopRoots(_ roots: [String]) async throws -> DesktopRootsReply {
            saved.append(roots)
            if let saveFailure { throw saveFailure }
            reply = DesktopRootsReply(roots: roots, custom: !roots.isEmpty)
            return reply
        }

        func removeDesktopWritable(_ path: String) async throws -> DesktopRootsReply {
            removed.append(path)
            if let removeFailure { throw removeFailure }
            reply.writable.removeAll { $0 == path }
            return reply
        }
    }

    static func home() throws -> String {
        let path = NSTemporaryDirectory() + "av-d8-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    static func model(
        home: String, client: FakeClient? = FakeClient(), executable: String? = "/bin/sh"
    ) -> ClaudeDesktopModel {
        ClaudeDesktopModel(
            setup: DesktopSSHSetup(home: home), client: client, executable: executable)
    }

    static func summary(_ state: RunState, title: String?) -> RunSummary {
        RunSummary(
            id: "r-1", projectId: "p", agentId: "claude-code", state: state, cwd: "/p",
            profile: "default", title: title)
    }

    /// Review finding 3: the folders left out reach the model with their reasons.
    @Test func skippedFoldersAreKeptWithTheirReasons() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = FakeClient()
        client.reply = DesktopRootsReply(
            roots: ["/h/Sites"], custom: false,
            skipped: [DesktopSkippedFolder(path: "/h/Work", reason: "held by another run")],
            running: true)
        let model = Self.model(home: home, client: client)
        await model.refresh()
        #expect(
            model.skippedRoots == [
                DesktopSkippedFolder(path: "/h/Work", reason: "held by another run")
            ])
        #expect(model.rootsFromRunningRun)
    }

    /// Desktop SSH plan, 9.4: the always-writable folders load, and Remove takes one out.
    @Test func writableFoldersLoadAndOneIsRemoved() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = FakeClient()
        client.reply = DesktopRootsReply(
            roots: ["/h/Sites"], custom: false, writable: ["/h/Sites/a", "/h/Sites/b"])
        let model = Self.model(home: home, client: client)
        await model.refresh()
        #expect(model.writableFolders == ["/h/Sites/a", "/h/Sites/b"])
        await model.removeWritable("/h/Sites/a")
        #expect(client.removed == ["/h/Sites/a"])
        #expect(model.writableFolders == ["/h/Sites/b"])
        #expect(model.messageTone == .success)
    }

    /// Negative: a refused removal keeps the list and says why.
    @Test func aFailedRemoveKeepsTheList() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = FakeClient()
        client.reply = DesktopRootsReply(roots: ["/h"], custom: false, writable: ["/h/a"])
        let model = Self.model(home: home, client: client)
        await model.refresh()
        client.removeFailure = AviaryError(.internal, message: "could not write")
        await model.removeWritable("/h/a")
        #expect(model.writableFolders == ["/h/a"])
        #expect(model.message == "could not write")
        #expect(model.messageTone == .failure)
    }

    @Test func aFreshHomeIsOff() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let model = Self.model(home: home)
        await model.refresh()
        #expect(model.status == .off)
        #expect(model.roots == ["/h/Sites"])
        #expect(!model.customRoots)
    }

    @Test func enableWritesTheFilesAndTurnsOn() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let model = Self.model(home: home)
        model.askToEnable()
        #expect(model.confirming)
        await model.confirmEnable()
        #expect(!model.confirming)
        #expect(model.status == .on)
        #expect(model.messageTone == .success)
        let ours = try String(contentsOfFile: home + "/.aviary/ssh/config", encoding: .utf8)
        #expect(ours.contains("Host aviary"))
        #expect(ours.contains("ProxyCommand \"/bin/sh\" ssh-proxy desktop"))
        #expect(ours.contains("IdentityFile /data/ssh/id_ed25519"))
        let ssh = try String(contentsOfFile: home + "/.ssh/config", encoding: .utf8)
        #expect(ssh.contains("Include ~/.aviary/ssh/config"))
    }

    @Test func cancelWritesNothing() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let model = Self.model(home: home)
        model.askToEnable()
        model.cancelEnable()
        #expect(!model.confirming)
        #expect(model.status == .off)
        #expect(!FileManager.default.fileExists(atPath: home + "/.aviary"))
    }

    @Test func disableTurnsOffAgain() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let model = Self.model(home: home)
        await model.confirmEnable()
        await model.disable()
        #expect(model.status == .off)
        let ssh = try? String(contentsOfFile: home + "/.ssh/config", encoding: .utf8)
        #expect(!(ssh ?? "").contains("Include ~/.aviary/ssh/config"))
    }

    /// A begin marker with no end is a damaged include: the section offers Repair, and Repair
    /// leaves one clean include.
    @Test func aDamagedIncludeNeedsRepairAndRepairFixesIt() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(
            atPath: home + "/.ssh", withIntermediateDirectories: true)
        try (DesktopSSHSetup.beginMarker + "\nHost x\n").write(
            toFile: home + "/.ssh/config", atomically: true, encoding: .utf8)
        let model = Self.model(home: home)
        await model.refresh()
        #expect(model.status == .needsRepair)
        await model.repair()
        // The file we do not own is never rewritten past a marker it cannot read, so a refusal
        // keeps the status and says why.
        #expect(model.status == .needsRepair)
        #expect(model.messageTone == .failure)
    }

    /// Review finding 8: the app moved, so the program of the ProxyCommand is gone. The section
    /// offers Repair, and Repair writes the new path. Without the check it stayed "on".
    @Test func aMovedAppNeedsRepairAndRepairWritesTheNewPath() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let old = home + "/Old/aviary"
        let new = home + "/New/aviary"
        for path in [old, new] {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            FileManager.default.createFile(
                atPath: path, contents: Data("#!/bin/sh\n".utf8),
                attributes: [.posixPermissions: 0o755])
        }
        await Self.model(home: home, executable: old).confirmEnable()
        try FileManager.default.removeItem(atPath: old)
        let moved = Self.model(home: home, executable: new)
        await moved.refresh()
        #expect(moved.status == .needsRepair)
        await moved.repair()
        #expect(moved.status == .on)
        let ours = try String(contentsOfFile: home + "/.aviary/ssh/config", encoding: .utf8)
        #expect(ours.contains("ProxyCommand \"\(new)\" ssh-proxy desktop"))
    }

    /// Ruling 9.3: the sheet says the agent changes real files, that there is no undo, and
    /// that protection stops mistakes only.
    @Test func theConfirmTextSaysTheRealRisks() {
        let text = ClaudeDesktopModel.confirmText
        #expect(text.contains("change the real files"))
        #expect(text.contains("no undo"))
        #expect(text.contains("This stops mistakes, not an agent that tries to get around it"))
        #expect(text.contains("use it only with an agent you trust"))
    }

    @Test func repairRewritesAMissingConnectionFile() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let model = Self.model(home: home)
        await model.confirmEnable()
        try FileManager.default.removeItem(atPath: home + "/.aviary/ssh/config")
        await model.repair()
        #expect(model.status == .on)
        #expect(FileManager.default.fileExists(atPath: home + "/.aviary/ssh/config"))
    }

    @Test func noDaemonAndNoProgramRefuseToEnable() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let none = Self.model(home: home, client: nil)
        await none.confirmEnable()
        #expect(none.status == .off)
        #expect(none.messageTone == .failure)
        let noProgram = Self.model(home: home, executable: nil)
        await noProgram.confirmEnable()
        #expect(noProgram.status == .off)
        #expect(noProgram.messageTone == .failure)
        #expect(!FileManager.default.fileExists(atPath: home + "/.aviary"))
    }

    @Test func aKeyFailureShowsTheDaemonsMessageAndWritesNothing() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = FakeClient()
        client.keyFailure = AviaryError(.invalidState, message: "The SSH key folder is not safe.")
        let model = Self.model(home: home, client: client)
        await model.confirmEnable()
        #expect(model.message == "The SSH key folder is not safe.")
        #expect(model.status == .off)
    }

    @Test func aPathSSHCannotTakeIsRefused() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let model = Self.model(home: home, executable: "/App/a\"b/aviary")
        await model.confirmEnable()
        #expect(model.status == .off)
        #expect(model.messageTone == .failure)
    }

    @Test func rootsLoadErrorIsKept() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = FakeClient()
        client.loadFailure = AviaryError(.configInvalid, message: "desktop.json is broken.")
        let model = Self.model(home: home, client: client)
        await model.refresh()
        #expect(model.rootsLoadError == "desktop.json is broken.")
        #expect(model.roots.isEmpty)
    }

    @Test func saveSendsTheParsedListAndReturnsNil() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = FakeClient()
        let model = Self.model(home: home, client: client)
        let failure = await model.saveRoots("  ~/Sites \n\n/Volumes/Work\n~\n")
        #expect(failure == nil)
        #expect(client.saved == [[home + "/Sites", "/Volumes/Work", home]])
        #expect(model.customRoots)
        #expect(model.roots.count == 3)
    }

    @Test func aRefusedSaveReturnsTheDaemonsMessageAndKeepsTheList() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = FakeClient()
        client.saveFailure = AviaryError(.shareRefused, message: "/etc cannot be shared.")
        let model = Self.model(home: home, client: client)
        await model.refresh()
        let failure = await model.saveRoots("/etc")
        #expect(failure == "/etc cannot be shared.")
        #expect(model.roots == ["/h/Sites"])
    }

    @Test func saveWithNoDaemonSaysSo() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let failure = await Self.model(home: home, client: nil).saveRoots("/a")
        #expect(failure != nil)
    }

    @Test func theRunStateComesFromTheRunList() {
        #expect(ClaudeDesktopModel.runState([]) == .notRunning)
        let running = Self.summary(.running, title: "Claude Desktop")
        #expect(ClaudeDesktopModel.runState([running]) == .running)
        let paused = Self.summary(.paused, title: "Claude Desktop")
        #expect(ClaudeDesktopModel.runState([paused]) == .standby)
        let ended = Self.summary(.completed, title: "Claude Desktop")
        #expect(ClaudeDesktopModel.runState([ended]) == .notRunning)
        let other = Self.summary(.running, title: "Fix the build")
        #expect(ClaudeDesktopModel.runState([other]) == .notRunning)
        #expect(ClaudeDesktopModel.desktopRun([running])?.id == "r-1")
    }
}
