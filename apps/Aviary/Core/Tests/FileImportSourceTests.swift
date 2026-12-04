import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryAppCore

/// The app's side of ruling I2: only regular files are opened, without following a link, and
/// the limits are kept before anything is sent. A fake `FileImportClient` stands in for tests
/// of the views.
@Suite struct FileImportSourceTests {
    final class Place {
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-import-src-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func file(_ name: String, _ text: String = "x") throws -> URL {
            let url = root.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }
    }

    private func refused(_ code: AviaryError.Code, _ urls: [URL]) {
        do {
            let handles = try FileImportSource.open(urls)
            Issue.record("expected \(code), opened \(handles.count)")
        } catch {
            #expect((error as? AviaryError)?.code == code, "\(error)")
        }
    }

    @Test func regularFilesOpen() throws {
        let p = try Place()
        let handles = try FileImportSource.open([try p.file("a", "one"), try p.file("b", "two")])
        #expect(handles.count == 2)
        #expect(try handles[1].readToEnd() == Data("two".utf8))
    }

    @Test func aFolderIsRefused() throws {
        let p = try Place()
        refused(.invalidState, [p.root])
    }

    @Test func aLinkIsRefusedEvenToARegularFile() throws {
        let p = try Place()
        let target = try p.file("t")
        let link = p.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        refused(.invalidState, [link])
    }

    @Test func aDeviceIsRefused() {
        refused(.invalidState, [URL(fileURLWithPath: "/dev/zero")])
    }

    @Test func aPipeIsRefusedWithoutHanging() throws {
        let p = try Place()
        let fifo = p.root.appendingPathComponent("fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        refused(.invalidState, [fifo])
    }

    @Test func moreThanTwentyFilesAndNoneAreRefused() throws {
        let p = try Place()
        let url = try p.file("a")
        refused(.capacity, Array(repeating: url, count: 21))
        refused(.invalidState, [])
        #expect(try FileImportSource.open(Array(repeating: url, count: 20)).count == 20)
    }

    @Test func aFileOver100MBIsRefused() throws {
        let p = try Place()
        // Sparse: no real 100 MB are written.
        let url = p.root.appendingPathComponent("big")
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(FileImportLimits.maxFileBytes) + 1)
        try handle.close()
        refused(.capacity, [url])
    }

    @Test func aFakeClientTakesTheCallsOfTheViews() async throws {
        final class Fake: FileImportClient, @unchecked Sendable {
            var calls: [(String, [URL])] = []
            func importFiles(runId: String, files: [URL]) async throws -> [String] {
                calls.append((runId, files))
                return files.map { FileImportLimits.guestFolder + "/1-" + $0.lastPathComponent }
            }
        }
        let fake = Fake()
        let client: any FileImportClient = fake
        let paths = try await client.importFiles(
            runId: "run-1", files: [URL(fileURLWithPath: "/tmp/a.png")])
        #expect(paths == ["/mnt/share/inbox/1-a.png"])
        #expect(fake.calls.count == 1)
    }
}
