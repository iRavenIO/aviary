import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation
import GRDB

// The change set of a run that is still running. It can be applied
// at a turn end (`ChangeServiceLiveApply.swift`); the listing itself stays a read. It uses what the final change set
// uses: the baseline, av-diff and `ChangeSetBuilder`; only the head differs. It is a read: the
// diff reads the baseline and the VM's share folder inside the data folder, and writes rows
// to the database. It never touches the project folder, its `.git` or any other file of the
// project, and it makes no checkpoint clone.

extension ChangeService {
    /// Asks for the live change set of `run` after a turn. At most one refresh starts in
    /// `liveGap`; a request that comes sooner, or while one runs, is remembered and answered by
    /// one trailing refresh with the newest turn, so a burst of turn ends costs one diff. Returns the log line of a refresh that ran now, or nil.
    ///
    /// Never throws, and does nothing when: the run is not `running`, it has no VM, no diff
    /// helper is set up, or the run already has its final change set.
    @discardableResult
    public func refreshLive(run: RunID, turn: Int?) async -> String? {
        guard helper != nil else { return nil }
        let clock = ContinuousClock()
        // A listing waits for an apply of the live set to end, so it never
        // compares against a base that is being moved.
        if liveBusy.contains(run) || liveApplying.contains(run)
            || liveLastStart[run].map({ clock.now - $0 < liveGap }) == true
        {
            livePending[run] = .some(turn)
            scheduleTrailing(run)
            return nil
        }
        return await makeLive(run: run, turn: turn)
    }

    private func scheduleTrailing(_ run: RunID) {
        guard liveTrailing.insert(run).inserted else { return }
        let clock = ContinuousClock()
        let wait = max(
            liveGap - (liveLastStart[run].map { clock.now - $0 } ?? .zero), .milliseconds(10))
        Task { [wait] in
            try? await Task.sleep(for: wait)
            await self.runTrailing(run)
        }
    }

    private func runTrailing(_ run: RunID) async {
        liveTrailing.remove(run)
        guard let pending = livePending.removeValue(forKey: run) else { return }
        if let line = await refreshLive(run: run, turn: pending) { liveLog?(line) }
    }

    /// `share/workspace` of `vm` when it is a real folder. A link is refused, as the final
    /// clone refuses it: the guest can write the share folder.
    static func liveHead(_ data: DataFolder, _ vm: VMID) -> String? {
        guard let path = try? data.shareWorkspace(vm).path else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return path
    }

    private func makeLive(run: RunID, turn: Int?) async -> String? {
        guard let helper else { return nil }
        liveBusy.insert(run)
        liveLastStart[run] = ContinuousClock.now
        defer { liveBusy.remove(run) }
        let data = data
        let row: Run?
        do {
            row = try await database.read { db in try db.run(id: run) }
        } catch {
            return "Run \(run.rawValue): the live changes could not be read: \(error)"
        }
        // A Direct mount run has no change set, so nothing lists or diffs its
        // project as one.
        if row?.filesystemMode == .direct {
            livePending[run] = nil
            liveLastStart[run] = nil
            liveTurns[run] = nil
            return "Run \(run.rawValue): \(Self.directNoReviewMessage)"
        }
        guard let row, row.state == .running, let vm = row.vmId,
            let head = Self.liveHead(data, vm)
        else {
            // Not running any more, or no workspace: forget what waited for this run.
            if row?.state != .running {
                livePending[run] = nil
                liveLastStart[run] = nil
                liveTurns[run] = nil
            }
            return nil
        }
        let settings = CheckpointRunSettings(effectiveConfig: row.effectiveConfig)
        let builder = ChangeSetBuilder(
            exclusions: Exclusions(extraPatterns: settings.exclude),
            protected: ProtectedPaths(extra: settings.protected), vmLocal: settings.vmLocal)
        let id = "live-" + run.rawValue
        let now = clock()
        do {
            let output = try await helper.tree(
                base: data.baseline(run).path, head: head, start: builder.startMessage())
            let rows = builder.changes(from: output, changesetId: id)
            let stored = try await database.write { db in
                try db.replaceLiveChangeSet(runId: run, id: id, rows: rows, turn: turn, at: now)
            }
            // The turn of the newest listing; an apply must name it.
            liveTurns[run] = stored != nil ? turn : nil
            return nil
        } catch let failure as DiffFailure {
            return "Run \(run.rawValue): the live changes could not be listed: \(failure.message)"
        } catch {
            // The live set's event is in the failed transaction, so it is reported.
            eventLoss?.eventNotWritten(run: run, kind: "checkpoint", error: error)
            return "Run \(run.rawValue): the live changes could not be stored: \(error)"
        }
    }

    /// Why the live set cannot be discarded. It is applied at a turn end, but
    /// only the final set can be discarded.
    static func liveRefusal() -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The run is still running. Its changes can be discarded when it has ended.")
    }
}
