import AviaryKit
import Darwin
import Foundation

/// The three folders of a run that a take writes between, with the identity each had when the
/// run's watcher opened it, so a folder swapped since is refused.
public struct MacSyncRoots: Sendable, Equatable {
    /// The Mac's project folder, absolute, as the notice's `conflicts` names it.
    public var mac: String
    public var macIdentity: FolderIdentity
    public var baseline: String
    public var baselineIdentity: FolderIdentity
    public var workspace: String
    public var workspaceIdentity: FolderIdentity

    public init(
        mac: String, macIdentity: FolderIdentity, baseline: String,
        baselineIdentity: FolderIdentity, workspace: String, workspaceIdentity: FolderIdentity
    ) {
        self.mac = mac
        self.macIdentity = macIdentity
        self.baseline = baseline
        self.baselineIdentity = baselineIdentity
        self.workspace = workspace
        self.workspaceIdentity = workspaceIdentity
    }
}

/// Takes the Mac's version of one file changed on both sides (next version plan, E6): the
/// workspace and the baseline both take the Mac's state, whatever the workspace holds.
///
/// The write is the writer's `bringIn` with `force`, so only the check that the workspace
/// still equals the baseline is skipped: every part is opened with `O_NOFOLLOW` through
/// `ProjectRoot`, a link, a special file, a `.git` part or a forbidden folder is refused, and a
/// file over 64 MiB is refused. It runs alone through the run's `MacSyncGate`: never during an
/// apply, an Undo or a Finish, and never beside a sync write of the watcher.
public enum MacSyncTake {
    /// Writes `path`, relative to the project folder. Blocks, so call it off an actor. No
    /// message quotes the path.
    public static func take(
        run: RunID, roots: MacSyncRoots, path: String, gate: MacSyncGate?,
        forbidden: [FolderIdentity]
    ) throws(AviaryError) {
        let writer: MacSyncWriter
        do {
            writer = MacSyncWriter(
                mac: try ProjectRoot(
                    path: roots.mac, expected: roots.macIdentity, forbidden: forbidden),
                base: try ProjectRoot(
                    path: roots.baseline, expected: roots.baselineIdentity, forbidden: forbidden),
                work: try ProjectRoot(
                    path: roots.workspace, expected: roots.workspaceIdentity,
                    forbidden: forbidden))
        } catch {
            throw AviaryError(
                .invalidState,
                message: "The run's folders can't be opened to take the Mac's version.")
        }
        let result: MacSyncWriteResult?
        do {
            if let gate {
                result = try gate.take(run) { try writer.bringIn(path, force: true) }
            } else {
                result = try writer.bringIn(path, force: true)
            }
        } catch {
            throw refusal(error)
        }
        switch result {
        case .written?:
            return
        case .conflict?:
            throw AviaryError(
                .invalidState, message: "The file changed meanwhile. Nothing was written.")
        case nil:
            throw AviaryError(
                .invalidState,
                message: "Changes are being applied to the Mac. Try again when that ends.")
        }
    }

    /// The error for a refusal of the writer, without the path.
    private static func refusal(_ error: any Error) -> AviaryError {
        let reason: String
        switch error {
        case MacSyncWriteError.macAbsent:
            return AviaryError(
                .invalidState,
                message: "The file no longer exists on the Mac, so the agent's version stays. "
                    + "Nothing was written.")
        case MacSyncWriteError.notAConflict:
            return AviaryError(
                .invalidState,
                message: "The file is no longer changed on both sides. Nothing was written.")
        case MacSyncWriteError.tooLarge:
            reason = "the Mac's file is larger than 64 MiB"
        case SafeFSError.symlink, SafeFSError.notAFolder:
            reason = "a part of its path is a link or not a folder"
        case SafeFSError.gitFolder:
            reason = "it is inside a .git folder"
        case SafeFSError.forbidden:
            reason = "it is inside a folder Aviary never writes"
        case SafeFSError.notRegular:
            reason = "it is not a regular file on every side"
        case SafeFSError.invalidPath:
            reason = "the path is not valid"
        default:
            reason = "the file could not be written"
        }
        return AviaryError(.invalidState, message: "The Mac's version can't be taken: \(reason).")
    }
}
