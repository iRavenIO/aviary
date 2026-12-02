import AviaryKit
import Foundation
import Testing

@testable import AviaryTelemetry

/// The terminal recording `terminal.cast` (spec 13.9, 13.13; plan ruling T4). The bytes come
/// from the guest, so most of these tests feed hostile input.
@Suite struct CastRecorderTests {
    /// A fresh run folder under the system's temporary folder, never under the home folder.
    final class Folder {
        let url: URL
        var path: String { url.path }
        var cast: URL { url.appendingPathComponent(CastRecorder.fileName) }

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-cast-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }

        deinit { try? FileManager.default.removeItem(at: url) }

        func recorder(
            clock: ManualClock = ManualClock(), columns: Int = 80, rows: Int = 24,
            limit: Int = CastRecorder.maximumBytes
        ) -> CastRecorder {
            CastRecorder(
                runFolderPath: path, columns: columns, rows: rows, clock: clock,
                startTime: Date(timeIntervalSince1970: 1_700_000_000), limit: limit)
        }

        func bytes() throws -> [UInt8] { Array(try Data(contentsOf: cast)) }

        /// Every line of the file, each parsed as JSON. Fails the test if one does not parse.
        func lines() throws -> [Any] {
            let data = try Data(contentsOf: cast)
            #expect(data.last == UInt8(ascii: "\n"))
            return try data.split(separator: UInt8(ascii: "\n")).map {
                try JSONSerialization.jsonObject(with: Data($0), options: [])
            }
        }

        /// The events after the header, as (time, kind, text).
        func events() throws -> [(Double, String, String)] {
            try lines().dropFirst().map { line in
                let array = try #require(line as? [Any])
                #expect(array.count == 3)
                return (
                    try #require((array[0] as? NSNumber)?.doubleValue),
                    try #require(array[1] as? String), try #require(array[2] as? String)
                )
            }
        }
    }

    @Test func headerLineIsAsciicastVersion2() throws {
        let folder = try Folder()
        let recorder = folder.recorder(columns: 132, rows: 43)
        #expect(recorder.isRecording)
        recorder.close()
        let lines = try folder.lines()
        #expect(lines.count == 1)
        let header = try #require(lines[0] as? [String: Any])
        #expect(header.count == 4)
        #expect(header["version"] as? Int == 2)
        #expect(header["width"] as? Int == 132)
        #expect(header["height"] as? Int == 43)
        #expect(header["timestamp"] as? Int == 1_700_000_000)
    }

    @Test func outputAndResizeBecomeEvents() throws {
        let folder = try Folder()
        let clock = ManualClock()
        let recorder = folder.recorder(clock: clock)
        clock.advance(by: .milliseconds(1_500))
        recorder.output(Array("hello".utf8))
        clock.advance(by: .seconds(2))
        recorder.resize(cols: 100, rows: 40)
        recorder.output([])
        recorder.close()
        let events = try folder.events()
        #expect(events.count == 2)
        #expect(events[0] == (1.5, "o", "hello"))
        #expect(events[1] == (3.5, "r", "100x40"))
        let text = String(decoding: try folder.bytes(), as: UTF8.self)
        #expect(text.contains("[1.500000,\"o\",\"hello\"]\n"))
    }

    @Test func aResizeOutOfRangeIsIgnored() throws {
        let folder = try Folder()
        let recorder = folder.recorder()
        recorder.resize(cols: 0, rows: 24)
        recorder.resize(cols: 80, rows: 70_000)
        recorder.close()
        #expect(try folder.events().isEmpty)
    }

    @Test func aCharacterSplitAcrossFramesIsJoined() throws {
        let folder = try Folder()
        let recorder = folder.recorder()
        let euro: [UInt8] = [0xE2, 0x82, 0xAC]
        let bird = Array("\u{1F426}".utf8)
        recorder.output([UInt8(ascii: "a")] + euro.prefix(2))
        recorder.output(Array(euro.suffix(1)) + [bird[0]])
        recorder.output([bird[1]])
        recorder.output([bird[2], bird[3], UInt8(ascii: "z")])
        recorder.close()
        let texts = try folder.events().map(\.2)
        #expect(texts.joined() == "a\u{20AC}\u{1F426}z")
        #expect(!texts.joined().contains("\u{FFFD}"))
    }

    @Test func wrongBytesBecomeTheReplacementCharacter() throws {
        let folder = try Folder()
        let recorder = folder.recorder()
        recorder.output([0x61, 0xFF, 0x62, 0xC0, 0xAF])
        // A lead byte followed in the next frame by a byte that cannot continue it.
        recorder.output([0xE2])
        recorder.output([0x41])
        // A surrogate (ED A0 80) is not valid UTF-8.
        recorder.output([0xED, 0xA0, 0x80])
        // A sequence still open at close.
        recorder.output([0xF0, 0x9F])
        recorder.close()
        let text = try folder.events().map(\.2).joined()
        #expect(text.hasPrefix("a\u{FFFD}b"))
        #expect(text.contains("\u{FFFD}A"))
        #expect(text.hasSuffix("\u{FFFD}"))
        #expect(text.unicodeScalars.allSatisfy { $0.value < 0xD800 || $0.value > 0xDFFF })
    }

    @Test func controlBytesAndQuotesAreEscaped() throws {
        let folder = try Folder()
        let recorder = folder.recorder()
        let hostile =
            "\u{1B}]52;c;aGk=\u{07}\"],[0,\"o\",\"x\"]\n\\\u{0}\u{7F}\r\t\u{2028}\u{9B}31m"
        recorder.output(Array(hostile.utf8))
        recorder.close()
        let raw = try folder.bytes()
        // The only byte below 0x20 in the file is the newline that ends each line, and there are
        // exactly two lines: the guest cannot start a line of its own.
        #expect(raw.filter { $0 < 0x20 || $0 == 0x7F }.allSatisfy { $0 == UInt8(ascii: "\n") })
        #expect(raw.filter { $0 == UInt8(ascii: "\n") }.count == 2)
        // No raw C1 control character either: in UTF-8 those are C2 80 to C2 9F (review A 2.1).
        #expect(!zip(raw, raw.dropFirst()).contains { $0 == 0xC2 && (0x80...0x9F).contains($1) })
        #expect(String(decoding: raw, as: UTF8.self).contains("\\u009b31m"))
        let events = try folder.events()
        #expect(events.count == 1)
        #expect(events[0].1 == "o")
        #expect(events[0].2 == hostile)
    }

    @Test func theSizeLimitWritesOneLastEventAndStops() throws {
        let folder = try Folder()
        let limit = 4_096
        let recorder = folder.recorder(limit: limit)
        let chunk = [UInt8](repeating: UInt8(ascii: "x"), count: 300)
        for _ in 0..<50 { recorder.output(chunk) }
        #expect(!recorder.isRecording)
        #expect(recorder.stopReason?.contains("cut") == true)
        let size = try folder.bytes().count
        #expect(size <= limit)
        #expect(size == recorder.bytesWritten)
        let events = try folder.events()
        #expect(events.count >= 2)
        #expect(events.last?.2 == CastRecorder.cutText)
        #expect(events.dropLast().allSatisfy { $0.2 == String(repeating: "x", count: 300) })
        recorder.output(chunk)
        recorder.close()
        #expect(try folder.bytes().count == size)
    }

    @Test func theLimitHoldsForFramesFullOfControlBytes() throws {
        // Each control byte grows six times when escaped; the file must still stay under the limit.
        let folder = try Folder()
        let limit = 64 * 1024
        let recorder = folder.recorder(limit: limit)
        let frame = [UInt8](repeating: 0x01, count: GuestLimits.terminalPayloadBytes)
        recorder.output(frame)
        recorder.output([0x01])
        #expect(!recorder.isRecording)
        #expect(try folder.bytes().count <= limit)
        #expect(try folder.events().last?.2 == CastRecorder.cutText)
    }

    @Test func anExistingFileIsRefusedAndLeftAlone() throws {
        let folder = try Folder()
        try Data("keep".utf8).write(to: folder.cast)
        let recorder = folder.recorder()
        #expect(!recorder.isRecording)
        #expect(recorder.stopReason?.contains("already exists") == true)
        recorder.output(Array("guest".utf8))
        recorder.resize(cols: 10, rows: 10)
        recorder.close()
        #expect(String(decoding: try folder.bytes(), as: UTF8.self) == "keep")
    }

    @Test func aSymbolicLinkAtTheNameIsRefused() throws {
        let folder = try Folder()
        let outside = try Folder()
        let target = outside.url.appendingPathComponent("victim")
        try Data("victim".utf8).write(to: target)
        let missing = outside.url.appendingPathComponent("not-there")

        try FileManager.default.createSymbolicLink(at: folder.cast, withDestinationURL: target)
        let first = folder.recorder()
        #expect(!first.isRecording)
        // The sentence names the link, not "already exists" (review A 2.3).
        #expect(first.stopReason?.contains("symbolic link") == true)
        first.output(Array("guest".utf8))
        first.close()
        #expect(String(decoding: try Data(contentsOf: target), as: UTF8.self) == "victim")

        try FileManager.default.removeItem(at: folder.cast)
        try FileManager.default.createSymbolicLink(at: folder.cast, withDestinationURL: missing)
        let second = folder.recorder()
        #expect(!second.isRecording)
        #expect(second.stopReason?.contains("symbolic link") == true)
        second.output(Array("guest".utf8))
        second.close()
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test func aRunFolderThatIsASymbolicLinkIsRefused() throws {
        let parent = try Folder()
        let real = try Folder()
        let link = parent.url.appendingPathComponent("run")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real.url)
        let recorder = CastRecorder(
            runFolderPath: link.path, columns: 80, rows: 24, clock: ManualClock())
        #expect(!recorder.isRecording)
        #expect(recorder.stopReason != nil)
        recorder.output(Array("guest".utf8))
        recorder.close()
        #expect(!FileManager.default.fileExists(atPath: real.cast.path))
    }

    @Test func theFileHasMode0600() throws {
        let folder = try Folder()
        let recorder = folder.recorder()
        recorder.close()
        var info = stat()
        #expect(lstat(folder.cast.path, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o600)
        #expect(info.st_mode & S_IFMT == S_IFREG)
    }

    @Test func eventsAfterCloseAreIgnored() throws {
        let folder = try Folder()
        let recorder = folder.recorder()
        recorder.output(Array("before".utf8))
        recorder.close()
        let size = try folder.bytes().count
        recorder.output(Array("after".utf8))
        recorder.resize(cols: 1, rows: 1)
        recorder.close()
        #expect(try folder.bytes().count == size)
        #expect(!recorder.isRecording)
        #expect(recorder.stopReason == nil)
        #expect(try folder.events().map(\.2) == ["before"])
    }

    @Test func everyLineParsesForRandomGuestBytes() throws {
        let folder = try Folder()
        let clock = ManualClock()
        let recorder = folder.recorder(clock: clock)
        var generator = SystemRandomNumberGenerator()
        for round in 0..<300 {
            clock.advance(by: .microseconds(Int.random(in: 0...2_000_000, using: &generator)))
            if round % 17 == 0 {
                recorder.resize(cols: Int.random(in: 1...500), rows: Int.random(in: 1...200))
            }
            let count = Int.random(in: 0...512, using: &generator)
            recorder.output((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
        }
        recorder.close()
        let events = try folder.events()
        #expect(!events.isEmpty)
        var last = 0.0
        for event in events {
            #expect(event.1 == "o" || event.1 == "r")
            #expect(event.0 >= last)
            last = event.0
        }
    }

    @Test func everyC1ControlCharacterIsEscaped() {
        for value in UInt32(0x80)...0x9F {
            let scalar = Unicode.Scalar(value)!
            let hex = String(value, radix: 16)
            #expect(CastRecorder.jsonString(String(Character(scalar))) == "\"\\u00\(hex)\"")
        }
        #expect(CastRecorder.jsonString("\u{A0}") == "\"\u{A0}\"")
    }

    /// Counts the calls of an injected write and decides what each one does.
    final class WriteScript {
        var calls = 0
        let step: (Int, Int32, UnsafeRawPointer, Int) -> Int
        init(_ step: @escaping (Int, Int32, UnsafeRawPointer, Int) -> Int) { self.step = step }
        func call(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
            calls += 1
            return step(calls, fd, buffer, count)
        }
    }

    @Test func aWriteFailureAfterAPartialWriteEndsTheRecordingOnAWholeLine() throws {
        let folder = try Folder()
        // Call 1 writes the header, call 2 writes half of the event, call 3 fails with ENOSPC.
        let script = WriteScript { call, fd, buffer, count in
            switch call {
            case 1: return Darwin.write(fd, buffer, count)
            case 2: return Darwin.write(fd, buffer, count / 2)
            default:
                errno = ENOSPC
                return -1
            }
        }
        let recorder = CastRecorder(
            runFolderPath: folder.path, columns: 80, rows: 24, clock: ManualClock(),
            write: script.call)
        #expect(recorder.isRecording)
        let headerSize = try folder.bytes().count
        recorder.output(Array("guest output".utf8))
        #expect(script.calls == 3)
        #expect(!recorder.isRecording)
        let reason = try #require(recorder.stopReason)
        #expect(reason.contains(String(cString: strerror(ENOSPC))))
        // The half line was removed: the file is the header alone and every line parses.
        #expect(try folder.bytes().count == headerSize)
        #expect(recorder.bytesWritten == headerSize)
        #expect(try folder.lines().count == 1)
        // Later calls are ignored and do not write.
        recorder.output(Array("more".utf8))
        recorder.resize(cols: 100, rows: 40)
        recorder.close()
        #expect(script.calls == 3)
        #expect(recorder.stopReason == reason)
        #expect(try folder.bytes().count == headerSize)
    }

    @Test func aWriteThatWritesNothingIsAFailure() throws {
        let folder = try Folder()
        // Call 2 returns 0. A third call would mean the recorder tried again.
        let script = WriteScript { call, fd, buffer, count in
            switch call {
            case 1: return Darwin.write(fd, buffer, count)
            case 2: return 0
            default:
                errno = EIO
                return -1
            }
        }
        let recorder = CastRecorder(
            runFolderPath: folder.path, columns: 80, rows: 24, clock: ManualClock(),
            write: script.call)
        let headerSize = try folder.bytes().count
        recorder.output(Array("guest".utf8))
        #expect(script.calls == 2)
        #expect(!recorder.isRecording)
        #expect(recorder.stopReason?.contains("wrote nothing") == true)
        #expect(try folder.bytes().count == headerSize)
    }

    @Test func secondsHaveSixDecimals() {
        #expect(CastRecorder.seconds(.zero) == "0.000000")
        #expect(CastRecorder.seconds(.microseconds(1_234_567)) == "1.234567")
        #expect(CastRecorder.seconds(.seconds(42)) == "42.000000")
    }
}
