import AviaryKit
import Darwin
import Foundation

/// The apply executor (rulings H17 to H25, H33). It observes the project, plans with
/// `ApplyPlanner`, writes the journal, carries out the plan through SafeFS, rolls back on a
/// write error, recovers after a crash and undoes a finished apply. It never touches the
/// database: each result carries an `ApplyStoreUpdate` for `GRDB.Database.recordApply`.
public enum ApplyEngine {
    // MARK: Review

    /// Plans the request against the project as it is now, without writing anything. The
    /// conflicts are the rows that still need a choice (H17, H18).
    public static func review(_ request: ApplyRequest, at location: ApplyLocation) throws
        -> ApplyReview
    {
        let root = try openRoot(location)
        let plan = ApplyPlanner.plan(input(request, root: root, seed: 0))
        let conflicts = plan.files.filter {
            $0.verdict == .conflict
                && ($0.outcome == .unresolved || $0.outcome == .keepBothNotOffered)
        }.map(\.path)
        return ApplyReview(plan: plan, conflicts: conflicts)
    }

    /// Y for every path of the rows and every folder above one, and the listing of each such
    /// folder that exists (H17, AI-6). Paths with a `.git` part are not read (H7).
    static func observe(_ root: ProjectRoot, changes: [PlanChange]) -> (
        project: [String: PlanPathState], folders: [String: [String]]
    ) {
        var project: [String: PlanPathState] = [:]
        var folders: [String: [String]] = [:]
        folders[""] = (try? root.listNames("")) ?? nil
        for text in changes.flatMap({ [$0.path, $0.oldPath].compactMap { $0 } }) {
            guard let path = try? RelativePath(text),
                !path.parts.contains(where: { $0.lowercased() == ".git" })
            else { continue }
            for count in 1...path.parts.count {
                let prefix = path.prefix(count)
                if project[prefix] != nil { continue }
                let state =
                    (try? RelativePath(prefix)).flatMap { try? root.planState($0) } ?? .other
                project[prefix] = state
                if count < path.parts.count, state == .directory, folders[prefix] == nil {
                    folders[prefix] = (try? root.listNames(prefix)) ?? nil
                }
            }
        }
        return (project, folders)
    }

    static func input(_ request: ApplyRequest, root: ProjectRoot, seed: UInt64)
        -> ApplyPlanInput
    {
        let seen = observe(root, changes: request.changes)
        return ApplyPlanInput(
            changes: request.changes, project: seen.project, folderEntries: seen.folders,
            checkpointFolders: request.checkpointFolders, resolutions: request.resolutions,
            exclusions: request.exclusions, tempSeed: seed)
    }

    // MARK: Apply

    /// Plans and carries out the request. Refusals before the first change throw
    /// `ApplyError`; a failure after it rolls back and returns `.rolledBack` (H22). A test
    /// stop throws `.stopped` and leaves everything as a kill would.
    public static func apply(
        _ request: ApplyRequest, at location: ApplyLocation, faults: ApplyFaults = ApplyFaults(),
        now: EpochMicroseconds
    ) throws -> ApplyReport {
        let root = try openRoot(location)
        let renameOK = faults.renameFlagsSupported?() ?? root.supportsRenameFlags()
        guard renameOK else { throw ApplyError.renameFlagsMissing }
        let plan = ApplyPlanner.plan(
            input(request, root: root, seed: UInt64.random(in: 1...UInt64.max)))
        let checkpoint = try openCheckpoint(location)
        let sources = writeSources(plan.files.map { ($0.path, $0.operations) }, plan.operations)
        try checkSpace(
            plan.operations, sources: sources, root: root, checkpoint: checkpoint,
            location: location, faults: faults)
        try faults.check(.beforeJournal)

        let rows = ApplyRowsFile(
            v: 1, applyId: request.applyId, runId: request.runId,
            changeSetId: request.changeSetId, ts: now,
            rows: plan.files.compactMap { file in
                file.decision.map {
                    ApplyRowsFile.Row(
                        path: file.path, oldPath: file.oldPath, keptBothPath: file.keptBothPath,
                        decision: $0, ops: file.operations)
                }
            })
        let journal = try prepareFolder(
            location, request: request, root: root, plan: plan,
            rows: rows, faults: faults)

        let worker = ApplyWorker(
            root: root, preFolder: location.preFolder, checkpoint: checkpoint)
        var done: [JournalOperation] = []
        var reached = -1
        do {
            for op in plan.operations {
                reached = op.seq
                try faults.check(.beforeOperation(op.seq))
                var acted = false
                do {
                    try worker.perform(op, source: sources[op.seq], fault: faults.safeFS) {
                        acted = true
                    }
                } catch {
                    // A call can fail after the change is on disk (a folder made, then its
                    // sync failed). The state decides; the reversal is guarded by it again.
                    if acted || worker.classify(op) == .done { done.append(op) }
                    throw error
                }
                done.append(op)
                try faults.check(.afterOperation(op.seq))
                try journal.markDone(op.seq)
            }
            try faults.check(.beforeEnd)
        } catch ApplyError.stopped(let step) {
            throw ApplyError.stopped(step)
        } catch {
            return try rollback(
                error, worker: worker, journal: journal, location: location,
                settle: plan.operations.filter { $0.seq <= reached }, reverse: done,
                faults: faults, report: (request.applyId, plan))
        }
        // Every change is on disk. A failed `end` leaves an interrupted journal whose Finish
        // finds every operation done; the apply stands.
        try? journal.finish()
        let update = ApplyStoreUpdate(
            applyId: request.applyId, runId: request.runId, changeSetId: request.changeSetId,
            ts: now,
            apply: applyRow(
                request.applyId, request.runId, request.changeSetId, now, plan.operations),
            decisions: Dictionary(
                plan.files.compactMap { f in f.decision.map { (f.path, $0) } },
                uniquingKeysWith: { a, _ in a }),
            undone: false)
        return ApplyReport(
            applyId: request.applyId, status: .applied,
            rows: plan.files.map { rowReport($0, decision: $0.decision) }, kept: worker.kept,
            store: update)
    }

    /// Rollback of H22: settle the temporary files of the operations reached, then reverse
    /// what was done, latest first, each guarded by its `after` state.
    private static func rollback(
        _ error: Error, worker: ApplyWorker, journal: JournalWriter, location: ApplyLocation,
        settle: [JournalOperation], reverse: [JournalOperation], faults: ApplyFaults,
        report: (applyId: String, plan: ApplyPlan)
    ) throws -> ApplyReport {
        try faults.check(.beforeRollback)
        for op in settle { worker.settleTemporary(op, choice: .undo) }
        let pending = try reverseAll(reverse, worker: worker, faults: faults)
        // Review B-1: a reversal that failed for a reason other than a change by someone else
        // leaves the journal interrupted, so recovery offers Undo again.
        if !pending {
            do {
                try journal.rollback()
            } catch {
                try? JournalAppender(folder: location.applyFolder).append(.rollback, sync: true)
            }
        }
        return ApplyReport(
            applyId: report.applyId, status: .rolledBack(mapped(error)),
            rows: report.plan.files.map { rowReport($0, decision: nil) }, kept: worker.kept,
            store: nil, undoPending: pending)
    }

    /// Reverses `ops`, latest first. True when a reversal failed for a reason other than a
    /// change by someone else (review B-1): the caller then writes no `rollback`.
    private static func reverseAll(
        _ ops: [JournalOperation], worker: ApplyWorker, faults: ApplyFaults
    ) throws -> Bool {
        var pending = false
        for op in ops.reversed() {
            try faults.check(.beforeUndo(op.seq))
            if worker.reverse(op, fault: faults.undoSafeFS) == .failed { pending = true }
        }
        return pending
    }

    // MARK: Recovery

    /// The state of one apply folder's journal.
    public static func state(of applyFolder: URL) -> ApplyJournalState {
        let file = applyFolder.appendingPathComponent(JournalFormat.fileName)
        var st = stat()
        if lstat(file.path, &st) != 0, errno == ENOENT { return .none }
        do {
            switch try JournalReader.read(folder: applyFolder) {
            case .complete: return .complete
            case .rolledBack: return .rolledBack
            case .interrupted: return .interrupted
            case .damaged(let damage): return .damaged(damage.description)
            }
        } catch {
            return .damaged(String(describing: error))
        }
    }

    /// The apply folders under `appliesFolder` whose journal is interrupted, oldest first.
    /// The daemon offers Finish or Undo for each (H22, H25).
    public static func interruptedApplies(in appliesFolder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: appliesFolder.path)) ?? []
        return names.compactMap { name in Int(name).map { ($0, name) } }
            .sorted { $0.0 < $1.0 }
            .map { appliesFolder.appendingPathComponent($0.1) }
            .filter { state(of: $0) == .interrupted }
    }

    /// The apply folders under `appliesFolder` whose journal is complete but whose apply has
    /// no `applies` row, oldest first, each with the update rebuilt from `rows.json` and the
    /// journal (review B-2). Such a folder is left by a crash after the journal's `end` and
    /// before the caller's `recordApply`: the files are applied, the rows are still pending.
    ///
    /// Daemon start must call this beside `interruptedApplies` and pass each update to
    /// `GRDB.Database.recordApply`; `isRecorded` answers whether an `applies` row with that
    /// id exists. A folder whose `rows.json` cannot be read is returned with the error, so the
    /// daemon can report it. Reads only; changes nothing on disk.
    public static func unrecordedApplies(
        in appliesFolder: URL, isRecorded: (String) throws -> Bool
    ) -> [UnrecordedApply] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: appliesFolder.path)) ?? []
        var found: [UnrecordedApply] = []
        for (_, name) in names.compactMap({ name in Int(name).map { ($0, name) } })
            .sorted(by: { $0.0 < $1.0 })
        {
            let folder = appliesFolder.appendingPathComponent(name)
            guard case .complete(let contents)? = try? JournalReader.read(folder: folder),
                (try? isRecorded(contents.begin.applyId)) == false
            else { continue }
            do {
                let rows = try ApplyRowsFile.read(
                    from: folder, operationCount: contents.operations.count)
                guard rows.applyId == contents.begin.applyId,
                    rows.changeSetId == contents.begin.changeSetId
                else { throw ApplyError.journalDamaged("rows.json belongs to another apply") }
                // Every operation that was done carries a mark in a complete journal: the
                // apply marks each one, Finish marks each one it did not leave to someone else.
                let foreign = Set(contents.operations.map(\.seq)).subtracting(contents.marked)
                found.append(
                    UnrecordedApply(
                        folder: folder,
                        update: .success(
                            finishedUpdate(rows, ops: contents.operations, foreign: foreign))))
            } catch let error as ApplyError {
                found.append(UnrecordedApply(folder: folder, update: .failure(error)))
            } catch {
                found.append(
                    UnrecordedApply(
                        folder: folder,
                        update: .failure(.journalDamaged(String(describing: error)))))
            }
        }
        return found
    }

    /// Finishes or undoes an interrupted apply (H22, H25). Each operation is read from the
    /// state on disk, never from the marks (H21). A damaged journal changes nothing.
    public static func resumeApply(
        at location: ApplyLocation, choice: ResumeChoice, faults: ApplyFaults = ApplyFaults(),
        now: EpochMicroseconds
    ) throws -> ApplyReport {
        let contents = try readJournal(location, expect: .interrupted)
        let rows = try ApplyRowsFile.read(
            from: location.applyFolder, operationCount: contents.operations.count)
        guard rows.applyId == contents.begin.applyId,
            rows.changeSetId == contents.begin.changeSetId
        else { throw ApplyError.journalDamaged("rows.json belongs to another apply") }
        let root = try openRoot(location, begin: contents.begin)
        let ops = contents.operations
        let appender = try JournalAppender(folder: location.applyFolder)

        if choice == .undo {
            let worker = ApplyWorker(root: root, preFolder: location.preFolder, checkpoint: nil)
            for op in ops { worker.settleTemporary(op, choice: .undo) }
            let pending = try reverseAll(ops, worker: worker, faults: faults)
            if !pending { try appender.append(.rollback, sync: true) }
            return ApplyReport(
                applyId: rows.applyId, status: .undone,
                rows: rows.rows.map { recoveredRow($0, decision: nil) }, kept: worker.kept,
                store: undoUpdate(rows, worker: worker, ops: ops, now: now),
                undoPending: pending)
        }

        let checkpoint = try openCheckpoint(location)
        let worker = ApplyWorker(
            root: root, preFolder: location.preFolder, checkpoint: checkpoint)
        for op in ops { worker.settleTemporary(op, choice: .finish) }
        let sources = writeSources(rows.rows.map { ($0.path, $0.ops) }, ops)
        var foreign = worker.unsettled
        do {
            for op in ops where !worker.unsettled.contains(op.seq) {
                switch worker.classify(op) {
                case .done: break
                case .foreign:
                    foreign.insert(op.seq)
                    worker.keep(op.path, "changed by someone else; Aviary left it as it is")
                    continue
                case .notDone:
                    try faults.check(.beforeOperation(op.seq))
                    try worker.perform(op, source: sources[op.seq], fault: faults.undoSafeFS) {}
                    try faults.check(.afterOperation(op.seq))
                }
                // Review B-3: one mark per sequence, since the reader treats a repeated one as
                // damage. Every operation done carries one, which `unrecordedApplies` reads.
                if !contents.marked.contains(op.seq) {
                    try appender.append(.done(seq: op.seq), sync: false)
                }
            }
            try faults.check(.beforeEnd)
            try appender.append(.end, sync: true)
        } catch ApplyError.stopped(let step) {
            throw ApplyError.stopped(step)
        } catch {
            let pending = try reverseAll(ops, worker: worker, faults: faults)
            if !pending { try? appender.append(.rollback, sync: true) }
            return ApplyReport(
                applyId: rows.applyId, status: .rolledBack(mapped(error)),
                rows: rows.rows.map { recoveredRow($0, decision: nil) }, kept: worker.kept,
                store: undoUpdate(rows, worker: worker, ops: ops, now: now),
                undoPending: pending)
        }
        let update = finishedUpdate(rows, ops: ops, foreign: foreign)
        return ApplyReport(
            applyId: rows.applyId, status: .applied,
            rows: rows.rows.map { recoveredRow($0, decision: update.decisions[$0.path]) },
            kept: worker.kept, store: update)
    }

    /// The update of a finished apply: every row's decision and the `applies` row, without
    /// the operations in `foreign`. The apply's own path, Finish and `unrecordedApplies`
    /// share it, so a rebuilt update equals the one first returned.
    private static func finishedUpdate(
        _ rows: ApplyRowsFile, ops: [JournalOperation], foreign: Set<Int>
    ) -> ApplyStoreUpdate {
        // Spec is silent on a row of which a part was changed by someone else during the
        // crash: it is not marked applied and stays pending, with its paths listed.
        var decisions: [String: ChangeDecision] = [:]
        for row in rows.rows {
            if row.decision == .skipped || row.ops.allSatisfy({ !foreign.contains($0) }) {
                decisions[row.path] = row.decision
            }
        }
        return ApplyStoreUpdate(
            applyId: rows.applyId, runId: rows.runId, changeSetId: rows.changeSetId,
            ts: rows.ts,
            apply: applyRow(
                rows.applyId, rows.runId, rows.changeSetId, rows.ts,
                ops.filter { !foreign.contains($0.seq) }),
            decisions: decisions, undone: false)
    }

    // MARK: Undo

    /// Undoes a finished apply (H23): each operation is reversed only while its path holds
    /// exactly what the apply wrote. A file the person changed since is listed, not touched.
    /// The caller checks first that this is the run's latest apply
    /// (`GRDB.Database.checkUndoAllowed`).
    public static func undo(
        at location: ApplyLocation, faults: ApplyFaults = ApplyFaults(), now: EpochMicroseconds
    ) throws -> ApplyReport {
        let contents = try readJournal(location, expect: .complete)
        var st = stat()
        guard lstat(location.preFolder.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw ApplyError.invalidState(
                "The saved copies of this apply are gone, so it can't be undone.")
        }
        let rows = try ApplyRowsFile.read(
            from: location.applyFolder, operationCount: contents.operations.count)
        guard rows.applyId == contents.begin.applyId else {
            throw ApplyError.journalDamaged("rows.json belongs to another apply")
        }
        let root = try openRoot(location, begin: contents.begin)
        let worker = ApplyWorker(root: root, preFolder: location.preFolder, checkpoint: nil)
        for op in contents.operations.reversed() {
            try faults.check(.beforeUndo(op.seq))
            _ = worker.reverse(op, fault: faults.undoSafeFS)
        }
        let update = undoUpdate(rows, worker: worker, ops: contents.operations, now: now)
        return ApplyReport(
            applyId: rows.applyId, status: .undone,
            rows: rows.rows.map { recoveredRow($0, decision: update.decisions[$0.path]) },
            kept: worker.kept, store: update)
    }

    /// Rows whose every operation now holds `before` go back to `pending` (H23). Rows with no
    /// operation, and rows the person changed, keep their decision.
    private static func undoUpdate(
        _ rows: ApplyRowsFile, worker: ApplyWorker, ops: [JournalOperation],
        now: EpochMicroseconds
    ) -> ApplyStoreUpdate {
        var decisions: [String: ChangeDecision] = [:]
        for row in rows.rows where row.decision == .applied && !row.ops.isEmpty {
            if row.ops.allSatisfy({ worker.classify(ops[$0]) == .notDone }) {
                decisions[row.path] = .pending
            }
        }
        return ApplyStoreUpdate(
            applyId: rows.applyId, runId: rows.runId,
            changeSetId: rows.changeSetId, ts: now, apply: nil, decisions: decisions,
            undone: true)
    }

    // MARK: Helpers

    private enum Expect { case interrupted, complete }

    private static func readJournal(_ location: ApplyLocation, expect: Expect) throws
        -> JournalContents
    {
        let result: JournalReadResult
        do {
            result = try JournalReader.read(folder: location.applyFolder)
        } catch {
            throw ApplyError.journalDamaged(String(describing: error))
        }
        switch (result, expect) {
        case (.damaged(let damage), _): throw ApplyError.journalDamaged(damage.description)
        case (.interrupted(let contents), .interrupted): return contents
        case (.complete(let contents), .complete): return contents
        case (_, .interrupted):
            throw ApplyError.invalidState("This apply is not interrupted.")
        case (_, .complete):
            throw ApplyError.invalidState("Only a finished apply can be undone.")
        }
    }

    private static func openRoot(_ location: ApplyLocation, begin: JournalBegin? = nil) throws
        -> ProjectRoot
    {
        if let begin,
            begin.rootDevice != location.projectIdentity.device
                || begin.rootInode != location.projectIdentity.inode
        {
            throw ApplyError.journalDamaged("the journal names another project folder")
        }
        do {
            return try ProjectRoot(
                path: location.projectPath, expected: location.projectIdentity,
                forbidden: location.forbidden)
        } catch let error as SafeFSError {
            throw ApplyError.rootRefused(error)
        }
    }

    private static func openCheckpoint(_ location: ApplyLocation) throws -> ProjectRoot {
        var st = stat()
        guard lstat(location.checkpointPath, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw ApplyError.invalidState("The checkpoint of this run is missing.")
        }
        let identity = FolderIdentity(
            device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino))
        do {
            return try ProjectRoot(path: location.checkpointPath, expected: identity, forbidden: [])
        } catch {
            throw ApplyError.invalidState("The checkpoint of this run can't be opened.")
        }
    }

    /// The checkpoint path each write reads: always the row's own `path` (A), also for Keep
    /// both and renames.
    static func writeSources(_ rows: [(String, [Int])], _ ops: [JournalOperation]) -> [Int:
        String]
    {
        var sources: [Int: String] = [:]
        for (path, seqs) in rows {
            for seq in seqs where seq < ops.count && ops[seq].op == .write { sources[seq] = path }
        }
        return sources
    }

    /// H22 and ADR 0007: refuse before the first write when the bytes to write, with the
    /// copies in `pre/` when they share the volume, do not fit. Spec is silent on the margin;
    /// the count is the plain sum, which is conservative because clones take no space.
    private static func checkSpace(
        _ ops: [JournalOperation], sources: [Int: String], root: ProjectRoot,
        checkpoint: ProjectRoot, location: ApplyLocation, faults: ApplyFaults
    ) throws {
        var written: Int64 = 0
        var saved: Int64 = 0
        for op in ops {
            if op.op == .write, let source = sources[op.seq],
                let file = try? checkpoint.openRegular(RelativePath(source))
            {
                written += file.size
            }
            if op.op == .write || op.op == .delete, case .file? = op.before,
                let file = try? root.openRegular(RelativePath(op.path))
            {
                saved += file.size
            }
        }
        var dataFolder = location.applyFolder.deletingLastPathComponent()
        while dataFolder.path != "/", PreFolder.device(dataFolder.path) == nil {
            dataFolder = dataFolder.deletingLastPathComponent()
        }
        let sameVolume = PreFolder.device(dataFolder.path) == location.projectIdentity.device
        let projectNeed = written + (sameVolume ? saved : 0)
        let projectFree = faults.freeBytes?(location.projectPath) ?? root.freeBytes() ?? 0
        guard projectNeed <= projectFree else {
            throw ApplyError.notEnoughSpace(needed: projectNeed, free: projectFree)
        }
        if !sameVolume {
            let free =
                faults.freeBytes?(dataFolder.path) ?? PreFolder.freeBytes(dataFolder.path) ?? 0
            guard saved <= free else { throw ApplyError.notEnoughSpace(needed: saved, free: free) }
        }
    }

    /// Creates `applies/<n>/`, `pre/`, `rows.json` and the journal, in that order. Refuses
    /// when the folder exists. On a failure, removes what it made: the project is untouched.
    private static func prepareFolder(
        _ location: ApplyLocation, request: ApplyRequest, root: ProjectRoot, plan: ApplyPlan,
        rows: ApplyRowsFile, faults: ApplyFaults
    ) throws -> JournalWriter {
        let folder = location.applyFolder
        let parent = folder.deletingLastPathComponent().path
        if mkdir(parent, 0o700) != 0, errno != EEXIST {
            throw ApplyError.applyFolder("\(parent): \(Errno.text(errno))")
        }
        guard mkdir(folder.path, 0o700) == 0 else {
            throw ApplyError.applyFolder("\(folder.path): \(Errno.text(errno))")
        }
        do {
            guard mkdir(location.preFolder.path, 0o700) == 0 else {
                throw ApplyError.applyFolder("pre: \(Errno.text(errno))")
            }
            try rows.write(to: folder)
            let hook = faults.journal
            return try JournalWriter(
                folder: folder,
                begin: JournalBegin(
                    applyId: request.applyId, changeSetId: request.changeSetId,
                    rootDevice: root.identity.device, rootInode: root.identity.inode,
                    count: plan.operations.count),
                operations: plan.operations,
                faultHook: hook.map { call in { step in try call(step) } })
        } catch {
            try? FileManager.default.removeItem(at: folder)
            if let error = error as? ApplyError { throw error }
            throw ApplyError.applyFolder(String(describing: error))
        }
    }

    private static func applyRow(
        _ id: String, _ runId: RunID, _ changeSetId: String, _ ts: EpochMicroseconds,
        _ ops: [JournalOperation]
    ) -> Apply {
        func split(_ state: JournalPathState?) -> (String?, Int?) {
            if case .file(let hash, let mode)? = state { return (hash, Int(mode)) }
            return (nil, nil)
        }
        let files = ops.filter { $0.op != .mkdir && $0.op != .rmdir }.map { op in
            let (preHash, preMode) = split(op.before)
            let (postHash, postMode) = split(op.after)
            return ApplyFileEntry(
                path: op.path, preHash: preHash, postHash: postHash, preMode: preMode,
                postMode: postMode)
        }
        return Apply(
            id: id, runId: runId, changesetId: changeSetId, mode: .manual, ts: ts, files: files,
            undoneAt: nil)
    }

    private static func rowReport(_ file: PlannedFile, decision: ChangeDecision?)
        -> ApplyRowReport
    {
        ApplyRowReport(
            path: file.path, oldPath: file.oldPath, keptBothPath: file.keptBothPath,
            verdict: file.verdict, outcome: file.outcome, decision: decision)
    }

    private static func recoveredRow(_ row: ApplyRowsFile.Row, decision: ChangeDecision?)
        -> ApplyRowReport
    {
        ApplyRowReport(
            path: row.path, oldPath: row.oldPath, keptBothPath: row.keptBothPath,
            verdict: .clean, outcome: row.decision == .skipped ? .skipped : .write,
            decision: decision)
    }

    /// The error a rollback reports: disk full is `capacity` (ADR 0007).
    static func mapped(_ error: Error) -> AviaryError {
        switch error {
        case let error as SafeFSError: return error.aviaryError
        case let error as ApplyError: return error.aviaryError
        case let error as AviaryError: return error
        case JournalError.io(let call, let code) where code == ENOSPC || code == EDQUOT:
            return AviaryError(.capacity, message: "The disk is full (journal \(call)).")
        default: return AviaryError(.internal, message: String(describing: error))
        }
    }
}
