import AviaryKit
import Darwin
import Foundation
import GRDB

/// Deletes an ended run and all of its data (ruling E80): its rows, the blobs only it used, its
/// file history and its folder under `runs/`. The project folder is never touched.
///
/// Every row goes in one transaction that also checks the run's state, so a run that is not
/// over is never deleted. The blob files and the run folder go after the commit. The folder is
/// removed without following a link: a link inside it is unlinked, never entered, and the walk
/// starts at the data folder's own `runs/` folder, so nothing outside the data folder goes.
public struct RunDelete: Sendable {
    /// The tables with a `runId` column that hold the run's data. `blob_refs` and `file_versions`
    /// are among them; `changes` is handled through its change sets.
    static let runTables = [
        "events", "connections", "exchanges", "drop_counters", "metrics", "logs", "checkpoints",
        "applies", "direct_changes", "blob_refs", "file_versions",
    ]

    public let database: AviaryDatabase
    public let store: BlobStore
    public let data: DataFolder

    public init(database: AviaryDatabase, store: BlobStore, data: DataFolder) {
        self.database = database
        self.store = store
        self.data = data
    }

    /// What `delete` removed.
    public struct Outcome: Sendable, Equatable {
        /// The blob files deleted because no other run used them.
        public let blobsDeleted: Int
        /// True when the run folder existed and was removed.
        public let folderRemoved: Bool
    }

    /// True for the states of a run that is not over: queued, starting, running, paused.
    public static func isLive(_ state: String) -> Bool {
        guard let known = RunState(rawValue: state) else { return true }
        switch known {
        case .completed, .failed, .interrupted: return false
        case .queued, .starting, .running, .paused: return true
        }
    }

    /// Deletes the run. `notFound` when no row has the id, `invalidState` while the run is not
    /// over. Nothing is deleted on an error. A second call answers `notFound`.
    @discardableResult
    public func delete(_ id: RunID) async throws -> Outcome {
        // The id is made by the daemon from a ULID in capitals. A form that only matches case
        // insensitively would name the same folder on the Mac's file system, so it is refused.
        guard id.rawValue == RunIDPrefix.prefix + id.ulid.string else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        // Refuse before any row goes when `runs` is a link or cannot be opened.
        try Self.checkRunsFolder(data: data)
        let store = self.store
        let trash = Self.trashName(id)
        let deleted: (gone: Set<String>, failed: Int, marked: Bool) = try await database.pool
            .writeWithoutTransaction { db in
                var candidates = Set<String>()
                var marked = false
                do {
                    try db.inTransaction {
                        guard
                            let state = try String.fetchOne(
                                db, sql: "SELECT state FROM runs WHERE id = ?",
                                arguments: [id.rawValue])
                        else {
                            throw AviaryError(.notFound, message: "The run does not exist.")
                        }
                        guard !Self.isLive(state) else {
                            throw AviaryError(
                                .invalidState,
                                message: "The run has not ended. Stop it before deleting it.")
                        }
                        candidates = Set(
                            try String.fetchAll(
                                db, sql: "SELECT DISTINCT sha FROM blob_refs WHERE runId = ?",
                                arguments: [id.rawValue]))
                        candidates.formUnion(
                            try String.fetchAll(
                                db,
                                sql:
                                    "SELECT DISTINCT hash FROM file_versions WHERE runId = ? AND hash IS NOT NULL",
                                arguments: [id.rawValue]))
                        // Migration 11: the runs carried into this one, while its rows exist.
                        try db.handOverCarried(deleting: id)
                        try db.execute(
                            sql:
                                "DELETE FROM changes WHERE changesetId IN (SELECT id FROM changesets WHERE runId = ?)",
                            arguments: [id.rawValue])
                        try db.execute(
                            sql: "DELETE FROM changesets WHERE runId = ?", arguments: [id.rawValue])
                        try db.execute(
                            sql: "DELETE FROM events_fts WHERE runId = ?", arguments: [id.rawValue])
                        for table in Self.runTables {
                            try db.execute(
                                sql: "DELETE FROM \(table) WHERE runId = ?",
                                arguments: [id.rawValue])
                        }
                        // Review L2: a stopped VM whose folder went at its stop goes with the
                        // run. A row with `deleteAfter` stays: the VM sweep needs it to remove a
                        // kept VM's folder, which may still hold a workspace that could not be
                        // moved out.
                        try db.execute(
                            sql: """
                                DELETE FROM vms
                                WHERE runId = ? AND state = 'stopped' AND deleteAfter IS NULL
                                """, arguments: [id.rawValue])
                        try db.execute(
                            sql: "DELETE FROM runs WHERE id = ?", arguments: [id.rawValue])
                        // Review M1: the folder gets its delete mark in the step of the commit,
                        // so only a folder this delete marked is ever swept at a start.
                        marked = try Self.rename(data: data, from: id.rawValue, to: trash)
                        return .commit
                    }
                } catch {
                    // The rows stay, so the folder goes back to its own name.
                    if marked { _ = try? Self.rename(data: data, from: trash, to: id.rawValue) }
                    throw error
                }
                // The writer is still held: a reference added now cannot point at a blob that
                // goes. Review M1: the rows are committed, so a blob that can't go must not stop
                // the rest.
                var gone = Set<String>()
                var failed = 0
                for hash in candidates.sorted() where ContentHash.isSHA256Hex(hash) {
                    do {
                        if try BlobRefs.isUnreferenced(db, hash: hash), try store.delete(hash: hash)
                        {
                            gone.insert(hash)
                        }
                    } catch {
                        failed += 1
                    }
                }
                return (gone, failed, marked)
            }
        // Review M1: a marked folder that can't be removed now is removed by
        // `sweepDeletedFolders` at the next start.
        if deleted.marked {
            do {
                _ = try Self.removeEntry(data: data, name: trash)
            } catch {
                throw Self.leftBehind("The run's folder could not be removed: \(Self.text(error))")
            }
        }
        if deleted.failed > 0 {
            throw Self.leftBehind(
                "\(deleted.failed) stored "
                    + (deleted.failed == 1 ? "body" : "bodies") + " could not be removed")
        }
        return Outcome(blobsDeleted: deleted.gone.count, folderRemoved: deleted.marked)
    }

    /// The error of a delete whose rows are gone but which left files behind.
    private static func leftBehind(_ what: String) -> AviaryError {
        AviaryError(
            .internal,
            message: "The run was deleted, but some of its files are left. \(what). Aviary tries "
                + "the folder again at its next start.")
    }

    private static func text(_ error: Error) -> String {
        (error as? AviaryError)?.message ?? "\(error)"
    }

    // MARK: Sweep

    /// The start of the name a delete gives a run folder before it removes it.
    static let trashPrefix = ".deleting-"

    /// `runs/.deleting-<id>`: same folder, so same volume, and never a run id itself.
    static func trashName(_ id: RunID) -> String { trashPrefix + id.rawValue }

    /// Removes the run folders a delete marked and could not remove (review M1). Only entries
    /// named `.deleting-<canonical run id>` are touched; every other folder stays, whether or
    /// not its run has a row, so a lost or restored database never costs a run its data. A
    /// link is unlinked, never followed. A marked folder whose run still has a row (a stop
    /// between the mark and the commit) gets its own name back instead. Call it only at the
    /// start, before any run can be deleted. Returns the run ids whose folder was removed.
    /// Throws, touching nothing, when `runs` is a link or the runs can't be read.
    @discardableResult
    public func sweepDeletedFolders() async throws -> [String] {
        try Self.checkRunsFolder(data: data)
        let marked = try Self.markedNames(data: data)
        guard !marked.isEmpty else { return [] }
        let known = Set(
            try await database.read { db in try String.fetchAll(db, sql: "SELECT id FROM runs") })
        var removed: [String] = []
        for id in marked {
            let trash = Self.trashPrefix + id
            if known.contains(id) {
                _ = try? Self.rename(data: data, from: trash, to: id)
            } else if (try? Self.removeEntry(data: data, name: trash)) == true {
                removed.append(id)
            }
        }
        return removed
    }

    /// The run ids of the marked entries in `runs/`, read through a descriptor opened without
    /// following a link.
    static func markedNames(data: DataFolder) throws -> [String] {
        guard let (rootFD, runsFD) = try openRuns(data: data) else { return [] }
        defer { close(rootFD) }
        guard let dir = fdopendir(runsFD) else {
            let code = errno
            close(runsFD)
            throw failure("the runs folder", code)
        }
        defer { closedir(dir) }
        var ids: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            guard name.hasPrefix(trashPrefix) else { continue }
            let rest = String(name.dropFirst(trashPrefix.count))
            if let id = RunID(rawValue: rest), id.rawValue == RunIDPrefix.prefix + id.ulid.string {
                ids.append(rest)
            }
        }
        return ids.sorted()
    }

    // MARK: Folder

    /// Throws unless `runs/` is a real folder (not a link) or does not exist.
    static func checkRunsFolder(data: DataFolder) throws {
        var info = stat()
        guard lstat(data.runs.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw failure("the runs folder", errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw failure("the runs folder", ENOTDIR)
        }
    }

    /// The data folder and its `runs` folder, opened without following a link at `runs`, or
    /// nil when either does not exist. The caller closes both.
    public static func openRuns(data: DataFolder) throws -> (Int32, Int32)? {
        let rootFD = open(data.root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else {
            if errno == ENOENT { return nil }
            throw failure("the data folder", errno)
        }
        // `runs` itself must be a real folder, not a link to somewhere else.
        let runsFD = openat(rootFD, "runs", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard runsFD >= 0 else {
            let code = errno
            close(rootFD)
            if code == ENOENT { return nil }
            throw failure("the runs folder", code)
        }
        return (rootFD, runsFD)
    }

    /// Renames `runs/<from>` to `runs/<to>` without following a link and without replacing
    /// anything. Returns false when `from` does not exist.
    static func rename(data: DataFolder, from: String, to: String) throws -> Bool {
        guard let (rootFD, runsFD) = try openRuns(data: data) else { return false }
        defer {
            close(runsFD)
            close(rootFD)
        }
        guard renameatx_np(runsFD, from, runsFD, to, UInt32(RENAME_EXCL)) == 0 else {
            if errno == ENOENT { return false }
            throw failure("the run folder", errno)
        }
        return true
    }

    /// Removes `runs/<name>` without following a link. Returns false when it does not exist.
    static func removeEntry(data: DataFolder, name: String) throws -> Bool {
        guard let (rootFD, runsFD) = try openRuns(data: data) else { return false }
        defer {
            close(runsFD)
            close(rootFD)
        }
        var info = stat()
        guard fstatat(runsFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw failure("the run folder", errno)
        }
        var runsInfo = stat()
        guard fstat(runsFD, &runsInfo) == 0 else { throw failure("the runs folder", errno) }
        try removeTree(parent: runsFD, name: name, device: runsInfo.st_dev, depth: 0)
        return true
    }

    /// The deepest folder nesting the walk enters. A workspace can be deep; this only stops a
    /// loop made by a hostile layout.
    public static let maxDepth = 256

    /// Removes `name` below `parent`. A file or a link is unlinked; a folder is emptied and then
    /// removed. A folder on another device, or one that is not a folder when opened with
    /// `O_NOFOLLOW`, is not entered, and neither is a folder swapped for another between the
    /// look and the open. The clean-up of a run uses it too (ruling E90).
    public static func removeTree(parent: Int32, name: String, device: dev_t, depth: Int) throws {
        guard depth <= maxDepth else { throw failure(name, ELOOP) }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw failure(name, errno)
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            // A regular file, a link (never followed), a socket or a device node.
            if unlinkat(parent, name, 0) != 0, errno != ENOENT { throw failure(name, errno) }
            return
        }
        guard info.st_dev == device else { throw failure(name, EXDEV) }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure(name, errno) }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0 else { throw failure(name, errno) }
        guard opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
            throw failure(name, EAGAIN)
        }
        // A folder the agent made read-only still has to go.
        _ = fchmod(fd, 0o700)
        var names: [String] = []
        let listFD = dup(fd)
        guard listFD >= 0, let dir = fdopendir(listFD) else {
            let code = errno
            if listFD >= 0 { close(listFD) }
            throw failure(name, code)
        }
        while let entry = readdir(dir) {
            let entryName = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if entryName != "." && entryName != ".." { names.append(entryName) }
        }
        closedir(dir)
        for child in names {
            try removeTree(parent: fd, name: child, device: device, depth: depth + 1)
        }
        if unlinkat(parent, name, AT_REMOVEDIR) != 0, errno != ENOENT {
            throw failure(name, errno)
        }
    }

    private static func failure(_ what: String, _ code: Int32) -> AviaryError {
        AviaryError(
            .internal,
            message:
                "The run's data could not be removed (\(what)): \(String(cString: strerror(code)))"
        )
    }
}
