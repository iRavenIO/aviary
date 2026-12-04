import AppKit
import AviaryKit
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import AviaryAppCore

/// Ruling L11: a drag onto the terminal view and a drop of pictures on the page. A private
/// pasteboard and the fake import client stand in; nothing touches the real pasteboard,
/// `~/.aviary` or the app's support folder.
@MainActor @Suite struct RunFileDropDragTests {
    typealias FakeClient = RunFileDropTests.FakeClient
    typealias Place = RunFileDropTests.Place

    private func model(_ place: Place, _ client: FakeClient) -> (RunFileDrop, () -> [String]) {
        let drop = RunFileDrop(
            runId: "run_1", projectPath: place.project.path, client: client,
            temporaryRoot: place.root)
        var typed: [String] = []
        drop.connect(runId: "run_1") { typed.append($0) }
        return (drop, { typed })
    }

    private static func png() throws -> Data {
        let rep = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    private static func folders(in root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix("aviary-") }
    }

    @Test func theViewTakesFileURLsPicturesAndPromises() {
        let types = RunFileDrop.draggedTypes
        #expect(types.contains(.fileURL))
        #expect(types.contains(.png))
        #expect(types.contains(.tiff))
        for promise in NSFilePromiseReceiver.readableDraggedTypes {
            #expect(types.contains(NSPasteboard.PasteboardType(promise)))
        }
    }

    @Test func aDraggedFileGoesIntoTheRun() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.writeObjects([a as NSURL])
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        #expect(RunFileDrop.canTake(board))
        #expect(drop.dragged(board, running: true))
        await drop.settle()
        #expect(client.calls == [[a.standardizedFileURL]])
        #expect(typed() == ["/mnt/share/inbox/1-a.txt"])
    }

    @Test func aDraggedPictureGoesIntoTheRun() async throws {
        let place = try Place()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(try Self.png(), forType: .png)
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        #expect(RunFileDrop.canTake(board))
        #expect(drop.dragged(board, running: true))
        await drop.settle()
        #expect(client.calls.first?.first?.lastPathComponent == RunFileDrop.pastedImageName)
        #expect(typed() == ["/mnt/share/inbox/1-pasted-image.png"])
        #expect(Self.folders(in: place.root).isEmpty)
    }

    @Test func aDraggedTextIsNotTaken() async throws {
        let place = try Place()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("hello", forType: .string)
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        #expect(!RunFileDrop.canTake(board))
        #expect(!drop.dragged(board, running: true))
        await drop.settle()
        #expect(client.calls.isEmpty)
        #expect(typed().isEmpty)
    }

    @Test func promisedFilesAreReceivedPrivatelyTakenAndTheFolderRemoved() async throws {
        let place = try Place()
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        let seen = SeenFolder()
        await drop.takePromised(running: true) { folder in
            let mode =
                (try? FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions])
                as? Int
            seen.set(folder, mode: mode)
            let file = folder.appendingPathComponent("shot.png")
            try? Data("x".utf8).write(to: file)
            return [file]
        }
        let folder = try #require(seen.folder)
        #expect(seen.mode == 0o700)
        #expect(
            folder.deletingLastPathComponent().standardizedFileURL == place.root.standardizedFileURL
        )
        #expect(client.calls.count == 1)
        #expect(typed() == ["/mnt/share/inbox/1-shot.png"])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func aPromiseAnsweringAFileOutsideItsFolderTakesNothing() async throws {
        let place = try Place()
        let outside = try place.file("out/secret.txt")
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.takePromised(running: true) { _ in [outside] }
        #expect(client.calls.isEmpty)
        #expect(typed().isEmpty)
        #expect(drop.phase == .failed("The dropped files could not be received."))
        #expect(Self.folders(in: place.root).isEmpty)
    }

    @Test func aPromiseThatDoesNotAnswerEndsAtTheDeadlineAndALateFileIsRemoved() async throws {
        let place = try Place()
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        let seen = SeenFolder()
        await drop.takePromised(running: true, timeout: .milliseconds(100)) { folder in
            seen.set(folder, mode: nil)
            try? await Task.sleep(for: .milliseconds(600))
            let file = folder.appendingPathComponent("late.png")
            try? Data("x".utf8).write(to: file)
            return [file]
        }
        #expect(client.calls.isEmpty)
        #expect(typed().isEmpty)
        #expect(drop.phase == .failed("The dropped files could not be received."))
        let folder = try #require(seen.folder)
        try? await Task.sleep(for: .milliseconds(900))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(Self.folders(in: place.root).isEmpty)
    }

    @Test func aPromiseWhoseImportFailsStillRemovesTheFolder() async throws {
        let place = try Place()
        let client = FakeClient()
        client.failure = AviaryError(.capacity, message: "The inbox is full.")
        let (drop, _) = model(place, client)
        await drop.takePromised(running: true) { folder in
            let file = folder.appendingPathComponent("shot.png")
            try? Data("x".utf8).write(to: file)
            return [file]
        }
        #expect(client.calls.count == 1)
        #expect(Self.folders(in: place.root).isEmpty)
    }

    @Test func aPictureWithTextIsNotTakenAndTypesDecideAlone() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.declareTypes([.png, .string], owner: nil)
        board.setData(try Self.png(), forType: .png)
        board.setString("caption", forType: .string)
        #expect(!RunFileDrop.canTake(board))
        board.clearContents()
        // Declared but never provided: the types alone decide, the data is not read.
        board.declareTypes([.tiff], owner: nil)
        #expect(RunFileDrop.canTake(board))
    }

    @Test func aPromiseOnAStoppedRunWritesNothing() async throws {
        let place = try Place()
        let client = FakeClient()
        let (drop, _) = model(place, client)
        let seen = SeenFolder()
        await drop.takePromised(running: false) { folder in
            seen.set(folder, mode: nil)
            return []
        }
        #expect(seen.folder == nil)
        #expect(drop.phase == .failed(RunFileDrop.notRunning))
    }

    @Test func thePageTakesFileProvidersInOrder() async throws {
        let place = try Place()
        let a = try place.file("out/a.txt")
        let b = try place.file("out/b.txt")
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        await drop.take(
            providers: [NSItemProvider(object: a as NSURL), NSItemProvider(object: b as NSURL)],
            running: true)
        #expect(client.calls == [[a.standardizedFileURL, b.standardizedFileURL]])
        #expect(typed() == ["/mnt/share/inbox/1-a.txt /mnt/share/inbox/2-b.txt"])
    }

    @Test func thePageTakesAPictureProvider() async throws {
        let place = try Place()
        let client = FakeClient()
        let (drop, typed) = model(place, client)
        let provider = NSItemProvider(
            item: try Self.png() as NSData, typeIdentifier: UTType.png.identifier)
        await drop.take(providers: [provider], running: true)
        #expect(client.calls.first?.first?.lastPathComponent == RunFileDrop.pastedImageName)
        #expect(typed() == ["/mnt/share/inbox/1-pasted-image.png"])
    }
}

/// What a fake promise saw, read back on the test's side.
final class SeenFolder: @unchecked Sendable {
    private let lock = NSLock()
    private var _folder: URL?
    private var _mode: Int?
    var folder: URL? { lock.withLock { _folder } }
    var mode: Int? { lock.withLock { _mode } }
    func set(_ folder: URL, mode: Int?) { lock.withLock { (_folder, _mode) = (folder, mode) } }
}
