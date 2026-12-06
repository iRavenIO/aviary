import AppKit
import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Ruling I3: what a drop or a paste sends to the daemon and what it types into the terminal.
/// A fake `FileImportClient` and a private pasteboard stand in; nothing touches the real
/// pasteboard, `~/.aviary` or the app's support folder.
@MainActor @Suite struct RunFileDropTests {
    final class FakeClient: FileImportClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[URL]] = []
        /// What the file at each URL looked like when the call came: its folder's mode.
        private var _folderModes: [Int] = []
        var failure: AviaryError?
        /// An answer in place of the inbox paths.
        var answer: [String]?
        /// The call waits for one element of this stream before it answers.
        var gate: AsyncStream<Void>?
        var calls: [[URL]] { lock.withLock { _calls } }
        var folderModes: [Int] { lock.withLock { _folderModes } }

        func importFiles(runId: String, files: [URL]) async throws -> [String] {
            let modes = files.compactMap {
                (try? FileManager.default.attributesOfItem(
                    atPath: $0.deletingLastPathComponent().path)[.posixPermissions]) as? Int
            }
            lock.withLock {
                _calls.append(files)
                _folderModes.append(contentsOf: modes)
            }
            if let gate {
                for await _ in gate { break }
            }
            if let failure { throw failure }
            if let answer { return answer }
            // The daemon's own name rule (ruling I2).
            let allowed = CharacterSet(
                charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
            return files.enumerated().map {
                let name = String(
                    String.UnicodeScalarView(
                        $0.element.lastPathComponent.unicodeScalars.filter(allowed.contains)))
                return "/mnt/share/inbox/\($0.offset + 1)-\(name)"
            }
        }
    }

    final class Place {
        let root: URL
        let project: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-drop-\(UUID().uuidString)", isDirectory: true)
            project = root.appendingPathComponent("proj", isDirectory: true)
            try FileManager.default.createDirectory(
                at: project, withIntermediateDirectories: true)
        }

        @discardableResult
        func file(_ relative: String) throws -> URL {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
            return url
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    private func model(_ place: Place, _ client: FakeClient?) -> (RunFileDrop, () -> [String]) {
        let drop = RunFileDrop(
            runId: "run_1", projectPath: place.project.path, client: client,
            temporaryRoot: place.root)
        var typed: [String] = []
        drop.connect(runId: "run_1") { typed.append($0) }
        return (drop, { typed })
    }

    @Test func outsideFilesAreCopiedAndTheirGuestPathsTyped() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let b = try place.file("out/b.txt")
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([a, b], running: true)
        #expect(client.calls == [[a.standardizedFileURL, b.standardizedFileURL]])
        #expect(typed() == ["/mnt/share/inbox/1-a.txt /mnt/share/inbox/2-b.txt"])
        #expect(drop.phase == .idle)
    }

    @Test func aProjectFileIsNotCopiedAndItsOwnPathIsTyped() async throws {
        let place = try Place()
        let inside = try place.file("proj/src/main.swift")
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([inside], running: true)
        #expect(client.calls.isEmpty)
        #expect(typed() == [place.project.path + "/src/main.swift"])
    }

    @Test func aFolderNamedLikeTheProjectIsOutside() async throws {
        let place = try Place()
        let near = try place.file("proj-2/a.txt")
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([near], running: true)
        #expect(client.calls.count == 1)
        #expect(typed() == ["/mnt/share/inbox/1-a.txt"])
        let near2 = URL(fileURLWithPath: "/a/proj-2/x")
        #expect(RunFileDrop.projectPath(for: near2, project: "/a/proj") == nil)
        #expect(
            RunFileDrop.projectPath(
                for: URL(fileURLWithPath: "/a/proj/../proj/x"), project: "/a/proj/")
                == "/a/proj/x")
    }

    @Test func aLinkIntoTheProjectIsTypedAsTheProjectPath() async throws {
        let place = try Place()
        try place.file("proj/real.txt")
        let link = place.root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: place.project.appendingPathComponent("real.txt"))
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([link], running: true)
        #expect(client.calls.isEmpty)
        #expect(typed() == [place.project.path + "/real.txt"])
    }

    @Test func aMixKeepsTheOrderOfTheDrop() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let p = try place.file("proj/p.txt")
        let b = try place.file("out/b.txt")
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([a, p, b], running: true)
        #expect(client.calls == [[a.standardizedFileURL, b.standardizedFileURL]])
        #expect(
            typed() == [
                "/mnt/share/inbox/1-a.txt \(place.project.path)/p.txt /mnt/share/inbox/2-b.txt"
            ])
    }

    @Test func aFolderIsRefusedWithOneLine() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([a, place.root.appendingPathComponent("out")], running: true)
        #expect(client.calls.isEmpty)
        #expect(typed().isEmpty)
        #expect(drop.phase == .failed("A folder cannot be taken: out."))
    }

    @Test func aWebLinkIsRefused() async throws {
        let place = try Place()
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([URL(string: "https://example.com/a.txt")!], running: true)
        #expect(client.calls.isEmpty)
        #expect(typed().isEmpty)
        #expect(drop.phase == .failed("Only files on this Mac can be taken."))
    }

    @Test func moreThanTwentyAreRefusedBeforeAnyCall() async throws {
        let place = try Place()
        let files = try (0..<21).map { try place.file("out/\($0).txt") }
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take(files, running: true)
        #expect(client.calls.isEmpty)
        #expect(typed().isEmpty)
        #expect(drop.phase == .failed("At most 20 files can be taken at once."))
    }

    @Test func aRunThatIsNotRunningRefuses() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([a], running: false)
        #expect(client.calls.isEmpty)
        #expect(typed().isEmpty)
        #expect(drop.phase == .failed(RunFileDrop.notRunning))
        #expect(drop.phase.line == RunFileDrop.notRunning)
        #expect(drop.failures == 1 && drop.failureText == RunFileDrop.notRunning)
    }

    @Test func anErrorOfTheClientShowsAsOneLineAndTypesNothing() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let client = FakeClient()
        client.failure = AviaryError(.capacity, message: "The file is larger\nthan 100 MB.")
        let (drop, typed) = model(place, client)
        await drop.take([a], running: true)
        #expect(typed().isEmpty)
        #expect(drop.phase == .failed("The file is larger than 100 MB."))
    }

    @Test func quoting() {
        #expect(RunFileDrop.quote("/a/b-c_d.txt") == "/a/b-c_d.txt")
        #expect(RunFileDrop.quote("/a/my file.txt") == "'/a/my file.txt'")
        #expect(RunFileDrop.quote("/a/it's.txt") == "'/a/it'\\''s.txt'")
        #expect(RunFileDrop.quote("/a/$(x)") == "'/a/$(x)'")
        #expect(RunFileDrop.pasteText(["/a/x", "/b/y z"]) == "/a/x '/b/y z'")
    }

    @Test func controlCharactersNeverReachTheTerminal() async throws {
        #expect(RunFileDrop.pasteText(["/a/b\u{1B}[31m\nc\u{7F}\u{9B}\u{202E}d"]) == "'/a/b[31mcd'")
        // A project file with a control character in its name is copied, not typed as is.
        let place = try Place()
        let odd = try place.file("proj/a\u{1B}b.txt")
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([odd], running: true)
        #expect(client.calls.count == 1)
        #expect(typed().count == 1)
        #expect(!typed()[0].unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F })
    }

    @Test func textWaitsUntilATerminalConnects() async throws {
        let place = try Place()
        let p = try place.file("proj/p.txt")
        let drop = RunFileDrop(runId: "run_1", projectPath: place.project.path, client: nil)
        await drop.take([p], running: true)
        #expect(drop.pendingText == place.project.path + "/p.txt")
        var typed: [String] = []
        #expect(drop.connect(runId: "run_2") { typed.append($0) } == nil)
        #expect(typed.isEmpty)
        let token = try #require(drop.connect(runId: "run_1") { typed.append($0) })
        #expect(typed == [place.project.path + "/p.txt"])
        #expect(drop.pendingText == nil)
        drop.disconnect(UUID())
        await drop.take([p], running: true)
        #expect(typed.count == 2)
        drop.disconnect(token)
        await drop.take([p], running: true)
        #expect(typed.count == 2)
        #expect(drop.pendingText != nil)
    }

    @Test func pasteOfTextIsLeftToTheTerminal() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("hello", forType: .string)
        let drop = RunFileDrop(runId: "run_1", projectPath: "/p", client: FakeClient())
        #expect(RunFileDrop.content(of: board) == .text)
        #expect(drop.paste(from: board, running: true) == false)
        // A picture next to text is pasted as text too.
        board.setData(Self.png(), forType: .png)
        #expect(RunFileDrop.content(of: board) == .text)
    }

    @Test func pasteOfFilesTakesThem() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.writeObjects([a as NSURL])
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        #expect(drop.paste(from: board, running: true))
        await drop.settle()
        #expect(client.calls.count == 1)
        #expect(typed() == ["/mnt/share/inbox/1-a.txt"])
    }

    @Test func pasteOfAPictureWritesAPrivateFileAndRemovesIt() async throws {
        let place = try Place()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        let tiff = try #require(NSImage(data: Self.png())?.tiffRepresentation)
        board.setData(tiff, forType: .tiff)
        guard case .image = RunFileDrop.content(of: board) else {
            Issue.record("A TIFF with no text is a picture.")
            return
        }
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        #expect(drop.paste(from: board, running: true))
        await drop.settle()
        let sent = try #require(client.calls.first?.first)
        #expect(sent.lastPathComponent == "pasted-image.png")
        #expect(client.folderModes == [0o700])
        #expect(!FileManager.default.fileExists(atPath: sent.deletingLastPathComponent().path))
        #expect(typed() == ["/mnt/share/inbox/1-pasted-image.png"])
    }

    @Test func theCopyingLine() {
        #expect(RunFileDrop.Phase.copying(1).line == "Copying 1 file...")
        #expect(RunFileDrop.Phase.copying(3).line == "Copying 3 files...")
        #expect(RunFileDrop.Phase.idle.line == nil)
    }

    // MARK: Review findings (wave 9 review 2)

    @Test func aDaemonAnswerOfTheWrongCountOrFormIsNotTyped() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let bad: [[String]] = [
            [], ["/mnt/share/inbox/1-a.txt", "/mnt/share/inbox/2-b.txt"], ["/etc/passwd"],
            ["/mnt/share/inbox/1-a b.txt"], ["/mnt/share/inbox/x-a.txt"],
            ["/mnt/share/inbox/1-\u{202E}a.txt"], ["/mnt/share/inbox/1-../a"],
            ["/mnt/share/inbox/1-" + String(repeating: "a", count: 120)],
            ["/mnt/share/inbox/../1-a.txt"],
        ]
        for answer in bad {
            let client = FakeClient()
            client.answer = answer
            let (drop, typed) = model(place, client)
            await drop.take([a], running: true)
            #expect(typed().isEmpty, "\(answer)")
            #expect(drop.phase == .failed(RunFileDrop.badAnswer))
        }
        #expect(RunFileDrop.isGuestPath("/mnt/share/inbox/12-a_b-c.txt"))
    }

    @Test func aDropDuringACopyIsRefusedAndRunsNothingBeside() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let (gate, open) = AsyncStream<Void>.makeStream()
        let client = FakeClient()
        client.gate = gate
        let (drop, typed) = model(place, client)
        drop.drop([a], running: true)
        while client.calls.isEmpty { await Task.yield() }
        #expect(drop.busy)
        await drop.take([a], running: true)
        #expect(drop.phase == .failed(RunFileDrop.stillCopying))
        await drop.take([a], running: true)
        #expect(client.calls.count == 1)
        open.yield()
        await drop.settle()
        #expect(!drop.busy)
        #expect(typed() == ["/mnt/share/inbox/1-a.txt"])
    }

    /// Resolving the links also gives the file system's own letter case, so a path in another
    /// case is typed with the project's case, which the guest has.
    @Test func aProjectPathInAnotherCaseIsTypedInTheProjectsCase() async throws {
        let place = try Place()
        try place.file("proj/p.txt")
        let other = place.root.appendingPathComponent("PROJ/p.txt")
        guard FileManager.default.fileExists(atPath: other.path) else { return }
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([other], running: true)
        #expect(client.calls.isEmpty)
        #expect(typed() == [place.project.path + "/p.txt"])
    }

    @Test func aLinkedFolderInTheProjectThatLeadsOutsideIsRefused() async throws {
        let place = try Place()
        try place.file("private/plan.png")
        try FileManager.default.createSymbolicLink(
            at: place.project.appendingPathComponent("shots"),
            withDestinationURL: place.root.appendingPathComponent("private"))
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take([place.project.appendingPathComponent("shots/plan.png")], running: true)
        #expect(client.calls.isEmpty)
        #expect(typed().isEmpty)
        #expect(drop.phase == .failed("The file leads outside the project: plan.png."))
    }

    @Test func aLinkOutsideTheProjectIsSentAsTheLinkNotItsTarget() async throws {
        let place = try Place()
        let target = try place.file("out/real.txt")
        let link = place.root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let client = FakeClient()
        let (drop, _) = model(place, client)
        await drop.take([link], running: true)
        // The daemon's side opens it without following the link and refuses it.
        #expect(client.calls == [[link.standardizedFileURL]])
    }

    @Test func thePictureFolderGoesWhenTheImportFails() async throws {
        let place = try Place()
        let client = FakeClient()
        client.failure = AviaryError(.capacity, message: "The inbox is full.")
        let (drop, typed) = model(place, client)
        await drop.takeImage(Self.png(), running: true)
        let sent = try #require(client.calls.first?.first)
        #expect(!FileManager.default.fileExists(atPath: sent.deletingLastPathComponent().path))
        #expect(typed().isEmpty)
        #expect(drop.phase == .failed("The inbox is full."))
        #expect(!drop.busy)
    }

    @Test func aPictureOverTheLimitIsRefusedBeforeItIsWritten() async throws {
        let place = try Place()
        let client = FakeClient()
        let drop = RunFileDrop(
            runId: "run_1", projectPath: place.project.path, client: client,
            temporaryRoot: place.root, maxImageBytes: 10)
        await drop.takeImage(Self.png(), running: true)
        #expect(client.calls.isEmpty)
        #expect(drop.phase == .failed("The picture is larger than 0 MB."))
        let left = try FileManager.default.contentsOfDirectory(atPath: place.root.path)
        #expect(left == ["proj"])
    }

    @Test func waitingTextIsJoinedEndsAndCanBeDropped() async throws {
        let place = try Place()
        let p = try place.file("proj/p.txt")
        let q = try place.file("proj/q.txt")
        var clock = Date(timeIntervalSince1970: 1_000)
        let drop = RunFileDrop(
            runId: "run_1", projectPath: place.project.path, client: nil, now: { clock })
        await drop.take([p], running: true)
        await drop.take([q], running: true)
        let both = "\(place.project.path)/p.txt \(place.project.path)/q.txt"
        #expect(drop.pendingText == both)
        clock += RunFileDrop.pendingLifetime + 1
        #expect(drop.pendingText == nil)
        var typed: [String] = []
        drop.connect(runId: "run_1") { typed.append($0) }
        #expect(typed.isEmpty)
        let fresh = RunFileDrop(runId: "run_1", projectPath: place.project.path, client: nil)
        await fresh.take([p], running: true)
        fresh.dropPending()
        #expect(fresh.pendingText == nil)
    }

    @Test func aTextThatNamesAFileIsPastedAsText() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("file:///etc/hosts", forType: .string)
        #expect(RunFileDrop.content(of: board) == .text)
    }

    private static func png() -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }
}
