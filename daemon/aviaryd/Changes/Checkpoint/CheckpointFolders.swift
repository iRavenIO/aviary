import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation

/// The folders of the final checkpoint: `runs/<run-id>/checkpoints/1/` (plan ruling H2). The
/// clone is made in `1.partial` and renamed to `1` when it is whole, so a folder named `1` is
/// always a whole clone and a `1.partial` found later is a clone a crash cut short.
struct CheckpointFolders: Sendable {
    /// H2: one checkpoint per run.
    static let number = 1
    static let name = "1"
    static let partialName = "1.partial"
    static let checkpointsName = "checkpoints"

    let data: DataFolder
    let cloneMode: CloneWalk.Mode

    func checkpoints(_ run: RunID) -> URL {
        data.runFolder(run).appendingPathComponent(Self.checkpointsName, isDirectory: true)
    }

    func folder(_ run: RunID) -> URL {
        checkpoints(run).appendingPathComponent(Self.name, isDirectory: true)
    }

    func partial(_ run: RunID) -> URL {
        checkpoints(run).appendingPathComponent(Self.partialName, isDirectory: true)
    }

    /// True when `checkpoints/1` is a real folder (not a link).
    func hasWholeClone(_ run: RunID) -> Bool {
        Self.isRealFolder(folder(run))
    }

    /// Removes a clone a crash cut short. A folder that is gone is fine.
    func removePartial(_ run: RunID) throws {
        let url = partial(run)
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// Clones the workspace `name` inside the folder `parent` into `checkpoints/1`. The parent
    /// is the VM's share or the run folder; the workspace in it is untrusted, so it is opened
    /// without following a link and must be a folder (MC-8). Returns the clone's report.
    func clone(
        run: RunID, parent: URL, name: String, vmLocal: [String]
    ) throws -> CloneWalk.Report {
        let parentFD = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentFD >= 0 else { throw Self.failure("open", parent.path) }
        defer { close(parentFD) }
        let sourceFD = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceFD >= 0 else {
            throw Self.failure("open the workspace in", parent.path)
        }
        defer { close(sourceFD) }

        let runFD = open(
            data.runFolder(run).path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard runFD >= 0 else { throw Self.failure("open", data.runFolder(run).path) }
        defer { close(runFD) }
        if mkdirat(runFD, Self.checkpointsName, 0o700) != 0, errno != EEXIST {
            throw Self.failure("create", checkpoints(run).path)
        }
        let checkpointsFD = openat(
            runFD, Self.checkpointsName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard checkpointsFD >= 0 else { throw Self.failure("open", checkpoints(run).path) }
        defer { close(checkpointsFD) }

        try removePartial(run)
        guard mkdirat(checkpointsFD, Self.partialName, 0o700) == 0 else {
            throw Self.failure("create", partial(run).path)
        }
        let destinationFD = openat(
            checkpointsFD, Self.partialName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard destinationFD >= 0 else { throw Self.failure("open", partial(run).path) }
        let report: CloneWalk.Report
        do {
            defer { close(destinationFD) }
            // The VM-local folders live on the VM's disk (spec 9.4) and av-diff skips them, so
            // the clone leaves them out as the baseline does.
            report = try CloneWalk(vmLocalNames: vmLocal, mode: cloneMode).run(
                from: sourceFD, to: destinationFD)
        } catch {
            try? removePartial(run)
            throw error
        }
        guard
            renameatx_np(
                checkpointsFD, Self.partialName, checkpointsFD, Self.name, UInt32(RENAME_EXCL))
                == 0
        else {
            let failure = Self.failure("rename", partial(run).path)
            try? removePartial(run)
            throw failure
        }
        return report
    }

    static func isRealFolder(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    static func failure(_ action: String, _ path: String, code: Int32 = errno) -> AviaryError {
        AviaryError(
            .internal,
            message: "Could not \(action) \(path): \(String(cString: strerror(code))).")
    }
}
