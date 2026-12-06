import AviaryKit
import AviaryStorage
import Darwin
import Foundation

/// The project copy of an image session (premium plan, phase E, 1.10, step 1).
///
/// `WorkspaceBuilder` needs a run id and writes its baseline under `runs/<run-id>/`; a session
/// has neither. This copy keeps the same rules with the same parts: `CloneWalk` (no link is
/// followed, links are made again as links, VM-local folders and the size limits),
/// `Exclusions` (the secret files of `run.security.exclude` are deleted) and `GitCleanup`.
/// A session keeps no baseline: nothing of the copy is ever applied back to the project.
///
/// The copy is made in `images/.building/<build-id>/project-copy/` (never shared), cleaned there,
/// and only then renamed to `workspace` inside the share folder of the session VM, where the
/// guest binds it onto the project's path. The copy folder never stays in the build folder, so
/// it cannot reach the golden image's folder when the build folder is installed.
public struct SessionCopy: Sendable {
    /// The name of the copy folder inside the session's build folder.
    public static let folderName = "project-copy"

    public let data: DataFolder
    public let walk: CloneWalk
    public let exclusions: Exclusions

    public init(
        data: DataFolder, vmLocalNames: [String] = CloneWalk.defaultVMLocalNames,
        exclude: [String] = [], maxEntries: Int = CloneWalk.defaultMaxEntries,
        maxCopyBytes: Int64 = CloneWalk.defaultMaxCopyBytes
    ) {
        self.data = data
        self.walk = CloneWalk(
            vmLocalNames: vmLocalNames, maxEntries: maxEntries, maxCopyBytes: maxCopyBytes)
        self.exclusions = Exclusions(extraPatterns: exclude)
    }

    /// Copies `project`, the verified project root, into `share`, the verified share folder of
    /// `vm`, through the build folder of `session`. A failure at any step removes the copy
    /// folder and leaves the share as it was.
    @discardableResult
    public func build(
        project: ShareRoot, share: ShareRoot, session: BuildID, vm: VMID
    ) throws -> CloneWalk.Report {
        guard project.kind == .project, share.kind == .workspace else {
            throw AviaryError(
                .invalidState, message: "The session copy needs a project root and a share folder.")
        }
        try project.verify()
        try share.verify()
        let expected = try data.shareFolder(vm).path
        guard ShareRoot.realPath(expected) == share.url.path else {
            throw AviaryError(
                .shareRefused,
                message: "\(share.url.path) is not the share folder of \(vm.rawValue).")
        }
        let buildPath = data.buildFolder(session).path
        let buildFD = DirOps.openFolder(AT_FDCWD, buildPath)
        guard buildFD >= 0 else { throw DirOps.fail("Can't open", buildPath) }
        defer { Darwin.close(buildFD) }
        guard mkdirat(buildFD, Self.folderName, 0o700) == 0 else {
            if errno == EEXIST {
                throw AviaryError(.conflict, message: "\(buildPath)/\(Self.folderName) exists.")
            }
            throw DirOps.fail("Can't make", Self.folderName)
        }
        defer { try? DirOps.removeTree(parent: buildFD, name: Self.folderName) }
        let copyFD = DirOps.openFolder(buildFD, Self.folderName)
        guard copyFD >= 0 else { throw DirOps.fail("Can't open", Self.folderName) }
        defer { Darwin.close(copyFD) }

        let report = try walk.run(from: project.descriptor, to: copyFD)
        _ = try exclusions.apply(to: copyFD)
        _ = try GitCleanup().run(on: copyFD)

        // The last steps, as `WorkspaceBuilder`: check the share again, then one rename that
        // refuses to replace anything.
        try share.verify()
        guard
            renameatx_np(
                buildFD, Self.folderName, share.descriptor, "workspace", UInt32(RENAME_EXCL)) == 0
        else {
            if errno == EEXIST {
                throw AviaryError(.conflict, message: "\(share.url.path)/workspace already exists.")
            }
            throw DirOps.fail("Can't move the copy into", share.url.path)
        }
        return report
    }
}
