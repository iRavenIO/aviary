import AviaryKit
import Foundation
import Testing

@testable import AviaryWorkspace

/// Every record here plays a hostile guest.
@Suite struct AgentStateRecordsTests {
    static let persist = ["~/.claude/projects", "~/.claude/todos"]

    private func checker(_ limits: AgentStateLimits = .standard) throws -> AgentStateRecordChecker {
        try AgentStateRecordChecker(persist: Self.persist, limits: limits)
    }

    private func header(_ path: String, mode: UInt32 = 0o644, size: UInt64 = 0)
        -> AgentStateFileHeader
    {
        AgentStateFileHeader(path: path, mode: mode, byteCount: size)
    }

    private func expectRefused(
        _ code: AviaryError.Code, mentioning text: String, _ body: () throws -> Void
    ) {
        do {
            try body()
            Issue.record("accepted, but it should be refused")
        } catch let error as AviaryError {
            #expect(error.code == code)
            #expect(error.message.contains(text), "message: \(error.message)")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func acceptsFilesBelowPersistEntriesAndAMatchingEnd() throws {
        var check = try checker()
        try check.file(header(".claude/projects/p/s.jsonl", mode: 0o600, size: 5))
        try check.bytes(3)
        try check.bytes(2)
        try check.file(header(".claude/todos/t.json", size: 0))
        try check.end(count: 2, totalBytes: 5)
        #expect(check.isComplete)
        #expect(check.fileCount == 2)
        #expect(check.totalBytes == 5)
    }

    @Test(arguments: [
        ".claude/projects/../../.ssh/authorized_keys", ".claude/projects/a/..", "../x",
        ".claude/projects/./a",
    ])
    func refusesDotParts(_ path: String) throws {
        var check = try checker()
        expectRefused(.invalidState, mentioning: "part") { try check.file(header(path)) }
    }

    @Test(arguments: ["/etc/passwd", "/.claude/projects/a"])
    func refusesAbsolutePaths(_ path: String) throws {
        var check = try checker()
        expectRefused(.invalidState, mentioning: "absolute") { try check.file(header(path)) }
    }

    @Test(arguments: [
        // `.claude/projects` itself is accepted: a record may equal an entry (review C-2).
        ".bashrc", ".claude/settings.json", ".claude/projectsX/a",
        ".claude/todo", "x/.claude/projects/a",
    ])
    func refusesPathsOutsideEveryPersistEntry(_ path: String) throws {
        var check = try checker()
        expectRefused(.invalidState, mentioning: "not a persist entry or below one") {
            try check.file(header(path))
        }
    }

    /// Swift calls these two strings equal; the guest's file system does not.
    @Test func comparesPathsAsBytesNotAsCanonicalStrings() throws {
        var check = try AgentStateRecordChecker(persist: ["~/caf\u{E9}"])
        expectRefused(.invalidState, mentioning: "not a persist entry") {
            try check.file(header("cafe\u{301}/x"))
        }
    }

    @Test(arguments: [".claude/projects//a", ".claude/projects/a/", "", ".claude//projects/a"])
    func refusesEmptyParts(_ path: String) throws {
        var check = try checker()
        expectRefused(.invalidState, mentioning: "empty") { try check.file(header(path)) }
    }

    @Test func refusesNul() throws {
        var check = try checker()
        expectRefused(.invalidState, mentioning: "NUL") {
            try check.file(header(".claude/projects/a\u{0}b"))
        }
    }

    @Test func pathOf1024BytesIsAcceptedAnd1025Refused() throws {
        let prefix = ".claude/projects/"
        let edge = prefix + String(repeating: "x", count: 1_024 - prefix.utf8.count)
        #expect(edge.utf8.count == 1_024)
        var check = try checker()
        try check.file(header(edge))
        expectRefused(.invalidState, mentioning: "1025 bytes long") {
            try check.file(header(edge + "y"))
        }
    }

    @Test(arguments: [UInt32(0o4755), 0o2755, 0o1777, 0o100644, 0o120777])
    func refusesModesBeyondPermissionBits(_ mode: UInt32) throws {
        var check = try checker()
        expectRefused(.invalidState, mentioning: "permission bits") {
            try check.file(header(".claude/todos/a", mode: mode))
        }
    }

    @Test func fileCountLimitAtItsEdgeAndOnePast() throws {
        var check = try checker()
        for index in 0..<20_000 { try check.file(header(".claude/todos/\(index)")) }
        expectRefused(.capacity, mentioning: "more than 20000 files") {
            try check.file(header(".claude/todos/one-more"))
        }
        try check.end(count: 20_000, totalBytes: 0)
    }

    @Test func fileSizeLimitAtItsEdgeAndOnePast() throws {
        var check = try checker()
        try check.file(header(".claude/todos/edge", size: 64 << 20))
        try check.bytes(64 << 20)
        expectRefused(.capacity, mentioning: "larger than 67108864") {
            try check.file(header(".claude/todos/past", size: (64 << 20) + 1))
        }
    }

    @Test func totalLimitAtItsEdgeAndOnePast() throws {
        var check = try checker()
        for index in 0..<4 {
            try check.file(header(".claude/todos/\(index)", size: 64 << 20))
            try check.bytes(64 << 20)
        }
        #expect(check.totalBytes == 256 << 20)
        expectRefused(.capacity, mentioning: "together") {
            try check.file(header(".claude/todos/past", size: 1))
        }
    }

    @Test func refusesASizeThatWouldOverflowTheTotal() throws {
        let limits = AgentStateLimits(
            maxFiles: 10, maxFileBytes: .max, maxTotalBytes: .max, maxPathBytes: 1_024)
        var check = try checker(limits)
        try check.file(header(".claude/todos/a", size: .max))
        try check.bytes(0)
        var other = try checker(limits)
        try other.file(header(".claude/todos/a", size: 1))
        try other.bytes(1)
        expectRefused(.capacity, mentioning: "together") {
            try other.file(header(".claude/todos/b", size: .max))
        }
    }

    @Test func refusesAnEndThatDoesNotMatch() throws {
        var check = try checker()
        try check.file(header(".claude/todos/a", size: 4))
        try check.bytes(4)
        var wrongTotal = check
        expectRefused(.invalidState, mentioning: "end record says") {
            try wrongTotal.end(count: 1, totalBytes: 5)
        }
        var wrongCount = check
        expectRefused(.invalidState, mentioning: "end record says") {
            try wrongCount.end(count: 2, totalBytes: 4)
        }
        try check.end(count: 1, totalBytes: 4)
        expectRefused(.invalidState, mentioning: "came twice") {
            try check.end(count: 1, totalBytes: 4)
        }
        expectRefused(.invalidState, mentioning: "after the end") {
            try check.file(header(".claude/todos/b"))
        }
    }

    @Test func refusesTooManyOrTooFewBytes() throws {
        var check = try checker()
        try check.file(header(".claude/todos/a", size: 4))
        expectRefused(.invalidState, mentioning: "more bytes") { try check.bytes(5) }
        var early = try checker()
        try early.file(header(".claude/todos/a", size: 4))
        try early.bytes(3)
        var next = early
        expectRefused(.invalidState, mentioning: "before the previous") {
            try next.file(header(".claude/todos/b"))
        }
        expectRefused(.invalidState, mentioning: "not all sent") {
            try early.end(count: 1, totalBytes: 4)
        }
        var negative = try checker()
        try negative.file(header(".claude/todos/a", size: 4))
        expectRefused(.invalidState, mentioning: "more bytes") { try negative.bytes(-1) }
    }

    @Test func refusesAPathSentTwice() throws {
        var check = try checker()
        try check.file(header(".claude/todos/a"))
        expectRefused(.invalidState, mentioning: "twice") {
            try check.file(header(".claude/todos/a"))
        }
    }

    /// Ruling T17, D-1: a file that another file needs as a folder can never be restored. It
    /// is refused at the end record, whichever came first.
    @Test(arguments: [
        [".claude/todos/x/y", ".claude/todos/x"], [".claude/todos/x", ".claude/todos/x/y"],
        [".claude/todos/x.y", ".claude/todos/x/z/w", ".claude/todos/x"],
    ])
    func refusesAFileThatIsTheFolderOfAnotherFile(_ paths: [String]) throws {
        var check = try checker()
        for path in paths { try check.file(header(path)) }
        expectRefused(.invalidState, mentioning: "is also the folder of another file") {
            try check.end(count: UInt64(paths.count), totalBytes: 0)
        }
        #expect(!check.isComplete)
    }

    @Test(arguments: [
        [".claude/todos/x", ".claude/todos/x.y"], [".claude/todos/x-y/z", ".claude/todos/x"],
        [".claude/todos/x", ".claude/projects/x/y"],
    ])
    func acceptsNamesThatOnlyShareAPrefix(_ paths: [String]) throws {
        var check = try checker()
        for path in paths { try check.file(header(path)) }
        try check.end(count: UInt64(paths.count), totalBytes: 0)
        #expect(check.isComplete)
    }

    @Test func messagesDoNotCarryControlCharacters() throws {
        var check = try checker()
        do {
            try check.file(header("\u{1B}[31m/evil\n"))
            Issue.record("accepted")
        } catch let error as AviaryError {
            #expect(!error.message.contains("\u{1B}"))
            #expect(!error.message.contains("\n"))
        }
    }

    /// A record whose path equals an entry is a file entry (review C-2). Parts are whole.
    @Test(arguments: [".claude.json", ".config/x.toml"])
    func acceptsARecordThatIsAFileEntry(_ path: String) throws {
        var check = try AgentStateRecordChecker(persist: ["~/.claude.json", "~/.config/x.toml"])
        try check.file(header(path, size: 1))
        try check.bytes(1)
        try check.end(count: 1, totalBytes: 1)
        #expect(check.isComplete)
    }

    @Test(arguments: [".claude.jso", ".claude.jsonx", ".claude.json.bak", ".claude"])
    func refusesANameThatOnlySharesBytesWithAFileEntry(_ path: String) throws {
        var check = try AgentStateRecordChecker(persist: ["~/.claude.json"])
        expectRefused(.invalidState, mentioning: "not a persist entry") {
            try check.file(header(path))
        }
    }

    /// The store uses `PersistEntry.check` (review C-3): nesting, control characters and an
    /// entry over 512 bytes after `~/` are refused, with the entry named.
    @Test func checkerRefusesTheShapesTheGuestRefuses() {
        let cases: [([String], String)] = [
            (["~/.config", "~/.config/claude"], "~/.config/claude"),
            (["~/a\u{1B}b"], "control character"),
            (["~/" + String(repeating: "a", count: 513)], "513 bytes"),
        ]
        for (entries, named) in cases {
            expectRefused(.internal, mentioning: named) {
                _ = try AgentStateRecordChecker(persist: entries)
            }
        }
        #expect(throws: Never.self) {
            try AgentStateRecordChecker(persist: ["~/" + String(repeating: "a", count: 512)])
        }
    }

    @Test func checkerRefusesBadPersistEntries() {
        for entries in [["/etc"], ["~/a/../b"], ["~/a//b"], Array(repeating: "~/a", count: 2)] {
            #expect(throws: AviaryError.self) { try AgentStateRecordChecker(persist: entries) }
        }
        let nine = (1...9).map { "~/d\($0)" }
        #expect(throws: AviaryError.self) { try AgentStateRecordChecker(persist: nine) }
        let eight = (1...8).map { "~/d\($0)" }
        #expect(throws: Never.self) { try AgentStateRecordChecker(persist: eight) }
    }
}
