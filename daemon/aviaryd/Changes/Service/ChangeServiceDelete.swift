import AviaryKit
import AviaryStorage
import Foundation

extension ChangeService {
    /// Deletes an ended run with all of its data. Refused with `invalidState` while
    /// the run is not over, while an apply, Undo or discard holds the project root, while an
    /// apply of it is interrupted (Finish or Undo it first), and `notFound` for an unknown run.
    /// The project folder is not touched. A request without an administrator's authorisation
    /// that holds `DeleteRunRequest.adminRight` is refused first and changes nothing.
    ///
    /// The delete claims the same project root as apply, Undo, resume and discard
    /// and marks the run as deleted before its first wait, so none of them can write into the
    /// project while its run's journal and saved copies go.
    public func deleteRun(_ request: DeleteRunRequest) async throws(AviaryError) -> DeleteRunReply {
        // The administrator's authorisation is checked before anything is read.
        try await refuseUnauthorised(request)
        guard let run = RunID(rawValue: request.runId) else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        let project: Project?
        do {
            project = try await loadRun(run).1
        } catch  where error.code == .notFound {
            throw error
        } catch {
            // A run whose project row is gone still has its own claim key.
            project = nil
        }
        let key = Self.rootKey(project, run: run)
        // a clean-up that holds the root is waited for, not a reason to refuse. The
        // clean-up checks `refuseDeleting` again after its own claim, so it never runs on a
        // run this delete has taken.
        try await claimAfterCleanup(key)
        defer { release(key) }
        try refuseDeleting(run)
        try refuseCarryBuild(run)
        let folder = data.runFolder(run).path
        guard !activeFolders.contains(where: { $0.hasPrefix(folder + "/") }) else {
            throw AviaryError(
                .invalidState, message: "An apply of this run is in progress. Wait for it to end.")
        }
        try refuseInterrupted(run)
        // A live listing that began while the run ran would write its rows after the delete.
        guard !liveBusy.contains(run) else {
            throw AviaryError(
                .invalidState,
                message: "The run's live changes are being listed. Try again in a moment.")
        }
        deletingRuns.insert(run)
        if let hold = deleteHold {
            await Task.detached(executorPreference: DiskWork.executor) { hold() }.value
        }
        let remover = RunDelete(
            database: database, store: BlobStore(folder: data), data: data, longWrite: longWrite,
            removeLater: removeLater)
        do {
            try await remover.delete(run, authorisedBy: DeleteRunRequest.adminRight)
        } catch {
            // The mark stays only when the rows are gone, so a refused delete leaves the run
            // usable and a delete that failed after its commit still blocks every write.
            let stillThere = (try? await db { try $0.run(id: run) != nil }) ?? true
            if stillThere { deletingRuns.remove(run) }
            if let known = error as? AviaryError { throw known }
            throw AviaryError(.internal, message: "The run could not be deleted: \(error)")
        }
        return DeleteRunReply(runId: run.rawValue)
    }

    /// Refuses a write to a run that a delete holds or has deleted. Call it after
    /// `claim`, so a write that read the run before the delete is still refused.
    func refuseDeleting(_ run: RunID) throws(AviaryError) {
        guard !deletingRuns.contains(run) else {
            throw AviaryError(
                .invalidState, message: "This run is being deleted or was deleted.")
        }
    }
}
