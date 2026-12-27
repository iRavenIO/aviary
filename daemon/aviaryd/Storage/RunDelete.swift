import AviaryKit
import Darwin
import Foundation
import GRDB

/// Deletes an ended run and all of its data: its rows, the blobs only it used, its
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
        "applies", "direct_changes", "blob_refs", "file_versions", "sift_sums",
    ]

    public let database: AviaryDatabase
    public let store: BlobStore
    public let data: DataFolder

    /// The mark of an own long write: a delete is one transaction (rows and tombstone belong
    /// together) and may hold the writer for long.
    public let longWrite: LongWriteMark?

    /// Takes the removal of a deleted run's folder, which can take minutes, so that `delete`
    /// answers once the deletion is committed. A removal that does not finish is done by
    /// `sweepDeletedFolders` at the next start. Nil: `delete` removes the folder itself.
    public let removeLater: (@Sendable (@escaping @Sendable () throws -> Void) -> Void)?

    public init(
        database: AviaryDatabase, store: BlobStore, data: DataFolder,
        longWrite: LongWriteMark? = nil,
        removeLater: (@Sendable (@escaping @Sendable () throws -> Void) -> Void)? = nil
    ) {
        self.removeLater = removeLater
        self.longWrite = longWrite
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
    ///
    /// A `tombstone` entry goes into the install log in the same transaction as the
    /// delete of the rows, so both are kept or neither. `right` is the authorisation the caller
    /// checked (`who authorised`); the daemon does not know the user's name.
    @discardableResult
    public func delete(
        _ id: RunID, authorisedBy right: String,
        at time: EpochMicroseconds = Date().epochMicroseconds
    ) async throws -> Outcome {
        // The id is made by the daemon from a ULID in capitals. A form that only matches case
        // insensitively would name the same folder on the Mac's file system, so it is refused.
        guard id.rawValue == RunIDPrefix.prefix + id.ulid.string else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        // Refuse before any row goes when `runs` is a link or cannot be opened.
        try Self.checkRunsFolder(data: data)
        longWrite?.begin()
        defer { longWrite?.end() }
        let store = self.store
        let trash = Self.trashName(id)
        let marks = database.lateSealer.marks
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
                        // The delete takes the evidence away, so a run that no longer
                        // holds its newest sealed head is named before its rows go.
                        do { _ = try marks?.check(runId: id.rawValue, in: db) } catch let fault
                            as SealWriteError
                        {
                            try Seals.noteUnavailable(
                                runId: id.rawValue, event: false,
                                reason: "when the run was deleted: \(fault)", ts: time, in: db)
                        }
                        // Run id, event count and the right; the chain head is added
                        // later. `InstallLog.append` adds kind, run id and time to the body.
                        let eventCount =
                            try Int.fetchOne(
                                db, sql: "SELECT COUNT(*) FROM events WHERE runId = ?",
                                arguments: [id.rawValue]) ?? 0
                        // The chain head, read before the rows go.
                        var tombstone: [String: JSONValue] = [
                            "runId": .string(id.rawValue),
                            "eventCount": .number(Double(eventCount)),
                            "authorisedBy": .string(right),
                        ]
                        for (key, value) in try db.chainHeadMembers(runId: id.rawValue) {
                            tombstone[key] = value
                        }
                        try InstallLog.append(
                            kind: .tombstone, runId: id.rawValue, body: .object(tombstone),
                            ts: time, in: db)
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
                        // a stopped VM whose folder went at its stop goes with the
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
                        // the folder gets its delete mark in the step of the commit,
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
                // goes. The rows are committed, so a blob that can't go must not stop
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
        // a marked folder that can't be removed now is removed by
        // `sweepDeletedFolders` at the next start.
        if deleted.marked, let removeLater {
            let data = self.data
            removeLater { _ = try Self.removeEntry(data: data, name: trash) }
        } else if deleted.marked {
            do {
                _ = try Self.removeEntry(data: data, name: trash)
            } catch {
                throw Self.leftBehind("The run's folder could not be removed: \(Self.text(error))")
            }
        }
        // The run's own browser data scope goes with it; project and shared scopes stay.
        // Its Keychain passwords go in the daemon's `runDeleted`, which also clears the scope.
        do {
            try Self.removeBrowserScope(data: data, id: id)
        } catch {
            throw Self.leftBehind("The run's browser data could not be removed")
        }
        if deleted.failed > 0 {
            throw Self.leftBehind(
                "\(deleted.failed) stored "
                    + (deleted.failed == 1 ? "body" : "bodies") + " could not be removed")
        }
        return Outcome(blobsDeleted: deleted.gone.count, folderRemoved: deleted.marked)
    }

    /// The run scope: `run-` and the run's ULID in lower case (as
    /// `BrowserSecretHosts.runScope`).
    public static func browserRunScope(_ id: RunID) -> String {
        "run-" + id.ulid.string.lowercased()
    }

    /// Removes `<data root>/browser/run-<id>` only: never a link, never another scope.
    static func removeBrowserScope(data: DataFolder, id: RunID) throws {
        let manager = FileManager.default
        // `browser/` itself must be a real folder; a link in its place is never
        // followed.
        guard let top = try? manager.attributesOfItem(atPath: data.browser.path) else { return }
        guard top[.type] as? FileAttributeType == .typeDirectory else {
            throw AviaryError(.invalidState, message: "The browser data folder is not a folder.")
        }
        let folder = data.browser.appendingPathComponent(browserRunScope(id), isDirectory: true)
        guard (try? manager.attributesOfItem(atPath: folder.path)) != nil else { return }
        // A link in its place is removed itself; its target is never followed.
        try manager.removeItem(at: folder)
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

    /// Removes the run folders a delete marked and could not remove: both steps.
    @discardableResult
    public func sweepDeletedFolders() async throws -> [String] {
        removeDeletedFolders(try await collectDeletedFolders())
    }

    /// The run ids of the folders a delete marked and whose rows are gone. Only entries named
    /// `.deleting-<canonical run id>` count; every other folder stays, whether or not its run has
    /// a row, so a lost or restored database never costs a run its data. A marked folder whose
    /// run still has a row (a stop between the mark and the commit) gets its own name back. Call
    /// it only at the start, before any run can be deleted: a delete between its mark and its
    /// commit looks like such a stop. Throws, touching nothing, when `runs` is a link or the runs
    /// can't be read.
    public func collectDeletedFolders() async throws -> [String] {
        try Self.checkRunsFolder(data: data)
        let marked = try Self.markedNames(data: data)
        guard !marked.isEmpty else { return [] }
        let known = Set(
            try await database.read { db in try String.fetchAll(db, sql: "SELECT id FROM runs") })
        for id in marked where known.contains(id) {
            _ = try? Self.rename(data: data, from: Self.trashPrefix + id, to: id)
        }
        return marked.filter { !known.contains($0) }
    }

    /// Removes the collected folders and no other, so it may run beside later deletes. A link is
    /// unlinked, never followed. Returns the run ids whose folder was removed.
    @discardableResult
    public func removeDeletedFolders(_ ids: [String]) -> [String] {
        ids.filter { (try? Self.removeEntry(data: data, name: Self.trashPrefix + $0)) == true }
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
    /// look and the open. The clean-up of a run uses it too.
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
