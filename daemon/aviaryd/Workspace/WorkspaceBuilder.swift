import AviaryKit
import AviaryStorage
import Darwin
import Foundation

/// Builds the baseline and the workspace of a run, and moves the workspace when the VM stops
/// (spec 9.2, 9.3, amendment B13, rulings R10 and R11).
///
/// `build` walks the project into `runs/<run-id>/baseline/`, walks the baseline into
/// `runs/<run-id>/staging/` (which is never shared), deletes the excluded files, cleans `.git`,
/// and only then renames `staging` to `workspace` inside the share folder. A failure at any
/// step removes the baseline and the staging folder and leaves the share folder as it was.
public struct WorkspaceBuilder: Sendable {
    /// What a build did, for the run record and the banner.
    public struct Outcome: Sendable, Equatable {
        public let baseline: CloneWalk.Report
        public let workspace: CloneWalk.Report
        public let excluded: [ExcludedFile]
        public let git: GitCleanup.Result
        /// The tracked files that match an excluded pattern (amendment A5, plan ruling T7),
        /// read from the baseline copy's git index.
        public let trackedExcluded: TrackedExcludedResult
        /// The lines the banner shows about the workspace.
        public let banner: [String]
    }

    public let data: DataFolder
    public let walk: CloneWalk
    public let exclusions: Exclusions
    /// Called once the baseline copy is made and before its git index is read. Tests use it
    /// to change the live project at that moment; it is nil outside tests.
    var afterBaselineCopy: (@Sendable () -> Void)?

    /// - Parameters:
    ///   - vmLocalNames: The folder names that stay inside the VM (`run.filesystem.vmLocal`).
    ///   - exclude: `run.security.exclude`.
    public init(
        data: DataFolder, vmLocalNames: [String] = CloneWalk.defaultVMLocalNames,
        exclude: [String] = [], mode: CloneWalk.Mode = .automatic,
        maxEntries: Int = CloneWalk.defaultMaxEntries,
        maxCopyBytes: Int64 = CloneWalk.defaultMaxCopyBytes
    ) {
        self.data = data
        self.walk = CloneWalk(
            vmLocalNames: vmLocalNames, maxEntries: maxEntries, maxCopyBytes: maxCopyBytes,
            mode: mode)
        self.exclusions = Exclusions(extraPatterns: exclude)
    }

    /// Builds the workspace into `share`, the verified share folder of `vm`
    /// (`vms/<vm-id>/share/`), from `project`, the verified project root.
    public func build(
        project: ShareRoot, share: ShareRoot, run: RunID, vm: VMID
    ) throws -> Outcome {
        try build(project: project, share: share, run: run, vm: vm) { runFD in
            try buildInside(project: project, share: share, runFD: runFD)
        }
    }

    /// The checks, the run's `baseline` and `staging` folders, and `inside`, which fills them
    /// and publishes the workspace. A failure removes both folders.
    func build(
        project: ShareRoot, share: ShareRoot, run: RunID, vm: VMID,
        inside: (Int32) throws -> Outcome
    ) throws -> Outcome {
        guard project.kind == .project, share.kind == .workspace else {
            throw AviaryError(
                .invalidState, message: "The workspace needs a project root and a share folder.")
        }
        try project.verify()
        try share.verify()
        let expected = try data.shareFolder(vm).path
        guard ShareRoot.realPath(expected) == share.url.path else {
            throw AviaryError(
                .shareRefused,
                message: "\(share.url.path) is not the share folder of \(vm.rawValue).")
        }

        let runsFD = DirOps.openFolder(AT_FDCWD, data.runs.path)
        guard runsFD >= 0 else { throw DirOps.fail("Can't open", data.runs.path) }
        defer { Darwin.close(runsFD) }
        if mkdirat(runsFD, run.rawValue, 0o700) != 0 && errno != EEXIST {
            throw DirOps.fail("Can't make", data.runFolder(run).path)
        }
        let runFD = DirOps.openFolder(runsFD, run.rawValue)
        guard runFD >= 0 else { throw DirOps.fail("Can't open", data.runFolder(run).path) }
        defer { Darwin.close(runFD) }

        for name in ["baseline", "staging"] {
            guard mkdirat(runFD, name, 0o700) == 0 else {
                if errno == EEXIST {
                    throw AviaryError(
                        .conflict, message: "\(data.runFolder(run).path)/\(name) already exists.")
                }
                throw DirOps.fail("Can't make", name)
            }
        }
        do {
            return try inside(runFD)
        } catch {
            try? DirOps.removeTree(parent: runFD, name: "staging")
            try? DirOps.removeTree(parent: runFD, name: "baseline")
            throw error
        }
    }

    private func buildInside(project: ShareRoot, share: ShareRoot, runFD: Int32) throws -> Outcome {
        let baselineFD = DirOps.openFolder(runFD, "baseline")
        guard baselineFD >= 0 else { throw DirOps.fail("Can't open", "baseline") }
        defer { Darwin.close(baselineFD) }
        let stagingFD = DirOps.openFolder(runFD, "staging")
        guard stagingFD >= 0 else { throw DirOps.fail("Can't open", "staging") }
        defer { Darwin.close(stagingFD) }

        let baseline = try walk.run(from: project.descriptor, to: baselineFD)
        afterBaselineCopy?()
        // Plan rulings T7 and T10: the index is read from the baseline copy, by descriptor,
        // never from the live project, so a change to the project after the copy cannot alter
        // what is listed. The listing never throws: a fault gives "not listed" with its reason.
        let tracked = TrackedExcluded.list(root: baselineFD, exclusions: exclusions)
        let workspace = try walk.run(from: baselineFD, to: stagingFD)
        let excluded = try exclusions.apply(to: stagingFD)
        let git = try GitCleanup().run(on: stagingFD)

        try publish(runFD: runFD, share: share)
        return Outcome(
            baseline: baseline, workspace: workspace, excluded: excluded, git: git,
            trackedExcluded: tracked,
            banner: Self.banner(
                excluded: excluded, git: git, workspace: workspace, tracked: tracked))
    }

    /// The last steps: check the share again, then one rename. Nothing is in the share before
    /// this point, and `RENAME_EXCL` refuses to replace anything that is there.
    func publish(runFD: Int32, share: ShareRoot) throws {
        try share.verify()
        guard
            renameatx_np(runFD, "staging", share.descriptor, "workspace", UInt32(RENAME_EXCL)) == 0
        else {
            if errno == EEXIST {
                throw AviaryError(
                    .conflict, message: "\(share.url.path)/workspace already exists.")
            }
            throw DirOps.fail("Can't move the workspace into", share.url.path)
        }
    }

    static func banner(
        excluded: [ExcludedFile], git: GitCleanup.Result, workspace: CloneWalk.Report,
        tracked: TrackedExcludedResult? = nil
    ) -> [String] {
        var lines = ["dependency folders start empty each run"]
        if !excluded.isEmpty {
            lines.append("\(excluded.count) secret file(s) are not in the workspace")
        }
        if git.gitData == .removed {
            lines.append("no git data in the workspace (.git is a file)")
        }
        if workspace.skippedSpecial > 0 {
            lines.append("\(workspace.skippedSpecial) special file(s) were not copied")
        }
        // The warning holds only the printable form of each path (plan ruling T10).
        if let warning = tracked?.warning { lines.append(warning) }
        return lines
    }

    /// Plan ruling T6, amendment B9: checks that the daemon can read the project root at
    /// `path` before a workspace is made or a VM boots. Throws `shareRefused` (exit 69) with a
    /// sentence that names the folder and where to grant access. Reads only the first entries of
    /// the folder. `homeFolder` only chooses the sentence.
    public static func probeProjectFolder(
        _ path: String, homeFolder: String? = nil
    ) throws(AviaryError) {
        try probeProjectFolder(path, homeFolder: homeFolder, system: RealFolderSystem())
    }

    static func probeProjectFolder(
        _ path: String, homeFolder: String?, system: any FolderSystem
    ) throws(AviaryError) {
        do {
            try FolderAccess.probe(path, homeFolder: homeFolder, system: system)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "Can't read \(path): \(error).")
        }
    }

    /// Moves the workspace from the share folder to `runs/<run-id>/workspace/` after the VM
    /// has stopped. Refuses when the entry is not a real folder: a guest that wrote into the
    /// share could have replaced it with a link, and a link is never moved into the run folder.
    @discardableResult
    public func finish(run: RunID, vm: VMID) throws -> URL {
        let sharePath = try data.shareFolder(vm).path
        let shareFD = DirOps.openFolder(AT_FDCWD, sharePath)
        guard shareFD >= 0 else { throw DirOps.fail("Can't open", sharePath) }
        defer { Darwin.close(shareFD) }
        let runPath = data.runFolder(run).path
        let runFD = DirOps.openFolder(AT_FDCWD, runPath)
        guard runFD >= 0 else { throw DirOps.fail("Can't open", runPath) }
        defer { Darwin.close(runFD) }

        var st = stat()
        guard fstatat(shareFD, "workspace", &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw DirOps.fail("Can't find the workspace in", sharePath)
        }
        guard st.st_mode & S_IFMT == S_IFDIR else {
            throw AviaryError(
                .shareRefused,
                message: "\(sharePath)/workspace is not a folder any more, so it was not moved.")
        }
        guard renameatx_np(shareFD, "workspace", runFD, "workspace", UInt32(RENAME_EXCL)) == 0
        else {
            if errno == EEXIST {
                throw AviaryError(.conflict, message: "\(runPath)/workspace already exists.")
            }
            throw DirOps.fail("Can't move the workspace out of", sharePath)
        }
        return data.workspace(run)
    }
}
