import Foundation
import Testing

@testable import AviaryKit

/// The shared fixtures of the bulk channel, in `tests/fixtures/vsock/bulk/`.
enum BulkFixtures {
    struct FixtureFrame: Decodable, Sendable {
        let type: String
        let path: String?
        let mode: Int?
        let size: Int?
        let hex: String?
        let files: Int?
        let bytes: Int?
        let skipped: Int?

        var frame: BulkFrame? {
            switch type {
            case "file":
                return .file(path: path ?? "", mode: mode ?? -1, size: size ?? -1)
            case "data":
                return .data(BulkFixtures.bytes(fromHex: hex ?? ""))
            case "end":
                return .end(files: files ?? -1, bytes: bytes ?? -1, skipped: skipped ?? -1)
            case "abort":
                return .abort
            default:
                return nil
            }
        }
    }

    struct Result: Decodable, Sendable, Equatable {
        let files: Int
        let bytes: Int
        let skipped: Int
    }

    struct Stream: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let file: String
        let persist: [String]
        let expect: String
        let reason: String
        let frames: [FixtureFrame]?
        let result: Result?

        var testDescription: String { name }
    }

    struct Control: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let file: String
        let expect: String
        let reason: String

        var testDescription: String { name }
    }

    struct Index: Decodable, Sendable {
        let limits: [String: Int]
        let streams: [Stream]
        let control: [Control]
    }

    static let index: Index? = {
        let url = GuestFixtures.folder.appending(path: "bulk/cases.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Index.self, from: data)
    }()

    static func bytes(fromHex text: String) -> [UInt8] {
        var out: [UInt8] = []
        var high: UInt8?
        for c in text.utf8 {
            let v: UInt8 = c <= 0x39 ? c - 0x30 : c - 0x61 + 10
            if let h = high {
                out.append(h << 4 | v)
                high = nil
            } else {
                high = v
            }
        }
        return out
    }

    /// Reads a whole stream as the host will: frames, decode, the receiver's checks.
    static func run(_ raw: [UInt8], persist: [String]) -> (
        frames: [BulkFrame], receiver: BulkReceiver, error: AviaryError?
    ) {
        var decoder = BulkFrame.makeDecoder()
        var receiver = BulkReceiver(persist: persist)
        var frames: [BulkFrame] = []
        var input = raw[...]
        do throws(AviaryError) {
            while let frame = try decoder.next(from: &input) {
                let message = try BulkFrame.decode(frame)
                frames.append(message)
                try receiver.take(message)
            }
            try decoder.finish()
            try receiver.finish()
        } catch {
            return (frames, receiver, error)
        }
        return (frames, receiver, nil)
    }
}

struct BulkFrameTests {
    @Test func theFixturesAreFound() throws {
        let index = try #require(BulkFixtures.index)
        #expect(index.streams.count == 54)
        #expect(index.control.count == 4)
    }

    @Test func limitsMatchTheSharedFixture() throws {
        let index = try #require(BulkFixtures.index)
        #expect(
            index.limits == [
                "payloadBytes": BulkLimits.payloadBytes, "files": BulkLimits.files,
                "fileBytes": BulkLimits.fileBytes, "totalBytes": BulkLimits.totalBytes,
                "pathBytes": BulkLimits.pathBytes, "modeMax": BulkLimits.modeMax,
                "skippedMax": BulkLimits.skippedMax, "persistEntries": BulkLimits.persistEntries,
                "persistEntryBytes": BulkLimits.persistEntryBytes,
            ])
    }

    @Test(arguments: BulkFixtures.index?.streams ?? [])
    func stream(_ fixture: BulkFixtures.Stream) throws {
        let raw = try GuestFixtures.hex("bulk/" + fixture.file)
        let (frames, receiver, error) = BulkFixtures.run(raw, persist: fixture.persist)
        if fixture.expect == "refuse" {
            #expect(error != nil, "accepted: \(fixture.reason)")
            return
        }
        let want = try (fixture.frames ?? []).map { try #require($0.frame) }
        #expect(frames == want)
        var encoded: [UInt8] = []
        for frame in want {
            encoded += try frame.frame().encoded()
        }
        #expect(encoded == raw, "the encoding differs from the fixture")
        if fixture.expect == "abort" {
            #expect(error != nil && receiver.aborted)
            return
        }
        #expect(error == nil)
        let result = try #require(fixture.result)
        #expect(
            receiver.result
                == BulkResult(files: result.files, bytes: result.bytes, skipped: result.skipped))
    }

    @Test(arguments: BulkFixtures.index?.control ?? [])
    func control(_ fixture: BulkFixtures.Control) throws {
        let url = GuestFixtures.folder.appending(path: "bulk/\(fixture.file).json")
        let payload = [UInt8](try Data(contentsOf: url))
        if fixture.expect != "value" {
            #expect(throws: AviaryError.self) { try AgentStateRequest.decode(payload: payload) }
            return
        }
        let request = try AgentStateRequest.decode(payload: payload)
        #expect(try request.payload() == payload)
        // The M2a host messages stay as they were.
        #expect(throws: AviaryError.self) { try HostControlMessage.decode(payload: payload) }
    }

    @Test func otherMessagesAreNotStateRequests() {
        for text in [#"{"type":"poweroff"}"#, #"{"type":"collectstate"}"#, #"[]"#] {
            #expect(throws: AviaryError.self) {
                try AgentStateRequest.decode(payload: Array(text.utf8))
            }
        }
    }

    /// Every malformed frame is refused, one by one.
    @Test func malformedFramesAreRefused() throws {
        func file(_ path: [UInt8], mode: UInt16 = 0o600, size: UInt64 = 0) throws -> Frame {
            var p: [UInt8] = [UInt8(mode >> 8), UInt8(mode & 0xFF)]
            for shift in stride(from: 56, through: 0, by: -8) {
                p.append(UInt8(truncatingIfNeeded: size >> UInt64(shift)))
            }
            return try Frame(type: BulkFrameType.file, payload: p + path)
        }
        let frames: [Frame] = [
            try Frame(type: 0x00, payload: []),
            try Frame(type: 0x05, payload: []),
            try Frame(type: BulkFrameType.data, payload: []),
            try Frame(
                type: BulkFrameType.data, payload: [UInt8](repeating: 0, count: 256 * 1024 + 1)),
            try Frame(type: BulkFrameType.file, payload: [UInt8](repeating: 0, count: 10)),
            try Frame(type: BulkFrameType.file, payload: [UInt8](repeating: 0, count: 5)),
            try file(Array(repeating: 0x61, count: 1025)),
            try file(Array("a".utf8), mode: 0o4755),
            try file(Array("a".utf8), mode: 0o1000),
            try file(Array("a".utf8), size: UInt64(BulkLimits.fileBytes) + 1),
            try file(Array("a".utf8), size: UInt64.max),
            try file(Array("/a".utf8)),
            try file(Array("../a".utf8)),
            try file(Array("a/./b".utf8)),
            try file(Array("a//b".utf8)),
            try file(Array("a/".utf8)),
            try file([0x61, 0x00, 0x62]),
            try file([0x61, 0x0A]),
            try file([0x61, 0xFF]),
            try file([0xC0, 0xAF]),
            try file([0xED, 0xA0, 0x80]),
            try Frame(type: BulkFrameType.end, payload: [UInt8](repeating: 0, count: 15)),
            try Frame(type: BulkFrameType.end, payload: [UInt8](repeating: 0, count: 17)),
            try Frame(
                type: BulkFrameType.end,
                payload: [0, 0, 0x4E, 0x21] + [UInt8](repeating: 0, count: 12)),
            try Frame(
                type: BulkFrameType.end,
                payload: [0, 0, 0, 0, 0, 0, 0, 0, 0x10, 0, 0, 1, 0, 0, 0, 0]),
            try Frame(type: BulkFrameType.abort, payload: [0]),
        ]
        for frame in frames {
            #expect(throws: AviaryError.self, "\(frame.type) \(frame.payload.prefix(24))") {
                try BulkFrame.decode(frame)
            }
        }
        // The decoder refuses an unknown type and a payload over the limit from the header.
        for header: [UInt8] in [[0, 0, 0, 0, 0x05], [0, 4, 0, 1, BulkFrameType.data]] {
            var decoder = BulkFrame.makeDecoder()
            var input = header[...]
            #expect(throws: AviaryError.self) { _ = try decoder.next(from: &input) }
        }
    }

    @Test func theEncoderRefusesValuesOutOfRange() {
        let frames: [BulkFrame] = [
            .file(path: "", mode: 0o600, size: 0), .file(path: "a", mode: 0o1000, size: 0),
            .file(path: "a", mode: -1, size: 0), .file(path: "a", mode: 0, size: -1),
            .file(path: "a", mode: 0, size: BulkLimits.fileBytes + 1),
            .file(path: "a/../b", mode: 0, size: 0), .data([]),
            .data(Array(repeating: 0, count: BulkLimits.payloadBytes + 1)),
            .end(files: BulkLimits.files + 1, bytes: 0, skipped: 0),
            .end(files: 0, bytes: BulkLimits.totalBytes + 1, skipped: 0),
            .end(files: 0, bytes: 0, skipped: BulkLimits.skippedMax + 1),
        ]
        for frame in frames {
            #expect(throws: AviaryError.self) { _ = try frame.frame() }
            var receiver = BulkReceiver(persist: ["~/a"])
            #expect(throws: AviaryError.self) { try receiver.take(frame) }
        }
    }

    /// Two paths Swift finds equal are two files on the guest: the receiver compares bytes.
    @Test func pathsAreComparedByBytes() throws {
        var receiver = BulkReceiver(persist: ["~/s"])
        try receiver.take(.file(path: "s/caf\u{E9}", mode: 0o600, size: 0))
        try receiver.take(.file(path: "s/cafe\u{301}", mode: 0o600, size: 0))
        try receiver.take(.end(files: 2, bytes: 0, skipped: 0))
        #expect(receiver.result.files == 2)
        // And a persist entry in one form does not take a record in the other.
        var other = BulkReceiver(persist: ["~/caf\u{E9}"])
        #expect(throws: AviaryError.self) {
            try other.take(.file(path: "cafe\u{301}/a", mode: 0o600, size: 0))
        }
    }

    @Test func theFileCountLimit() throws {
        var receiver = BulkReceiver(persist: ["~/s"])
        for i in 0..<BulkLimits.files {
            try receiver.take(.file(path: "s/\(i)", mode: 0o600, size: 0))
        }
        #expect(throws: AviaryError.self) {
            try receiver.take(.file(path: "s/over", mode: 0o600, size: 0))
        }
    }

    @Test func theTotalLimit() throws {
        var receiver = BulkReceiver(persist: ["~/s"])
        let chunk = BulkFrame.data(Array(repeating: 0, count: BulkLimits.payloadBytes))
        for i in 0..<(BulkLimits.totalBytes / BulkLimits.fileBytes) {
            try receiver.take(.file(path: "s/\(i)", mode: 0o600, size: BulkLimits.fileBytes))
            for _ in 0..<(BulkLimits.fileBytes / BulkLimits.payloadBytes) {
                try receiver.take(chunk)
            }
        }
        var atLimit = receiver
        try atLimit.take(.file(path: "s/empty", mode: 0o600, size: 0))
        #expect(throws: AviaryError.self) {
            try receiver.take(.file(path: "s/over", mode: 0o600, size: 1))
        }
        // An error is final.
        #expect(throws: AviaryError.self) {
            try receiver.take(.end(files: 4, bytes: 0, skipped: 0))
        }
        #expect(throws: AviaryError.self) { try receiver.finish() }
    }

    @Test func persistIsChecked() throws {
        let bad: [[String]] = [
            ["~/a", "~/a"], ["~/a", "~/a/b"], ["~/a/b", "~/a"], ["~/"], ["a"], ["~/a/./b"],
            ["~/a/"], ["~//a"], ["~/" + String(repeating: "a", count: 513)],
            (0..<9).map { "~/d\($0)" },
        ]
        for entries in bad {
            #expect(throws: AviaryError.self) {
                try WireCheck(context: "configureRun").persist(entries)
            }
        }
        try WireCheck(context: "configureRun").persist(["~/a", "~/ab", "~/.claude"])
        // NFC and NFD forms are two entries, as on the guest.
        try WireCheck(context: "configureRun").persist(["~/caf\u{E9}", "~/cafe\u{301}"])
    }

    /// `PersistEntry.check` is the one check (ruling T16). Each case agrees with the guest's
    /// `ValidatePersist`; the shared configure-run-persist fixtures check the same on the wire.
    @Test func persistEntryCheckNamesTheEntryRefused() {
        let cases: [([String], String?, String)] = [
            (["~/a", "~/a/b"], "~/a/b", "lie one below the other"),
            (["~/a/b", "~/a"], "~/a", "lie one below the other"),
            (["~/a", "~/a"], "~/a", "listed twice"),
            (["~/a\u{1B}b"], "~/a\u{1B}b", "control character"),
            (["~/a\u{85}b"], "~/a\u{85}b", "control character"),
            (["~/a\u{7F}b"], "~/a\u{7F}b", "control character"),
            (["~/" + String(repeating: "a", count: 513)], nil, "513 bytes"),
            (["~/"], "~/", "no path"),
            (["a"], "a", "~/"),
            ((0..<9).map { "~/d\($0)" }, nil, "at most 8"),
        ]
        for (entries, entry, reason) in cases {
            do {
                try PersistEntry.check(entries)
                Issue.record("accepted \(entries)")
            } catch {
                if let entry, !entry.hasPrefix("~/aaaa") {
                    #expect(error.entry == entry)
                }
                #expect(error.description.contains(reason), "\(error.description)")
            }
        }
    }

    @Test func persistEntryCheckAcceptsFilesSiblingsAndTheLongestEntry() throws {
        let entries = ["~/.claude.json", "~/a", "~/ab", "~/" + String(repeating: "a", count: 512)]
        let relative = try PersistEntry.check(entries)
        #expect(relative == entries.map { Array($0.utf8.dropFirst(2)) })
        #expect(PersistEntry.isAtOrBelow(Array(".claude.json".utf8), relative[0]))
        #expect(!PersistEntry.isAtOrBelow(Array(".claude.jsonx".utf8), relative[0]))
    }

    /// Review C-2: a record that equals a file entry passes the receiver.
    @Test func receiverTakesARecordThatIsAFileEntry() throws {
        var receiver = BulkReceiver(persist: ["~/.claude.json"])
        try receiver.take(.file(path: ".claude.json", mode: 0o600, size: 2))
        try receiver.take(.data(Array("{}".utf8)))
        try receiver.take(.end(files: 1, bytes: 2, skipped: 0))
        try receiver.finish()
    }

    private static func received(_ paths: [String]) -> AviaryError? {
        var receiver = BulkReceiver(persist: ["~/s"])
        do {
            for path in paths { try receiver.take(.file(path: path, mode: 0o600, size: 0)) }
            try receiver.take(.end(files: paths.count, bytes: 0, skipped: 0))
            try receiver.finish()
            return nil
        } catch {
            return error
        }
    }

    /// Ruling T17, D-1: a file that another record needs as a folder is refused, whichever of
    /// the two came first. A hostile guest sends `x/y`, then `x`, to make every later restore
    /// fail.
    @Test(arguments: [
        ["s/x/y", "s/x"], ["s/x", "s/x/y"], ["s/x.y", "s/x-y/z", "s/x/z", "s/x"],
        ["s/x", "s/x.y", "s/x-y", "s/x/deep/er"], ["s/a/b/c", "s/q", "s/a/b"],
    ])
    func aFileThatIsTheFolderOfAnotherRecordIsRefused(_ paths: [String]) throws {
        let error = try #require(Self.received(paths))
        // A record after its file is refused at once; a file after its record at the end.
        let text = error.description
        #expect(
            text.contains("is also the folder of another record")
                || text.contains("a record below a file that was sent before"), "\(text)")
    }

    /// Names that only share bytes with another, with `.` and `-` sorting before `/`.
    @Test(arguments: [
        ["s/x", "s/x.y"], ["s/x.y", "s/x"], ["s/x", "s/x-y/z"], ["s/x-y/z", "s/x"],
        ["s/x", "s/x.y", "s/x-y/z", "s/xy/z", "s/x0"], ["s/a/b", "s/a/bc/d", "s/a/b.c/d"],
    ])
    func aNameThatOnlySharesAPrefixIsAccepted(_ paths: [String]) {
        #expect(Self.received(paths) == nil)
    }

    /// The case only the end frame can find: the file comes after the record below it.
    @Test func aFileAfterARecordBelowItIsRefusedAtTheEndFrame() throws {
        var receiver = BulkReceiver(persist: ["~/s"])
        try receiver.take(.file(path: "s/x.y", mode: 0o600, size: 0))
        try receiver.take(.file(path: "s/x/y", mode: 0o600, size: 0))
        try receiver.take(.file(path: "s/x", mode: 0o600, size: 0))
        #expect(throws: AviaryError.self) {
            try receiver.take(.end(files: 3, bytes: 0, skipped: 0))
        }
        #expect(!receiver.done)
        #expect(throws: AviaryError.self) { try receiver.finish() }
    }

    @Test func theNeighbourCheckFindsTheParentInBothOrders() {
        let bytes: ([String]) -> [[UInt8]] = { $0.map { Array($0.utf8) } }
        #expect(BulkPathOrder.fileAboveRecord(bytes(["x.y", "x", "x/z"])) == Array("x".utf8))
        #expect(BulkPathOrder.fileAboveRecord(bytes(["x", "x.y", "x-y/z"])) == nil)
        #expect(BulkPathOrder.fileAboveRecord(bytes([])) == nil)
    }
}
