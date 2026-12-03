import AviaryKit
import AviaryStorage
import Foundation

/// An apply folder whose journal is interrupted, with the ids its `begin` names.
struct InterruptedFolder: Sendable, Equatable {
    var folder: URL
    var applyId: String
    var changeSetId: String
}

extension ChangeService {
    // MARK: Folders

    /// `runs/<id>/applies/`: one folder per apply, numbered from 1.
    static func appliesFolder(_ data: DataFolder, _ run: RunID) -> URL {
        data.runFolder(run).appendingPathComponent("applies", isDirectory: true)
    }

    /// `runs/<id>/checkpoints/1/` (H2).
    static func checkpointPath(_ data: DataFolder, _ run: RunID) -> String {
        data.runFolder(run)
            .appendingPathComponent(CheckpointFolders.checkpointsName, isDirectory: true)
            .appendingPathComponent(CheckpointFolders.name, isDirectory: true).path
    }

    /// The next free apply folder: one above the highest number in `applies/`.
    static func nextApplyFolder(_ data: DataFolder, _ run: RunID) -> URL {
        let folder = appliesFolder(data, run)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let next = (names.compactMap { Int($0) }.max() ?? 0) + 1
        return folder.appendingPathComponent(String(next), isDirectory: true)
    }

    /// The run's interrupted applies, oldest first, without those in progress.
    func interruptedApplies(_ run: RunID) -> [InterruptedFolder] {
        ApplyEngine.interruptedApplies(in: Self.appliesFolder(data, run)).compactMap { folder in
            guard !activeFolders.contains(folder.path),
                case .interrupted(let contents)? = try? JournalReader.read(folder: folder)
            else { return nil }
            return InterruptedFolder(
                folder: folder, applyId: contents.begin.applyId,
                changeSetId: contents.begin.changeSetId)
        }
    }

    /// The folder of the complete apply `applyId` of `run`, or nil.
    func completeApplyFolder(_ run: RunID, applyId: String) -> URL? {
        let folder = Self.appliesFolder(data, run)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where Int(name) != nil {
            let candidate = folder.appendingPathComponent(name, isDirectory: true)
            if case .complete(let contents)? = try? JournalReader.read(folder: candidate),
                contents.begin.applyId == applyId
            {
                return candidate
            }
        }
        return nil
    }

    // MARK: Root claims

    /// The key of a project root for the claim: its device and inode, or the run when the
    /// project has none recorded.
    static func rootKey(_ project: Project?, run: RunID) -> String {
        if let identity = project.flatMap(projectIdentity) {
            return "root:\(identity.device):\(identity.inode)"
        }
        return "run:\(run.rawValue)"
    }

    /// Claims `key` for one write. Synchronous on the actor, so two requests can never both
    /// pass it.
    func claim(_ key: String) throws(AviaryError) {
        guard busyRoots.insert(key).inserted else {
            throw AviaryError(
                .invalidState,
                message: "Another apply, Undo, discard, delete or clean-up on this project is "
                    + "in progress. Wait for it to finish, then try again.")
        }
    }

    /// Claims `key` for an apply, Undo, resume or discard. A clean-up that holds the key is
    /// waited for, so a person's write right after an apply is not refused because the apply's
    /// clean-up began; any other holder still refuses it.
    func claimAfterCleanup(_ key: String) async throws(AviaryError) {
        while cleaningKeys.contains(key) {
            await withCheckedContinuation { cleanupWaiters[key, default: []].append($0) }
        }
        try claim(key)
    }

    /// Ends a clean-up's hold on `key`: wakes the writes that wait for it, then frees the key.
    func releaseCleanup(_ key: String) {
        cleaningKeys.remove(key)
        for waiter in cleanupWaiters.removeValue(forKey: key) ?? [] { waiter.resume() }
        release(key)
    }

    /// Frees `key`, then tries the queued clean-ups again (ruling E91), one retry after the
    /// other.
    func release(_ key: String) {
        busyRoots.remove(key)
        // Review M2: a stopping service starts no retry.
        guard !cleanupPending.isEmpty, !isStopping else { return }
        let previous = cleanupTask
        cleanupTask = Task {
            await previous?.value
            await self.retryCleanups()
        }
    }

    static func projectIdentity(_ project: Project) -> FolderIdentity? {
        guard let device = project.volumeId.flatMap(UInt64.init),
            let inode = project.fileId.flatMap(UInt64.init)
        else { return nil }
        return FolderIdentity(device: device, inode: inode)
    }

    // MARK: Replies

    static func summary(
        _ set: ChangeSet, total: Int, interrupted: [InterruptedFolder], latest: Apply?
    ) -> ChangeSetSummary {
        // The rows carry the first-seen times; the summary does not (review M2).
        var set = set
        set.stats?.firstSeen = nil
        return ChangeSetSummary(
            changeSet: set, total: total,
            warning: set.incomplete ? ChangeSetWarning.incomplete : nil,
            interrupted: interrupted.filter { $0.changeSetId == set.id }.map {
                InterruptedApply(applyId: $0.applyId)
            },
            undoableApplyId: latest.flatMap { $0.changesetId == set.id ? $0.id : nil })
    }

    static func reply(_ path: String, _ diff: FileDiff) -> FileDiffReply {
        FileDiffReply(
            path: path,
            hunks: diff.hunks.map { hunk in
                DiffHunk(
                    baseStart: hunk.baseStart, baseLines: hunk.baseLines,
                    headStart: hunk.headStart, headLines: hunk.headLines,
                    lines: hunk.lines.map { DiffLine(op: op($0.op), text: $0.text) })
            },
            binary: diff.binary, truncated: diff.truncated, reason: diff.reason,
            baseHash: diff.baseHash, headHash: diff.headHash, baseSize: diff.baseSize,
            headSize: diff.headSize)
    }

    static func op(_ op: FileDiff.Op) -> DiffLineOp {
        switch op {
        case .context: .context
        case .removed: .removed
        case .added: .added
        }
    }

    static func result(_ report: ApplyReport, changeSet: ChangeSetSummary?) -> ApplyResult {
        let status: ApplyResultStatus
        var error: AviaryError?
        switch report.status {
        case .applied: status = .applied
        case .rolledBack(let reason):
            status = .rolledBack
            error = reason
        case .undone: status = .undone
        }
        return ApplyResult(
            applyId: report.applyId, status: status, error: error,
            rows: report.rows.map(row),
            kept: report.kept.map { KeptFile(path: $0.path, reason: $0.reason) },
            undoPending: report.undoPending, changeSet: changeSet)
    }

    static func row(_ report: ApplyRowReport) -> ApplyRowResult {
        var reason: String?
        let outcome: ApplyRowOutcome
        switch report.outcome {
        case .write: outcome = .applied
        case .markApplied: outcome = .alreadyEqual
        case .skipped: outcome = .skipped
        case .unresolved: outcome = .conflict
        case .keepBothNotOffered:
            outcome = .conflict
            reason = "Keep both needs both versions; choose Keep mine or Take the agent's."
        case .keepBothNoFreeName:
            outcome = .failed
            reason = "Keep both found no free name for the agent's version."
        case .refused:
            outcome = .refused
            if case .notAppliable(let refusal) = report.verdict {
                reason = String(describing: refusal)
            }
        }
        return ApplyRowResult(
            path: report.path, oldPath: report.oldPath, keptBothPath: report.keptBothPath,
            outcome: outcome, decision: report.decision, reason: reason)
    }
}
