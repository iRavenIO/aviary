import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation
import GRDB

/// File history of a run's workspace: it starts and stops the share
/// watcher of a run, records what the watcher saw, answers `fileHistory`, and makes the diff
/// of one version.
///
/// A request names a run and a path. The path is only ever compared with the paths of the
/// run's stored versions (`file_versions`); a folder on the Mac is opened for none of it. The
/// diff copies the contents it needs into a fresh folder under `runs/<id>/history-tmp/` and
/// removes that folder when it is done. Nothing is written to the project or its `.git`, and
/// the watcher only reads the share.
public final class FileHistoryService: @unchecked Sendable {
    let data: DataFolder
    let database: AviaryDatabase
    let helper: DiffHelper?
    let store: FileVersionStore
    private let clock: @Sendable () -> EpochMicroseconds
    private let debounce: TimeInterval
    private let log: @Sendable (String) -> Void
    /// Where a version or gap event that could not be written is reported.
    private let eventLoss: EventLossReporter?

    private struct Session {
        let watcher: ShareWatcher
        let feed: HistoryFeed
        let task: Task<Void, Never>
    }

    /// The most changes, and the most bytes of them, that wait between the watcher and the
    /// store. At either limit the feed drops the rest and the run's history stops with a gap.
    static let feedMaxChanges = 256
    static let feedMaxBytes = 32 * 1024 * 1024

    private let lock = NSLock()
    private var sessions: [RunID: Session] = [:]

    public init(
        data: DataFolder, database: AviaryDatabase, helper: DiffHelper?,
        clock: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        debounce: TimeInterval = 0.5, log: @escaping @Sendable (String) -> Void = { _ in },
        eventLoss: EventLossReporter? = nil
    ) {
        self.eventLoss = eventLoss
        self.data = data
        self.database = database
        self.helper = helper
        self.store = FileVersionStore(database: database, blobs: BlobStore(folder: data))
        self.clock = clock
        self.debounce = debounce
        self.log = log
    }

    // MARK: Watching

    /// Starts watching `vms/<vm>/share/workspace` for `run`. Returns a note for the run's log
    /// when it can't; the run goes on without history. Starting a run that is watched again
    /// replaces the first watcher.
    public func startWatching(run: RunID, vm: VMID, exclude: [String]) -> String? {
        let root: URL
        do {
            root = try data.shareWorkspace(vm)
        } catch {
            return "File history is off: the shared folder of the VM is not valid."
        }
        // The share must be a real folder, not a link and not missing: FSEvents would accept
        // a path that does not exist yet.
        var info = stat()
        guard lstat(root.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            return "File history is off: the VM has no shared workspace folder."
        }
        let feed = HistoryFeed(maxChanges: Self.feedMaxChanges, maxBytes: Self.feedMaxBytes)
        let watcher = ShareWatcher(
            root: root, runId: run, exclusions: Exclusions(extraPatterns: exclude),
            debounce: debounce, sink: { feed.offer($0) })
        do {
            try watcher.start()
        } catch {
            feed.finish()
            return "File history is off: the shared folder can't be watched."
        }
        let store = store
        let clock = clock
        let log = log
        let eventLoss = eventLoss
        let task = Task {
            // Once the run is at a limit or the feed overflowed, the rest is dropped before any
            // read or write, and the watcher stops.
            var halted = false
            for await item in feed.items {
                switch item {
                case .overflow:
                    halted = true
                    watcher.stop()
                    do {
                        try await store.stop(
                            runId: run, ts: clock(),
                            reason: "changes came faster than they could be recorded")
                    } catch {
                        eventLoss?.eventNotWritten(run: run, kind: "gap", error: error)
                        log("Run \(run.rawValue): the history gap was not recorded: \(error)")
                    }
                case .change(let change):
                    feed.consumed(change)
                    if halted { continue }
                    do {
                        var outcome = FileVersionOutcome.unchanged
                        switch change.file {
                        case .regular(let content, let hash, let size):
                            outcome = try await store.record(
                                runId: change.runId, path: change.path, ts: clock(), hash: hash,
                                size: size, data: content, hints: change.hints)
                        case .absent:
                            outcome = try await store.record(
                                runId: change.runId, path: change.path, ts: clock(), hash: nil,
                                size: 0, data: nil, hints: change.hints)
                        case .skipped:
                            continue
                        }
                        if outcome == .limitReached {
                            halted = true
                            watcher.stop()
                        }
                    } catch {
                        eventLoss?.eventNotWritten(run: change.runId, kind: "file", error: error)
                        log(
                            "Run \(change.runId.rawValue): a file version was not recorded"
                                + " (\(FileVersionStore.printable(change.path))): \(error)")
                    }
                }
            }
        }
        let old = lock.withLock { () -> Session? in
            let old = sessions[run]
            sessions[run] = Session(watcher: watcher, feed: feed, task: task)
            return old
        }
        if let old { end(old) }
        return nil
    }

    /// Stops the watcher of `run` and waits until what it had passed on is recorded. Nothing is
    /// recorded for the run after this returns. Safe to call for a run that is not watched.
    public func stopWatching(run: RunID) async {
        let session = lock.withLock { sessions.removeValue(forKey: run) }
        guard let session else { return }
        end(session)
        await session.task.value
    }

    /// Removes the history of `run`: its versions and the blobs only they kept. Stops the
    /// watcher first. Safe to call for a run that has none.
    public func removeHistory(run: RunID) async {
        await stopWatching(run: run)
        do {
            try await store.removeRun(run)
        } catch {
            log("Run \(run.rawValue): the file history was not removed: \(error)")
        }
    }

    /// Removes every `runs/*/history-tmp` folder: a diff that was cut short by a crash leaves
    /// copies of file content there. Call it before any run is watched.
    public func sweepStaleWork() {
        let runs = data.runs
        guard
            let names = try? FileManager.default.contentsOfDirectory(atPath: runs.path)
        else { return }
        for name in names {
            let tmp = runs.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("history-tmp", isDirectory: true)
            var info = stat()
            guard lstat(tmp.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    /// The runs that are watched now.
    var watchedRuns: [RunID] { lock.withLock { sessions.keys.sorted() } }

    private func end(_ session: Session) {
        session.watcher.stop()
        session.feed.finish()
    }

    // MARK: History

    public func history(_ request: FileHistoryRequest) async throws(AviaryError)
        -> FileHistoryReply
    {
        let run = try Self.runID(request.runId)
        try await requireRun(run)
        let rows: [AviaryStorage.FileVersion]
        do {
            rows = try await store.versions(runId: run, path: request.path)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The file history could not be read: \(error)")
        }
        let limit = FileHistoryReply.maxVersions
        return FileHistoryReply(
            versions: rows.prefix(limit).map {
                AviaryKit.FileVersion(
                    path: $0.path, seq: $0.seq, ts: $0.ts, op: $0.op.rawValue, size: $0.size,
                    stored: $0.stored)
            }, truncated: rows.count > limit)
    }

    // MARK: Diff

    /// The diff of version `seq` of `path` against the version before it, or against the run's
    /// baseline for the first one. A version whose content was not kept (binary or large) has
    /// no text diff: the reply says "binary" with the hashes and sizes.
    public func diff(_ request: FileVersionDiffRequest) async throws(AviaryError) -> FileDiffReply {
        let run = try Self.runID(request.runId)
        try await requireRun(run)
        let rows: [AviaryStorage.FileVersion]
        do {
            rows = try await store.versions(runId: run, path: request.path)
        } catch {
            throw AviaryError(.internal, message: "The file history could not be read: \(error)")
        }
        // The path of everything below is the path of a stored row, never the request's text.
        guard let target = rows.first(where: { $0.seq == request.seq }) else {
            throw AviaryError(.notFound, message: "This path has no such version.")
        }
        let previous = rows.first { $0.seq == target.seq - 1 }
        let path = target.path
        guard (try? RelativePath(path)) != nil else {
            throw AviaryError(.invalidState, message: "This version has no text diff.")
        }

        func present(_ version: AviaryStorage.FileVersion) -> Bool { version.op != .delete }
        let headNeedsText = present(target)
        let baseNeedsText = previous.map(present) ?? false
        if (headNeedsText && !target.stored) || (baseNeedsText && previous?.stored == false) {
            return FileDiffReply(
                path: path, hunks: [], binary: true, baseHash: previous?.hash,
                headHash: target.hash, baseSize: previous?.size, headSize: target.size)
        }
        guard let helper else {
            throw AviaryError(.invalidState, message: "Diffs are not available in this build.")
        }

        let runFolder = data.runFolder(run)
        var folderInfo = stat()
        guard lstat(runFolder.path, &folderInfo) == 0, (folderInfo.st_mode & S_IFMT) == S_IFDIR
        else {
            throw AviaryError(.notFound, message: "The run has no folder.")
        }
        let parent = runFolder.appendingPathComponent("history-tmp", isDirectory: true)
        let work = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: work)
            rmdir(parent.path)
        }
        do {
            let sideA = work.appendingPathComponent("a", isDirectory: true)
            let sideB = work.appendingPathComponent("b", isDirectory: true)
            for side in [sideA, sideB] {
                try FileManager.default.createDirectory(
                    at: side, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
            try place(target, headNeedsText, under: sideB)
            let base: String
            if let previous {
                try place(previous, baseNeedsText, under: sideA)
                base = sideA.path
            } else {
                base = data.baseline(run).path
            }
            let diff = try await helper.file(base: base, head: sideB.path, path: path)
            return ChangeService.reply(path, diff)
        } catch let error as AviaryError {
            throw error
        } catch let failure as DiffFailure {
            throw AviaryError(.internal, message: "The diff failed: \(failure.description)")
        } catch {
            throw AviaryError(.internal, message: "The diff failed: \(error)")
        }
    }

    /// Writes the content of `version` to `side/<path>`. `needed` false writes nothing: the
    /// version is a delete, so the file is absent on that side.
    private func place(_ version: AviaryStorage.FileVersion, _ needed: Bool, under side: URL)
        throws
    {
        guard needed else { return }
        let relative = try RelativePath(version.path)
        guard let content = try store.content(of: version) else {
            throw AviaryError(.internal, message: "A stored version has no content.")
        }
        var file = side
        for part in relative.parts.dropLast() {
            file.appendPathComponent(part, isDirectory: true)
        }
        try FileManager.default.createDirectory(
            at: file, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        file.appendPathComponent(relative.parts[relative.parts.count - 1])
        guard FileManager.default.createFile(atPath: file.path, contents: content) else {
            throw AviaryError(.internal, message: "A version could not be written for the diff.")
        }
    }

    // MARK: Helpers

    private func requireRun(_ run: RunID) async throws(AviaryError) {
        let found: Bool
        do {
            found = try await database.read { try $0.run(id: run) != nil }
        } catch {
            throw AviaryError(.internal, message: "The run could not be read: \(error)")
        }
        guard found else { throw ChangeService.unknownRun(run) }
    }

    static func runID(_ text: String) throws(AviaryError) -> RunID {
        guard let id = RunID(rawValue: text) else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        return id
    }
}

extension ChangeService {
    /// The history reads, answered from the same data folder and database.
    public func fileHistory(_ request: FileHistoryRequest) async throws(AviaryError)
        -> FileHistoryReply
    {
        try await FileHistoryService(data: data, database: database, helper: helper)
            .history(request)
    }

    public func fileVersionDiff(_ request: FileVersionDiffRequest) async throws(AviaryError)
        -> FileDiffReply
    {
        try await FileHistoryService(data: data, database: database, helper: helper)
            .diff(request)
    }
}

/// The bounded buffer between a watcher and the store. `offer` runs on the
/// watcher's queue and never blocks. When `maxChanges` changes or `maxBytes` bytes wait, the
/// change is dropped, one `overflow` item is queued, and every later offer is dropped.
final class HistoryFeed: @unchecked Sendable {
    enum Item: Sendable {
        case change(ShareChange)
        case overflow
    }

    let items: AsyncStream<Item>
    private let continuation: AsyncStream<Item>.Continuation
    private let maxChanges: Int
    private let maxBytes: Int
    private let lock = NSLock()
    private var waiting = 0
    private var waitingBytes = 0
    private var overflowed = false
    private var finished = false

    init(maxChanges: Int, maxBytes: Int) {
        let (items, continuation) = AsyncStream<Item>.makeStream()
        self.items = items
        self.continuation = continuation
        self.maxChanges = maxChanges
        self.maxBytes = maxBytes
    }

    private static func cost(_ change: ShareChange) -> Int {
        var bytes = change.path.utf8.count + 64
        if case .regular(let data, _, _) = change.file { bytes += data?.count ?? 0 }
        return bytes
    }

    func offer(_ change: ShareChange) {
        let cost = Self.cost(change)
        lock.lock()
        defer { lock.unlock() }
        guard !overflowed, !finished else { return }
        if waiting + 1 > maxChanges || waitingBytes + cost > maxBytes {
            overflowed = true
            continuation.yield(.overflow)
            return
        }
        waiting += 1
        waitingBytes += cost
        continuation.yield(.change(change))
    }

    /// Called by the reader of `items` once it has taken `change`.
    func consumed(_ change: ShareChange) {
        let cost = Self.cost(change)
        lock.withLock {
            waiting = max(0, waiting - 1)
            waitingBytes = max(0, waitingBytes - cost)
        }
    }

    func finish() {
        lock.withLock { finished = true }
        continuation.finish()
    }
}
