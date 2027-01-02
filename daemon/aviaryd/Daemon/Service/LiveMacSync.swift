import AviaryChanges
import AviaryKit
import AviaryRuns
import Foundation

/// `takeMacVersion` on the run's live Mac sync. The run must be
/// Running and watched with the sync on; the path must be one the run's newest notice lists in
/// `conflicts`, and inside the run's project folder. Then the writer runs with `force` for that
/// one path, alone through the run's sync gate. No message quotes the path.
struct LiveMacSync: MacSyncServing {
    /// True when the run is Running and active.
    let isRunning: @Sendable (RunID) async -> Bool
    let watchers: LiveMacCopyWatchers

    func takeMacVersion(run: RunID, path: String) async throws(AviaryError) {
        guard await isRunning(run) else {
            throw AviaryError(
                .invalidState,
                message: "The run \(run.rawValue) is not Running. The Mac's version can only be "
                    + "taken while it runs.")
        }
        guard let watcher = watchers.watcher(run), let target = watcher.takeTarget() else {
            throw AviaryError(
                .invalidState, message: "The run \(run.rawValue) does not sync from the Mac.")
        }
        guard target.notice.conflicts.contains(path) else {
            throw AviaryError(
                .invalidState, message: "The file is not listed as changed on both sides.")
        }
        guard let relative = Self.relative(path, root: target.roots.mac) else {
            throw AviaryError(.invalidState, message: "The file is not in the run's project.")
        }
        let roots = target.roots
        let gate = watchers.gate
        let forbidden = watchers.forbidden
        let outcome = await Task.detached(executorPreference: DiskWork.executor) {
            () -> AviaryError? in
            do throws(AviaryError) {
                try MacSyncTake.take(
                    run: run, roots: roots, path: relative, gate: gate, forbidden: forbidden)
                return nil
            } catch {
                return error
            }
        }.value
        if let outcome { throw outcome }
        watcher.recheck(projectPath: relative)
    }

    /// `path` relative to `root`, or nil unless it lies strictly inside it. Both must already be
    /// in standard form (absolute, no `.`, `..` or empty part, no trailing `/`): a path that
    /// standardizing would change is refused rather than rewritten. Links are refused later,
    /// part by part, by the writer.
    static func relative(_ path: String, root: String) -> String? {
        guard isStandard(path), isStandard(root) else { return nil }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix), path.count > prefix.count else { return nil }
        let relative = String(path.dropFirst(prefix.count))
        guard (try? RelativePath(relative)) != nil else { return nil }
        return relative
    }

    private static func isStandard(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\u{0}") else { return false }
        guard path != "/" else { return true }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
            && URL(fileURLWithPath: path).standardized.path == path
    }
}
