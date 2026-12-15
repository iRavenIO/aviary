import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation

// An apply of the live change set while the run goes on (amendment C68, changing ruling C21).
//
// The live set compares the run's baseline with the VM's share workspace. It can be applied
// only at the end of the agent's turn it was made at (`LiveApplyGate`), and only when no newer
// listing is on its way. The apply is the normal one: the same row checks, the same planner and
// conflict rules, the same journal and Undo. Only the source of the agent's files differs: the
// share workspace instead of the final checkpoint. Every file is checked against the hash the
// person reviewed when it is read and again once it is written, so a file the agent changed
// after the listing is refused, never written.
//
// After the apply the baseline takes the reviewed content of each decided path, so later turns
// diff against it and the final change set lists those files only when the agent changes them
// again. A crash between the write and this base move leaves the old base: the next listing
// shows the applied files again, and an apply of them finds the project already equal to the
// agent's copy (`alreadyEqual`) and writes nothing. Nothing is overwritten.
//
// An Undo while the run goes on puts the project's restored content back into the baseline for
// the paths it undid, so the agent's version is offered again. Once the run has ended, its final
// set was listed against the moved base, so an Undo of a live apply is refused. A Finish of an
// interrupted live apply goes through the same gate and moves the base of its applied paths.

extension ChangeService {
    /// The live summary fields of amendment C68; a final set's summary is returned as it is.
    func liveDecorated(_ summary: ChangeSetSummary, run: RunID) -> ChangeSetSummary {
        guard summary.changeSet.isLive else { return summary }
        var summary = summary
        let turn = liveTurns[run]
        summary.liveTurn = turn
        summary.applicableLive =
            turn != nil && applyGate.isIdle(run: run, turn: turn) && !liveBusy.contains(run)
            && livePending[run] == nil
        return summary
    }

    /// True when `setId` is the live change set of `run`. An id of another run is unknown.
    func isLiveSet(_ setId: String, run: RunID) async throws(AviaryError) -> Bool {
        let found = try await db { db -> Bool? in
            guard let set = try db.changeSet(id: setId), set.runId == run else { return nil }
            return set.isLive
        }
        guard let found else { throw Self.unknownChangeSet() }
        return found
    }

    /// Applies rows of the live change set at the end of the turn `request.liveTurn`.
    func applyLive(
        _ request: ApplyChangesRequest, run: RunID,
        progress: (@Sendable (ApplyProgress) -> Void)?
    ) async throws(AviaryError) -> ApplyResult {
        try await refuseDirect(run)
        let setId = request.changeSetId
        guard let turn = request.liveTurn else { throw LiveApplyGate.staleRefusal() }
        let (runRow, project) = try await loadRun(run)
        guard runRow.state == .running, let vm = runRow.vmId, let head = Self.liveHead(data, vm)
        else {
            throw AviaryError(.invalidState, message: "The run has no live workspace.")
        }
        let identity = try Self.identity(project)
        let key = Self.rootKey(project, run: run)
        // The project's root first: the turn gate holds the agent's input, so it is taken only
        // once a clean-up, an Undo or another apply of the project has let go.
        try await claimAfterCleanup(key)
        defer { release(key) }
        try refuseDeleting(run)
        try refuseInterrupted(run)
        try Self.checkSelections(request)
        try claimLiveGate(run: run, turn: turn)
        defer { releaseLiveGate(run: run) }
        progress?(ApplyProgress(phase: .checking))

        let chosen = try await pendingRows(request, setId: setId)
        let baseline = data.baseline(run).path
        let (changes, folders) = try await Self.detached {
            try Self.planChanges(chosen, baseline: baseline, checkpoint: head)
        }
        let folder = Self.nextApplyFolder(data, run)
        let location = ApplyLocation(
            projectPath: project.path, projectIdentity: identity, forbidden: forbidden,
            checkpointPath: head, applyFolder: folder)
        let applyRequest = ApplyRequest(
            applyId: UUID().uuidString.lowercased(), runId: run, changeSetId: setId,
            changes: changes, resolutions: request.resolutions.mapValues(Self.resolution),
            exclusions: Exclusions(
                extraPatterns: CheckpointRunSettings(effectiveConfig: runRow.effectiveConfig)
                    .exclude),
            checkpointFolders: folders)
        activeFolders.insert(folder.path)
        defer { activeFolders.remove(folder.path) }
        // Review S1: the gate stays closed until the base moved.
        await holdMacSync(run)
        defer { releaseMacSync(run) }
        let faults = engineFaults(progress)
        let now = clock()
        let report = try await Self.detached {
            try ApplyEngine.apply(applyRequest, at: location, faults: faults, now: now)
        }
        progress?(ApplyProgress(phase: .recording))
        if let decided = report.store?.decisions {
            // Spec is silent: whether a row the person kept as theirs (keepMine) or skipped
            // moves the base. It does: the person decided on that version of the agent, so it
            // is not offered again until the agent changes the file once more.
            let moved = changes.filter { decided[$0.path] != nil }
            let missed = await Self.detachedQuiet {
                Self.moveBase(moved, baseline: baseline, head: head)
            }
            if !missed.isEmpty {
                liveLog?(
                    "Run \(run.rawValue): the base of \(missed.count) applied files was not "
                        + "moved; the next listing shows them again.")
            }
        }
        try await record(report)
        let summary = try await currentSummary(setId, run: run)
        progress?(ApplyProgress(phase: .done))
        return Self.result(report, changeSet: summary)
    }

    /// Takes the turn gate for a write of the live set: the listing of `turn` must be the newest
    /// one, no listing may be under way, and the gate refuses while a turn runs and while
    /// another apply holds it. With no turn, any turn end will do (a Finish). Call
    /// `releaseLiveGate` on every way out.
    func claimLiveGate(run: RunID, turn: Int?) throws(AviaryError) {
        if let turn, liveTurns[run] != turn { throw LiveApplyGate.staleRefusal() }
        try refuseLiveBusy(run)
        if let turn {
            try applyGate.claim(run: run, turn: turn)
        } else {
            try applyGate.claimIdle(run: run)
        }
        liveApplying.insert(run)
    }

    func releaseLiveGate(run: RunID) {
        liveApplying.remove(run)
        applyGate.release(run: run)
    }

    /// Marks a listing of `run` under way, or not. For tests.
    func setLiveBusy(_ run: RunID, _ busy: Bool) {
        if busy { liveBusy.insert(run) } else { liveBusy.remove(run) }
    }

    /// Holds `key` as a clean-up does, until `releaseCleanup`. For tests.
    func holdAsCleanup(_ key: String) throws(AviaryError) {
        try claim(key)
        cleaningKeys.insert(key)
    }

    /// Refuses while a listing of the live set is under way or waits to run.
    func refuseLiveBusy(_ run: RunID) throws(AviaryError) {
        guard !liveBusy.contains(run), livePending[run] == nil else {
            throw AviaryError(
                .invalidState,
                message: "The agent's newest changes are being listed. Try again in a moment.")
        }
    }

    /// The selected rows: each a pending row of the set that H12 allows.
    func pendingRows(_ request: ApplyChangesRequest, setId: String) async throws(AviaryError)
        -> [Change]
    {
        let rows = try await db { db in
            try Change.fetchAll(
                db, sql: "SELECT * FROM changes WHERE changesetId = ?", arguments: [setId])
        }
        let byPath = Dictionary(rows.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var chosen: [Change] = []
        for path in request.selections {
            guard let row = byPath[path] else { throw Self.unknownPath() }
            guard row.decision == .pending else {
                throw AviaryError(
                    .invalidState,
                    message: "The change \(ChangePathDisplay.display(path)) is already "
                        + "\(row.decision.rawValue). Only pending changes can be applied.")
            }
            if let refusal = Self.refusal(row) { throw refusal }
            chosen.append(row)
        }
        return chosen
    }

    // MARK: The base

    /// Gives the baseline the reviewed state of each change: the agent's file at its path, and
    /// no file at the old path of a rename. A path whose share copy no longer holds the reviewed
    /// content is left as it was. Returns the paths left as they were.
    static func moveBase(_ changes: [PlanChange], baseline: String, head: String) -> [String] {
        guard let base = try? openOwn(baseline), let live = try? openOwn(head) else {
            return changes.map(\.path)
        }
        var missed: [String] = []
        for change in changes {
            guard let path = try? RelativePath(change.path) else {
                missed.append(change.path)
                continue
            }
            if let text = change.oldPath, text != change.path {
                guard let old = try? RelativePath(text),
                    copyIntoBase(old, from: live, base: base, expected: .absent)
                else {
                    missed.append(change.path)
                    continue
                }
            }
            if !copyIntoBase(path, from: live, base: base, expected: change.agent) {
                missed.append(change.path)
            }
        }
        return missed
    }

    /// Puts the state `source` holds at `path` into `base`: a regular file is written, an
    /// absent one removed. With `expected`, the source must hold exactly that. Anything else (a
    /// link, a folder, an error) leaves the base as it was and returns false.
    static func copyIntoBase(
        _ path: RelativePath, from source: ProjectRoot, base: ProjectRoot,
        expected: PlanPathState?
    ) -> Bool {
        do {
            let want = try source.planState(path)
            if let expected, want != expected { return false }
            let have = try base.planState(path)
            if have == want { return true }
            var oldHash: String?
            switch have {
            case .absent: break
            case .file(let hash, _): oldHash = hash
            case .directory, .symlink, .other: return false
            }
            switch want {
            case .file(let hash, let mode):
                let file = try source.openRegular(path)
                guard try file.sha256() == hash else { return false }
                _ = try base.makeParentFolders(of: path)
                try base.atomicWrite(
                    path, from: .descriptor(file.descriptor.fd), mode: mode_t(mode),
                    replacing: oldHash != nil, expected: oldHash)
                return try base.planState(path) == want
            case .absent:
                guard let oldHash else { return true }
                try base.unlinkFile(path, expected: oldHash)
                return true
            case .directory, .symlink, .other:
                return false
            }
        } catch {
            return false
        }
    }

    /// The id of the live change set of `run`.
    static func liveSetId(_ run: RunID) -> String { "live-" + run.rawValue }

    /// A run whose baseline and share workspace are still in use: running or paused.
    static func isGoing(_ state: RunState) -> Bool { state == .running || state == .paused }

    static func liveUndoAfterEnd() -> AviaryError {
        AviaryError(
            .invalidState,
            message: "This apply was made while the run was going, and the run has ended since. "
                + "Its final changes were listed after this apply, so an Undo now could lose "
                + "the agent's later work. Change the files back by hand or with your version "
                + "control.")
    }

    /// The baseline of a run that goes on takes the project's state of paths of the apply in
    /// `folder`: after an Undo, every path and old path, so the agent's version is listed
    /// again; after a Finish (`appliedOnly`), the paths and old paths of applied rows, so they
    /// are not listed again. A row kept as the person's, skipped or kept both is left out of a
    /// Finish: its project file is the person's, and the agent's version stays offered.
    func syncBaseFromProject(
        run: RunID, folder: URL, project: Project, identity: FolderIdentity, appliedOnly: Bool
    ) async {
        guard let state = try? await db({ try $0.run(id: run)?.state }), Self.isGoing(state),
            let rows = Self.rowsFile(folder), rows.changeSetId == Self.liveSetId(run)
        else { return }
        let picked = rows.rows.filter {
            !appliedOnly || ($0.decision == .applied && $0.keptBothPath == nil)
        }
        let paths = Array(
            Set(picked.flatMap { [$0.path, $0.oldPath].compactMap { $0 } })
        ).sorted()
        let baseline = data.baseline(run).path
        let projectPath = project.path
        let forbidden = forbidden
        _ = await Self.detachedQuiet { () -> Bool in
            guard let base = try? Self.openOwn(baseline),
                let root = try? ProjectRoot(
                    path: projectPath, expected: identity, forbidden: forbidden)
            else { return false }
            for text in paths {
                guard let path = try? RelativePath(text) else { continue }
                _ = Self.copyIntoBase(path, from: root, base: base, expected: nil)
            }
            return true
        }
    }

    /// The rows file of an apply folder, or nil.
    static func rowsFile(_ folder: URL) -> ApplyRowsFile? {
        let url = folder.appendingPathComponent(ApplyRowsFile.fileName)
        guard let data = try? Data(contentsOf: url), data.count <= ApplyRowsFile.maxBytes else {
            return nil
        }
        return try? JSONDecoder().decode(ApplyRowsFile.self, from: data)
    }

    /// Runs `work` off the actor; it does not throw.
    static func detachedQuiet<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached { work() }.value
    }
}
