import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Synchronization
import Testing

@testable import AviaryImages

private final class Times: Sendable {
    private let value = Mutex<EpochMicroseconds>(1_795_000_000_000_000)
    var function: @Sendable () -> EpochMicroseconds { { self.value.withLock { $0 } } }
}

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("aviary-buildlog-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct BuildLogTests {
    @Test func everyLineHasATimeAndASource() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try BuildLog(folder: folder, now: Times().function)
        #expect(log.url.lastPathComponent == "build.log")
        log.note("started")
        log.console(ConsoleLine(time: 1_795_000_001_000_000, text: "[ OK ] Reached target"))
        log.stepOutput(StepOutput(index: 2, stream: .stdout, data: Array("one\ntw".utf8)))
        log.stepOutput(StepOutput(index: 2, stream: .stderr, data: Array("err\r\n".utf8)))
        log.stepOutput(StepOutput(index: 2, stream: .stdout, data: Array("o\nthree".utf8)))
        log.endStep(2)
        let text = String(decoding: try log.close(), as: UTF8.self)
        let stamp = ConsoleLine.timestamp(1_795_000_000_000_000)
        #expect(
            text == """
                \(stamp) aviaryd: started
                \(ConsoleLine.timestamp(1_795_000_001_000_000)) console: [ OK ] Reached target
                \(stamp) step 2 stdout: one
                \(stamp) step 2 stderr: err
                \(stamp) step 2 stdout: two
                \(stamp) step 2 stdout: three

                """)
        // The live file holds the same bytes.
        #expect(try Data(contentsOf: log.url) == Data(text.utf8))
    }

    @Test func aPartialLineIsWrittenAtTheClose() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try BuildLog(folder: folder, now: Times().function)
        log.stepOutput(StepOutput(index: 1, stream: .stdout, data: Array("no end".utf8)))
        let text = String(decoding: try log.close(), as: UTF8.self)
        #expect(text.hasSuffix(" step 1 stdout: no end\n"))
    }

    @Test func aLineLongerThanTheLimitIsCut() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try BuildLog(folder: folder, now: Times().function)
        let long = [UInt8](repeating: UInt8(ascii: "y"), count: BuildLog.maxLineBytes + 5)
        log.stepOutput(StepOutput(index: 1, stream: .stdout, data: long + Array("\nok\n".utf8)))
        let lines = String(decoding: try log.close(), as: UTF8.self).split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[0].hasSuffix(String(repeating: "y", count: BuildLog.maxLineBytes)))
        #expect(lines[1].hasSuffix(" step 1 stdout: yyyyy"))
        #expect(lines[2].hasSuffix(" step 1 stdout: ok"))
    }

    @Test func notesAfterTheCloseArePartOfTheContentsNotTheFile() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try BuildLog(folder: folder, now: Times().function)
        log.note("first")
        let closed = try log.close()
        log.note("late")
        log.console(ConsoleLine(time: 1, text: "dropped"))
        #expect(try log.close() == closed, "close is idempotent")
        let all = String(decoding: try log.contents(), as: UTF8.self)
        #expect(all.hasSuffix(" aviaryd: late\n"))
        #expect(!all.contains("dropped"))
        #expect(try Data(contentsOf: log.url) == closed)
    }

    @Test func twoLogsNeverShareAFile() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try BuildLog(folder: folder, now: Times().function)
        #expect(throws: AviaryError.self) {
            _ = try BuildLog(folder: folder, now: Times().function)
        }
    }

    @Test func theLogStopsTakingOutputAtItsLimitButKeepsNotes() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = try BuildLog(folder: folder, now: Times().function)
        let chunk = [UInt8](repeating: UInt8(ascii: "x"), count: 1023) + [UInt8(ascii: "\n")]
        let piece = Array(repeating: chunk, count: 1024).flatMap { $0 }
        for _ in 0..<(BuildLog.maxBytes / piece.count + 2) {
            log.stepOutput(StepOutput(index: 1, stream: .stdout, data: piece))
        }
        #expect(log.isTruncated)
        log.note("the reason")
        let data = try log.close()
        #expect(data.count < BuildLog.maxBytes + 4096)
        let text = String(decoding: data.suffix(400), as: UTF8.self)
        #expect(text.contains("The build log reached 32 MiB."))
        #expect(text.hasSuffix(" aviaryd: the reason\n"))
    }

    @Test func theLogIsStoredAsOneBlob() throws {
        let home = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let log = try BuildLog(folder: folder.buildingImages, now: Times().function)
        log.note("hello")
        let hash = try log.store(in: BlobStore(folder: folder))
        #expect(try BlobStore(folder: folder).get(hash: hash) == (try log.contents()))
    }

    @Test func appendingAddsOneNoteAfterAPartialLine() {
        let data = BuildLog.appending("why", to: Data("half".utf8), time: 0)
        let expected = "half\n1970-01-01T00:00:00.000000Z aviaryd: why\n"
        #expect(String(decoding: data, as: UTF8.self) == expected)
    }
}
