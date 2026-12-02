import Foundation

@testable import AviaryChanges

/// Helpers for the journal tests. Every test works in its own temporary folder.
enum JournalFixture {
    static func hash(_ n: Int) -> String {
        let hex = String(n, radix: 16)
        return String(repeating: "0", count: 64 - hex.count) + hex
    }

    static func begin(count: Int) -> JournalBegin {
        JournalBegin(
            applyId: "apply-1", changeSetId: "cs-1", rootDevice: 16_777_234,
            rootInode: 123_456_789, count: count)
    }

    /// One of each operation, in the order of ruling H19.
    static func mixedPlan() -> [JournalOperation] {
        [
            JournalOperation(
                seq: 0, op: .delete, path: "old/gone.txt",
                before: .file(hash: hash(1), mode: 0o644), after: nil),
            JournalOperation(seq: 1, op: .rmdir, path: "old", before: .directory, after: nil),
            JournalOperation(seq: 2, op: .mkdir, path: "new", before: nil, after: .directory),
            JournalOperation(
                seq: 3, op: .write, path: "new/a.swift", before: nil,
                after: .file(hash: hash(2), mode: 0o644)),
            JournalOperation(
                seq: 4, op: .write, path: "src/main.swift",
                before: .file(hash: hash(3), mode: 0o644),
                after: .file(hash: hash(4), mode: 0o644)),
            JournalOperation(
                seq: 5, op: .chmod, path: "run.sh",
                before: .file(hash: hash(5), mode: 0o644),
                after: .file(hash: hash(5), mode: 0o755)),
        ]
    }

    static func writePlan(count: Int) -> [JournalOperation] {
        (0..<count).map {
            JournalOperation(
                seq: $0, op: .write, path: "dir\($0 % 50)/file\($0).txt",
                before: .file(hash: hash($0), mode: 0o644),
                after: .file(hash: hash($0 + 1_000_000), mode: 0o644))
        }
    }

    static func lines(_ records: [JournalRecord]) throws -> Data {
        var data = Data()
        for r in records { data.append(try r.encodedLine()) }
        return data
    }

    static func line(_ json: String) -> Data { Data((json + "\n").utf8) }
}

/// A temporary folder removed at the end of the test.
final class JournalTempDir {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    var journal: URL { url.appendingPathComponent(JournalFormat.fileName) }

    func contents() throws -> Data { try Data(contentsOf: journal) }

    deinit { try? FileManager.default.removeItem(at: url) }
}

struct InjectedFault: Error {}
