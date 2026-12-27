import AviaryKit
import AviaryStorage
import CryptoKit
import Darwin
import Foundation
import Testing

@testable import AviaryChanges

/// A temporary folder with a project, a checkpoint and the run's `applies/` folder. Removed on
/// deinit. Never under the real `~/.aviary` or the data folder.
final class ApplyFixture: @unchecked Sendable {
    let base: String
    let project: String
    let checkpoint: String
    let applies: String
    let runId = RunID(generator: ULIDGenerator())
    var changes: [PlanChange] = []
    var checkpointFolders: Set<String> = []

    init(projectBase: String? = nil) throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(
            "apply-\(UUID().uuidString)"
        ).path
        try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: tmp).resolvingSymlinksInPath().path
        project = (projectBase ?? base) + "/project"
        checkpoint = base + "/run/checkpoints/1"
        applies = base + "/run/applies"
        for folder in [project, checkpoint] {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true)
        }
    }

    deinit {
        try? FileManager.default.removeItem(atPath: base)
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func identity(_ path: String) -> FolderIdentity {
        var st = stat()
        precondition(lstat(path, &st) == 0)
        return FolderIdentity(device: UInt64(bitPattern: Int64(st.st_dev)), inode: st.st_ino)
    }

    func put(_ relative: String, _ text: String, mode: mode_t = 0o644, in root: String? = nil) {
        let full = (root ?? project) + "/" + relative
        try? FileManager.default.createDirectory(
            atPath: (full as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        precondition(FileManager.default.createFile(atPath: full, contents: Data(text.utf8)))
        precondition(chmod(full, mode) == 0)
    }

    func read(_ relative: String) -> String? {
        FileManager.default.contents(atPath: project + "/" + relative).map {
            String(decoding: $0, as: UTF8.self)
        }
    }

    func location(_ n: Int = 1, identity: FolderIdentity? = nil) -> ApplyLocation {
        ApplyLocation(
            projectPath: project, projectIdentity: identity ?? Self.identity(project),
            forbidden: [], checkpointPath: checkpoint,
            applyFolder: URL(fileURLWithPath: applies + "/\(n)"))
    }

    func request(_ id: String = "ap1", resolutions: [String: ConflictResolution] = [:])
        -> ApplyRequest
    {
        ApplyRequest(
            applyId: id, runId: runId, changeSetId: "cs1", changes: changes,
            resolutions: resolutions, checkpointFolders: checkpointFolders)
    }

    // MARK: Rows

    private func noteFolders(_ path: String) {
        var parts = path.split(separator: "/").dropLast()
        while !parts.isEmpty {
            checkpointFolders.insert(parts.joined(separator: "/"))
            parts = parts.dropLast()
        }
    }

    func modified(_ path: String, base b: String, agent a: String, mode: UInt16 = 0o644) {
        put(path, a, mode: mode_t(mode), in: checkpoint)
        noteFolders(path)
        changes.append(
            PlanChange(
                path: path, kind: .modified, base: .file(hash: Self.hash(b), mode: mode),
                agent: .file(hash: Self.hash(a), mode: mode)))
    }

    func added(_ path: String, _ a: String, mode: UInt16 = 0o644) {
        put(path, a, mode: mode_t(mode), in: checkpoint)
        noteFolders(path)
        changes.append(
            PlanChange(
                path: path, kind: .added, base: .absent,
                agent: .file(hash: Self.hash(a), mode: mode)))
    }

    func deleted(_ path: String, base b: String, mode: UInt16 = 0o644) {
        changes.append(
            PlanChange(
                path: path, kind: .deleted, base: .file(hash: Self.hash(b), mode: mode),
                agent: .absent))
    }

    func modeChanged(_ path: String, _ text: String, from: UInt16, to: UInt16) {
        put(path, text, mode: mode_t(to), in: checkpoint)
        noteFolders(path)
        changes.append(
            PlanChange(
                path: path, kind: .modeChanged, base: .file(hash: Self.hash(text), mode: from),
                agent: .file(hash: Self.hash(text), mode: to)))
    }

    // MARK: Trees

    /// Every entry under `root`: folders as "dir", files as mode and content, others as
    /// "other". Extended attributes and times are not compared.
    static func tree(_ root: String) -> [String: String] {
        var out: [String: String] = [:]
        func walk(_ rel: String) {
            let full = rel.isEmpty ? root : root + "/" + rel
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: full) else {
                return
            }
            for name in names {
                let r = rel.isEmpty ? name : rel + "/" + name
                var st = stat()
                guard lstat(root + "/" + r, &st) == 0 else { continue }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    out[r] = "dir"
                    walk(r)
                case S_IFREG:
                    let data = FileManager.default.contents(atPath: root + "/" + r) ?? Data()
                    out[r] =
                        String(st.st_mode & 0o777, radix: 8) + ":"
                        + String(decoding: data, as: UTF8.self)
                default:
                    out[r] = "other"
                }
            }
        }
        walk("")
        return out
    }

    var tree: [String: String] { Self.tree(project) }

    /// Names in the project of the engine's temporary form.
    var temporaryLeftovers: [String] {
        tree.keys.filter { ($0 as NSString).lastPathComponent.hasPrefix(".aviary-tmp-") }
            .sorted()
    }

    // MARK: Mixed plan

    /// A plan with every kind of operation: two deletes, an rmdir, two mkdirs, a replace, an
    /// add and a mode change. Returns the trees before and after.
    func mixed() -> (before: [String: String], after: [String: String]) {
        put("old.txt", "old")
        put("gone/inner.txt", "inner")
        put("edit.txt", "v1")
        put("run.sh", "#!/bin/sh\n", mode: 0o644)
        put("keep.txt", "untouched")
        let before = tree
        deleted("old.txt", base: "old")
        deleted("gone/inner.txt", base: "inner")
        modified("edit.txt", base: "v1", agent: "v2")
        added("new/sub/add.txt", "added")
        modeChanged("run.sh", "#!/bin/sh\n", from: 0o644, to: 0o755)
        var after = before
        after["old.txt"] = nil
        after["gone/inner.txt"] = nil
        after["gone"] = nil
        after["edit.txt"] = "644:v2"
        after["new"] = "dir"
        after["new/sub"] = "dir"
        after["new/sub/add.txt"] = "644:added"
        after["run.sh"] = "755:#!/bin/sh\n"
        return (before, after)
    }
}

extension ApplyFaults {
    static func stop(at step: ApplyStep) -> ApplyFaults {
        ApplyFaults(stop: { $0 == step })
    }
}

/// Counts SafeFS calls and runs `action` at call `at`, returning its errno.
final class CallHook: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var count = 0
    let at: Int
    let action: @Sendable (SafeFSCall, String) -> Int32?

    init(at: Int, action: @escaping @Sendable (SafeFSCall, String) -> Int32?) {
        self.at = at
        self.action = action
    }

    var fault: FaultPoint {
        FaultPoint { [self] call, path in
            lock.lock()
            let n = count
            count += 1
            lock.unlock()
            return n == at ? action(call, path) : nil
        }
    }

    var reached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return count > at
    }
}

let applyNow: EpochMicroseconds = 1_000_000
