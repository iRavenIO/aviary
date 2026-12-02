import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// A temporary folder for diff tests, removed on deinit. Never under the real `~/.aviary` or
/// `~/Library/Application Support/Aviary`: the database lives in a temporary home.
final class DiffFixture: @unchecked Sendable {
    let root: String
    let base: String
    let head: String

    init() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "diff-\(UUID().uuidString)"
        ).path
        try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: tmp).resolvingSymlinksInPath().path
        base = root + "/run/baseline"
        head = root + "/run/checkpoints/1"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: head, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: root)
    }

    /// Writes a fake helper: a shell script whose body follows `cat >/dev/null` (it reads the
    /// start message first unless `readInput` is false).
    func fakeHelper(_ body: String, readInput: Bool = true) throws -> String {
        let path = root + "/fake-\(UUID().uuidString).sh"
        let script = "#!/bin/sh\n" + (readInput ? "/bin/cat >/dev/null\n" : "") + body + "\n"
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        return path
    }

    func write(_ relative: String, in side: String, _ text: String, mode: mode_t = 0o644) throws {
        let path = side + "/" + relative
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: false, encoding: .utf8)
        chmod(path, mode)
    }

    /// A database in a temporary home, with one run.
    func database() async throws -> (AviaryDatabase, RunID) {
        let home = URL(fileURLWithPath: root + "/home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        let id = RunID(generator: ULIDGenerator())
        try await database.write { db in
            try db.insertRun(
                Run(
                    id: id, projectId: "p-abc123", agentId: "claude-code", state: .completed,
                    cwd: "/work/p", profile: "default", filesystemMode: .isolated,
                    guestUser: .agent, networkMode: .allowlist, changeApply: .manual))
        }
        return (database, id)
    }
}

/// Records in the wire form, for fake helpers and checker tests.
enum Wire {
    static let hashA = String(repeating: "a", count: 64)
    static let hashB = String(repeating: "b", count: 64)

    /// A valid `added` record of a regular file, with `extra` fields merged in (a value of
    /// `NSNull()` removes the field).
    static func added(_ path: String, _ extra: [String: Any] = [:]) -> String {
        var fields: [String: Any] = [
            "type": "change", "kind": "added", "path": path, "headType": "file",
            "headHash": hashA, "headMode": 420, "headSize": 3,
        ]
        for (key, value) in extra {
            if value is NSNull { fields[key] = nil } else { fields[key] = value }
        }
        return json(fields)
    }

    static func summary(added: Int = 0, _ extra: [String: Int] = [:]) -> String {
        var fields: [String: Any] = [
            "type": "summary", "changes": added, "added": added, "modified": 0,
            "modeChanged": 0, "deleted": 0, "renamed": 0, "typeChanged": 0, "ignored": 0,
            "excluded": 0, "notAppliable": 0, "baseEntries": 0, "headEntries": added,
        ]
        for (key, value) in extra { fields[key] = value }
        return json(fields)
    }

    static func json(_ fields: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// Runs lines through a fresh tree checker; returns the failure, or nil.
    static func check(_ lines: [String], start: DiffStart = start()) -> DiffFailure? {
        var checker = TreeRecordChecker(start: start)
        do {
            for line in lines { try checker.take(Array(line.utf8)) }
            _ = try checker.finish(status: 0)
            return nil
        } catch {
            return error
        }
    }

    static func start() -> DiffStart {
        ChangeSetBuilder(exclusions: .init(), protected: .init()).startMessage()
    }

    /// A shell `printf` line that prints `text` and a newline.
    static func printf(_ text: String) -> String {
        "/usr/bin/printf '%s\\n' '\(text.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}
