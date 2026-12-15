import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation
import GRDB
import Synchronization

/// How far an apply is, for a progress line.
public struct ApplyProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        /// The rows and the run's saved files are being checked.
        case checking
        /// Operation `operationsDone` is on disk.
        case writing
        /// The outcome is being written to the database.
        case recording
        case done
    }

    public var phase: Phase
    public var operationsDone: Int

    public init(phase: Phase, operationsDone: Int = 0) {
        self.phase = phase
        self.operationsDone = operationsDone
    }
}

extension ChangeService {
    // MARK: Apply

    public func apply(_ request: ApplyChangesRequest) async throws(AviaryError) -> ApplyResult {
        try await apply(request, progress: nil)
    }

    /// Applies the selected rows (H17 to H22). Every selected row must be a pending row of the
    /// change set that H12 allows; a choice must name a selected row.
    public func apply(
        _ request: ApplyChangesRequest, progress: (@Sendable (ApplyProgress) -> Void)?
    ) async throws(AviaryError) -> ApplyResult {
        let run = try Self.runID(request.runId)
        try await refuseDirect(run)
        let setId = request.changeSetId
        // Amendment C68: the live set is applied at a turn end, by its own path.
        if try await isLiveSet(setId, run: run) {
            return try await applyLive(request, run: run, progress: progress)
        }
        let (runRow, project) = try await loadRun(run)
        try await requireFinalSet(setId, run: run)
        let identity = try Self.identity(project)
        let key = Self.rootKey(project, run: run)
        try await claimAfterCleanup(key)
        defer { release(key) }
        try refuseDeleting(run)
        try refuseInterrupted(run)
        try await refuseCarried(run)
        try Self.checkSelections(request)
        progress?(ApplyProgress(phase: .checking))

        let chosen = try await pendingRows(request, setId: setId)

        let checkpoint = Self.checkpointPath(data, run)
        let baseline = data.baseline(run).path
        let selected = chosen
        let (changes, folders) = try await Self.detached {
            try Self.planChanges(selected, baseline: baseline, checkpoint: checkpoint)
        }
        let folder = Self.nextApplyFolder(data, run)
        let location = ApplyLocation(
            projectPath: project.path, projectIdentity: identity, forbidden: forbidden,
            checkpointPath: checkpoint, applyFolder: folder)
        let applyRequest = ApplyRequest(
            applyId: UUID().uuidString.lowercased(), runId: run, changeSetId: setId,
            changes: changes, resolutions: request.resolutions.mapValues(Self.resolution),
            exclusions: Exclusions(
                extraPatterns: CheckpointRunSettings(effectiveConfig: runRow.effectiveConfig)
                    .exclude),
            checkpointFolders: folders)
        activeFolders.insert(folder.path)
        defer { activeFolders.remove(folder.path) }
        await holdMacSync(run)
        defer { releaseMacSync(run) }
        let faults = engineFaults(progress)
        let now = clock()
        let report = try await Self.detached {
            try ApplyEngine.apply(applyRequest, at: location, faults: faults, now: now)
        }
        progress?(ApplyProgress(phase: .recording))
        try await record(report)
        // E92: once the claim is released, a set this apply decided is cleaned up.
        queueCleanup(run)
        let summary = try await currentSummary(setId, run: run)
        progress?(ApplyProgress(phase: .done))
        return Self.result(report, changeSet: summary)
    }

    // MARK: Undo

    /// Undoes the run's latest apply that is not undone (H23, H34).
    public func undo(_ request: ApplyRef) async throws(AviaryError) -> ApplyResult {
        let run = try Self.runID(request.runId)
        let applyId = request.applyId
        try await refuseDirect(run)
        let (runRow, project) = try await loadRun(run)
        guard let apply = try await db({ try $0.apply(id: applyId) }), apply.runId == run else {
            throw Self.unknownApply()
        }
        let identity = try Self.identity(project)
        let key = Self.rootKey(project, run: run)
        try await claimAfterCleanup(key)
        defer { release(key) }
        try refuseDeleting(run)
        try refuseInterrupted(run)
        try await refuseCarried(run)
        try await db { try $0.checkUndoAllowed(applyId: applyId, runId: run) }
        guard let folder = completeApplyFolder(run, applyId: applyId) else {
            throw AviaryError(
                .invalidState,
                message: "The saved copies of this apply are gone, so it can't be undone.")
        }
        // Amendment C68: an Undo of a live apply also gives the base back the restored
        // content, so no listing of the live set may run meanwhile. Once the run has ended its
        // final set was made against the moved base, so the Undo is refused.
        let isLive = Self.rowsFile(folder)?.changeSetId == Self.liveSetId(run)
        if isLive {
            guard Self.isGoing(runRow.state) else { throw Self.liveUndoAfterEnd() }
            try refuseLiveBusy(run)
            liveApplying.insert(run)
        }
        defer { if isLive { liveApplying.remove(run) } }
        let location = ApplyLocation(
            projectPath: project.path, projectIdentity: identity, forbidden: forbidden,
            checkpointPath: Self.checkpointPath(data, run), applyFolder: folder)
        activeFolders.insert(folder.path)
        defer { activeFolders.remove(folder.path) }
        // Review S1: the gate stays closed until the base took the restored content.
        await holdMacSync(run)
        defer { releaseMacSync(run) }
        let faults = faults
        let now = clock()
        let report = try await Self.detached {
            try ApplyEngine.undo(at: location, faults: faults, now: now)
        }
        try await record(report)
        // Amendment C68: an Undo of a live apply gives the base back its restored content.
        if isLive, case .undone = report.status {
            await syncBaseFromProject(
                run: run, folder: folder, project: project, identity: identity,
                appliedOnly: false)
        }
        // The live set of a live apply is replaced at each turn end and goes when the run ends;
        // the Undo stands without it.
        let setId = apply.changesetId
        let exists = try await db { try $0.changeSet(id: setId)?.runId == run }
        return Self.result(
            report, changeSet: exists ? try await currentSummary(setId, run: run) : nil)
    }

    // MARK: Resume

    /// Finish or Undo of an interrupted apply of the run (H22, H25).
    public func resumeApply(_ request: ResumeApplyRequest) async throws(AviaryError)
        -> ApplyResult
    {
        let run = try Self.runID(request.runId)
        let applyId = request.applyId
        let (runRow, project) = try await loadRun(run)
        let key = Self.rootKey(project, run: run)
        try await claimAfterCleanup(key)
        defer { release(key) }
        try refuseDeleting(run)
        try await refuseCarried(run)
        guard let found = interruptedApplies(run).first(where: { $0.applyId == applyId }) else {
            let known = try await db { try $0.apply(id: applyId)?.runId == run }
            if known {
                throw AviaryError(
                    .invalidState,
                    message: "This apply was not interrupted, so there is nothing to finish "
                        + "or undo.")
            }
            throw Self.unknownApply()
        }
        // Amendment C68: a live apply while the run goes on is resumed like a live apply: at the
        // end of a turn, through the turn gate, with no listing under way. A Finish reads the
        // agent's files from the share workspace, each checked against its hash again, and
        // moves the base. Once the run has ended the share is gone: a Finish reads the final
        // checkpoint, whose files must hold the same hashes, or the apply rolls back.
        let isLive = found.changeSetId == Self.liveSetId(run)
        let liveGoing = isLive && Self.isGoing(runRow.state)
        var source = Self.checkpointPath(data, run)
        if liveGoing {
            guard let vm = runRow.vmId, let head = Self.liveHead(data, vm) else {
                throw AviaryError(.invalidState, message: "The run has no live workspace.")
            }
            source = head
            try claimLiveGate(run: run, turn: nil)
        }
        defer { if liveGoing { releaseLiveGate(run: run) } }
        let identity = try Self.identity(project)
        let location = ApplyLocation(
            projectPath: project.path, projectIdentity: identity,
            forbidden: forbidden, checkpointPath: source, applyFolder: found.folder)
        activeFolders.insert(found.folder.path)
        defer { activeFolders.remove(found.folder.path) }
        await holdMacSync(run)
        defer { releaseMacSync(run) }
        let choice: ResumeChoice = request.choice == .finish ? .finish : .undo
        let faults = faults
        let now = clock()
        var report = try await Self.detached {
            try ApplyEngine.resumeApply(at: location, choice: choice, faults: faults, now: now)
        }
        if isLive {
            // The live set's id is kept from listing to listing, so its rows now may be of a
            // newer listing: none is marked. The moved base takes the applied paths out of the
            // next listing.
            report.store?.decisions = [:]
            if liveGoing, choice == .finish, report.status == .applied {
                await syncBaseFromProject(
                    run: run, folder: found.folder, project: project, identity: identity,
                    appliedOnly: true)
            }
        }
        try await record(report)
        // E92: a Finish that decided the set leads to its clean-up after the release.
        queueCleanup(run)
        let setId = found.changeSetId
        let ours = try await db { try $0.changeSet(id: setId)?.runId == run }
        return Self.result(
            report, changeSet: ours ? try await currentSummary(setId, run: run) : nil)
    }

    // MARK: Discard

    /// Marks every pending row `discarded` (H24). The project is not touched.
    public func discard(_ request: ChangeSetRef) async throws(AviaryError) -> ChangeSetSummary {
        let run = try Self.runID(request.runId)
        let setId = request.changeSetId
        let (_, project) = try await loadRun(run)
        try await requireFinalSet(setId, run: run)
        let key = Self.rootKey(project, run: run)
        try await claimAfterCleanup(key)
        defer { release(key) }
        try refuseDeleting(run)
        try refuseInterrupted(run)
        try await refuseCarried(run)
        let now = clock()
        try await db(write: true) { db in
            let pending = try String.fetchAll(
                db, sql: "SELECT path FROM changes WHERE changesetId = ? AND decision = ?",
                arguments: [setId, ChangeDecision.pending.rawValue])
            guard !pending.isEmpty else {
                throw AviaryError(
                    .invalidState, message: "This change set has no pending changes to discard.")
            }
            try db.setDecisions(changesetId: setId, paths: pending, to: .discarded, at: now)
        }
        // E92: the discard decided the set, so the run is cleaned up after the release.
        queueCleanup(run)
        return try await currentSummary(setId, run: run)
    }

    // MARK: Helpers

    /// The run and its project, with the folder identity the run recorded at its start when it
    /// recorded one. An unknown run is `notFound`.
    /// Said for an apply or an Undo of a Direct mount run (spec 9.12).
    public static let directNoReviewMessage =
        "A Direct mount run has no Review: its changes are already in the project."

    /// Spec 9.12: a Direct mount run has no change set, Apply or Undo. Refused before anything
    /// else is read, whatever rows the database holds.
    func refuseDirect(_ run: RunID) async throws(AviaryError) {
        let mode = try await db { db -> FilesystemMode? in try db.run(id: run)?.filesystemMode }
        if mode == .direct {
            throw AviaryError(.invalidState, message: Self.directNoReviewMessage)
        }
    }

    func loadRun(_ run: RunID) async throws(AviaryError) -> (Run, Project) {
        let read = try await db { db -> (Run?, Project?) in
            guard let row = try db.run(id: run) else { return (nil, nil) }
            return (row, try db.project(id: row.projectId))
        }
        guard let row = read.0 else { throw Self.unknownRun(run) }
        guard var project = read.1 else {
            throw AviaryError(.invalidState, message: "The project of this run is not recorded.")
        }
        // H36: the folder the run was started on, not the folder the project has now.
        if let identity = try RunProjectIdentity.read(data: data, run: run) {
            project.volumeId = String(identity.device)
            project.fileId = String(identity.inode)
        }
        return (row, project)
    }

    static func identity(_ project: Project) throws(AviaryError) -> FolderIdentity {
        guard let identity = projectIdentity(project) else {
            throw AviaryError(
                .invalidState,
                message: "The project's folder identity is not recorded, so Aviary can't check "
                    + "that it writes to the right folder. Nothing was written.")
        }
        return identity
    }

    func refuseInterrupted(_ run: RunID) throws(AviaryError) {
        guard interruptedApplies(run).isEmpty else {
            throw AviaryError(
                .invalidState,
                message: "An earlier apply of this run was interrupted. Choose Finish or Undo "
                    + "for it first.")
        }
    }

    func record(_ report: ApplyReport) async throws(AviaryError) {
        guard let store = report.store else { return }
        try await db(write: true) { try $0.recordApply(store) }
    }

    /// The change set must be one of this run, and not the live one (`refreshLive`).
    func requireFinalSet(_ setId: String, run: RunID) async throws(AviaryError) {
        let found = try await db { db -> (Bool, Bool) in
            guard let set = try db.changeSet(id: setId), set.runId == run else {
                return (false, false)
            }
            return (true, set.isLive)
        }
        guard found.0 else { throw Self.unknownChangeSet() }
        if found.1 { throw Self.liveRefusal() }
    }

    func currentSummary(_ setId: String, run: RunID) async throws(AviaryError)
        -> ChangeSetSummary
    {
        let read = try await db { db -> (ChangeSet, Int, Apply?, RunID?)? in
            guard let stored = try db.changeSet(id: setId), stored.runId == run else { return nil }
            let set = try Self.carriedIncomplete(stored, db)
            return (
                set, try db.changeCount(changesetId: setId), try db.latestApply(runId: run),
                try db.carriedInto(runId: run)
            )
        }
        guard let (set, total, latest, carried) = read else { throw Self.unknownChangeSet() }
        return Self.carriedDecorated(
            liveDecorated(
                Self.summary(
                    set, total: total, interrupted: interruptedApplies(run), latest: latest),
                run: run), into: carried)
    }

    /// The engine's hooks, with a progress line after each operation. The observer never
    /// stops the engine.
    func engineFaults(_ progress: (@Sendable (ApplyProgress) -> Void)?) -> ApplyFaults {
        var result = faults
        guard let progress else { return result }
        let inner = faults.stop
        let done = Mutex(0)
        result.stop = { step in
            if case .afterOperation = step {
                let count = done.withLock { value in
                    value += 1
                    return value
                }
                progress(ApplyProgress(phase: .writing, operationsDone: count))
            }
            return inner?(step) ?? false
        }
        return result
    }

    /// The request's shape: at least one selection, none twice, and each choice for a
    /// selected row.
    static func checkSelections(_ request: ApplyChangesRequest) throws(AviaryError) {
        guard !request.selections.isEmpty else {
            throw AviaryError(.invalidState, message: "Select at least one change to apply.")
        }
        let selected = Set(request.selections)
        guard selected.count == request.selections.count else {
            throw AviaryError(.invalidState, message: "A change is selected twice.")
        }
        guard request.resolutions.keys.allSatisfy(selected.contains) else {
            throw AviaryError(
                .invalidState, message: "A choice names a change that is not selected.")
        }
    }

    /// H12: a row Aviary never applies.
    static func refusal(_ row: Change) -> AviaryError? {
        let display = ChangePathDisplay.display(row.path)
        if row.kind == .typeChanged {
            return AviaryError(
                .invalidState,
                message: "The change \(display) changes a file's type, which Aviary can't apply.")
        }
        for flag in [ChangeFlag.notAppliable, .symlink, .special] where row.flags.contains(flag) {
            let why = row.reason.map { ": \($0)" } ?? " (\(flag.rawValue))"
            return AviaryError(
                .invalidState, message: "The change \(display) can't be applied\(why).")
        }
        return nil
    }

    static func resolution(_ choice: ChangeResolution) -> ConflictResolution {
        switch choice {
        case .keepMine: .keepMine
        case .takeAgents: .takeAgents
        case .keepBoth: .keepBoth
        }
    }

    /// Runs engine work off the actor. Errors become `AviaryError` as the engine maps them.
    static func detached<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return try await Task.detached { try work() }.value
        } catch let error as ApplyError {
            throw error.aviaryError
        } catch let error as AviaryError {
            throw error
        } catch {
            throw ApplyEngine.mapped(error)
        }
    }

    /// B and A of each row, read from the run's baseline and checkpoint, and the folders of
    /// the checkpoint above the rows (H17, H19). Each value must match the row's hashes, so
    /// the apply writes what the person reviewed.
    static func planChanges(_ rows: [Change], baseline: String, checkpoint: String) throws
        -> ([PlanChange], Set<String>)
    {
        let base = try openOwn(baseline)
        let head = try openOwn(checkpoint)
        var changes: [PlanChange] = []
        var folders: Set<String> = []
        var seen: Set<String> = []
        for row in rows {
            let display = ChangePathDisplay.display(row.path)
            let path: RelativePath
            let old: RelativePath?
            do {
                path = try RelativePath(row.path)
                old = try row.oldPath.map { try RelativePath($0) }
            } catch {
                throw AviaryError(
                    .invalidState, message: "The change \(display) has a path Aviary can't apply.")
            }
            let b = try base.planState(old ?? path)
            let a = try head.planState(path)
            guard matches(b, row.baseHash), matches(a, row.agentHash) else {
                throw AviaryError(
                    .invalidState,
                    message: "The run's saved copy of \(display) no longer matches its change "
                        + "set. Nothing was written.")
            }
            changes.append(
                PlanChange(
                    path: row.path, kind: row.kind, oldPath: row.oldPath, base: b, agent: a,
                    flags: row.flags, reason: row.reason))
            for count in 1..<path.parts.count {
                let prefix = path.parts[0..<count].joined(separator: "/")
                guard seen.insert(prefix).inserted, let folder = try? RelativePath(prefix)
                else { continue }
                if (try? head.planState(folder)) == .directory { folders.insert(prefix) }
            }
        }
        return (changes, folders)
    }

    static func matches(_ state: PlanPathState, _ hash: String?) -> Bool {
        switch state {
        case .absent: hash == nil
        case .file(let found, _): hash == found
        case .directory, .symlink, .other: false
        }
    }

    /// Opens a folder of the data folder (baseline or checkpoint) for reads.
    static func openOwn(_ path: String) throws -> ProjectRoot {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw AviaryError(
                .invalidState,
                message: "The run's saved files are gone, so its changes can't be applied.")
        }
        return try ProjectRoot(path: path, expected: FolderIdentity(st), forbidden: [])
    }
}
