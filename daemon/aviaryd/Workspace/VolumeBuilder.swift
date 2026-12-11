import AviaryKit
import AviaryStorage
import Darwin
import Foundation

/// The further folders of a run, `run.filesystem.volumes` (ruling L5 of M5 wave 12).
///
/// Each folder is checked as the project folder is (A8 by device and inode, the scan limit),
/// against the guest's refused mount roots, and against the project folder and the other
/// further folders. Then each is cloned with the workspace's walk into
/// `runs/<run-id>/volumes-staging/<n>`, `.git` and the exclusions are deleted, and the staging
/// folder is renamed into the share as `volumes` in one step. The guest binds `volumes/<n>`
/// read-only onto the Mac's path. There is no baseline and no change tracking.
///
/// The rule for paths and links (recorded in `.build/w12-guest1-notes.md`):
/// - The path must be absolute and clean (no `.`, `..`, empty part or trailing `/`); it is the
///   mount path in the guest, exactly as given.
/// - The folder itself may not be a link (`ShareRoot.open` opens it with `O_NOFOLLOW`).
/// - The resolved real path must equal the given path, or be `/private` followed by it (the
///   system links `/tmp`, `/var`, `/etc`). Any other link on the way is refused, so the guest
///   path names the folder that was copied.
/// - Overlap is refused both by text (whole components, against the project's mount path and
///   the other further folders) and by identity: the device and inode of each folder are
///   looked for among the ancestors of the other, found through `..` on descriptors. A chain
///   of ancestors that can't be read up to `/` refuses the folder (review L4).
/// - A folder that is, lies inside or holds one of `credentialFolders` of the home folder is
///   refused, by identity where it exists and by cleaned path always (review L2).
/// - The copies of the project and all further folders share one copy limit, and before each
///   folder is copied the disk of the run's folder must keep `minimumFreeBytes` free after
///   the copy (review M2, ADR 0007).
public struct VolumeBuilder: Sendable {
    /// Folders of the home folder that hold sign-in data. `~/.netrc` is a file: a folder can't
    /// be it or lie inside it, and the only folders that hold it (the home and above) are
    /// refused by A8 already, so it is not in this list.
    public static let credentialFolders = [
        ".ssh", ".aws", ".gnupg", ".kube", ".config/gcloud", ".docker", ".claude",
    ]
    /// The free space ADR 0007 keeps for a run: 5 GiB, as `FreeSpace.runMinimumBytes`.
    public static let defaultMinimumFreeBytes: UInt64 = 5 << 30

    /// The staging folder in `runs/<run-id>/`, never shared.
    static let stagingName = "volumes-staging"

    public let data: DataFolder
    public let forbidden: ForbiddenFolders
    public let walk: CloneWalk
    public let exclusions: Exclusions
    public let scanLimit: Int
    /// The guest user's home, which no mount path may overlap.
    public let guestHome: String
    /// The copy limit shared by the project and all further folders.
    public let maxCopyBytes: Int64
    /// The free space kept on the disk of the run's folder (ADR 0007).
    public let minimumFreeBytes: UInt64
    /// The free bytes of the disk that holds the open folder, or nil when they can't be read.
    public let freeBytes: @Sendable (Int32) -> UInt64?
    /// Tests only: called in `build` after the folders are opened and before any is copied.
    var afterOpen: (@Sendable () throws -> Void)?

    /// - Parameter exclude: `run.security.exclude`. `.git` is always added.
    public init(
        data: DataFolder, forbidden: ForbiddenFolders, exclude: [String] = [],
        mode: CloneWalk.Mode = .automatic, maxEntries: Int = CloneWalk.defaultMaxEntries,
        maxCopyBytes: Int64 = CloneWalk.defaultMaxCopyBytes,
        scanLimit: Int = ShareRoot.defaultScanLimit, guestHome: String = "/home/agent",
        minimumFreeBytes: UInt64 = VolumeBuilder.defaultMinimumFreeBytes,
        freeBytes: @escaping @Sendable (Int32) -> UInt64? = VolumeBuilder.freeBytes(of:)
    ) {
        self.data = data
        self.forbidden = forbidden
        // A further folder is read-only in the VM, so no VM-local folder is bound into it.
        // `.git` is left out by the walk (review L5), so its history is neither copied nor
        // counted; a `.git` file and the exclusions are deleted after the walk. The walk has
        // no copy limit of its own: `build` checks the shared one before the first copy.
        self.walk = CloneWalk(
            vmLocalNames: [".git"], maxEntries: maxEntries, maxCopyBytes: .max, mode: mode)
        self.exclusions = Exclusions(extraPatterns: exclude + [".git"])
        self.scanLimit = scanLimit
        self.guestHome = guestHome
        self.maxCopyBytes = maxCopyBytes
        self.minimumFreeBytes = minimumFreeBytes
        self.freeBytes = freeBytes
    }

    /// The free bytes of the disk that holds `fd`, by `fstatfs`, or nil.
    public static func freeBytes(of fd: Int32) -> UInt64? {
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else { return nil }
        return UInt64(info.f_bavail) * UInt64(info.f_bsize)
    }

    /// The ancestors of the open folder `fd` up to `/`, the folder first. Refuses when no
    /// descriptor or stat can be had, or the chain does not reach `/` (review L4).
    static func checkedChain(_ fd: Int32, path: String) throws -> [FileIdentity] {
        let copy = dup(fd)
        guard copy >= 0 else { throw refused(path, "it can't be checked (no descriptor)") }
        return try checked(FileIdentity.chain(ofDescriptor: copy), path: path)
    }

    /// `chain` when it is not empty and ends at `/`, else a refusal naming `path`.
    static func checked(
        _ chain: [FileIdentity], path: String,
        slash: FileIdentity? = FileIdentity.chain(ofPath: "/")?.first
    ) throws -> [FileIdentity] {
        guard let slash, let last = chain.last, last == slash else {
            throw refused(path, "its place on the disk can't be checked up to the root folder")
        }
        return chain
    }

    /// Refuses `path` (open as `fd`, with `chain`) when it is, lies inside or holds a folder of
    /// sign-in data of the home folder.
    func checkCredentials(_ path: String, identity: FileIdentity, chain: [FileIdentity]) throws {
        let home = forbidden.homeFolder
        for name in Self.credentialFolders {
            let folder = home + "/" + name
            let why = "it holds sign-in data (~/\(name)) and is not shared with a VM"
            if ConfigureRun.overlaps(path, folder) { throw Self.refused(path, why) }
            var st = stat()
            guard stat(folder, &st) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { continue }
                throw Self.refused(path, "it can't be checked against ~/\(name)")
            }
            let credential = FileIdentity(st)
            if identity == credential || chain.contains(credential) {
                throw Self.refused(path, why)
            }
            // Holds it: the folder is among the credential folder's ancestors.
            let parent = (folder as NSString).deletingLastPathComponent
            let above = FileIdentity.chain(ofPath: parent)
            guard let above else {
                throw Self.refused(path, "it can't be checked against ~/\(name)")
            }
            if above.contains(identity) { throw Self.refused(path, why) }
        }
    }

    /// The refusal of one further folder: the folder and the reason, in plain words.
    static func refused(_ path: String, _ why: String) -> AviaryError {
        AviaryError(
            .shareRefused,
            message: "The further folder \(path) (run.filesystem.volumes) can't be shared: \(why).")
    }

    /// Opens and checks every folder of `paths`, in order. Nothing is written. The caller
    /// closes the roots it gets.
    ///
    /// - Parameters:
    ///   - project: the verified project root.
    ///   - projectMountPath: the workspace's mount path in the guest.
    public func open(
        _ paths: [String], project: ShareRoot, projectMountPath: String
    ) throws -> [ShareRoot] {
        guard paths.count <= ConfigureRun.maxVolumes else {
            throw AviaryError(
                .shareRefused,
                message:
                    "run.filesystem.volumes names \(paths.count) folders; at most \(ConfigureRun.maxVolumes) are allowed."
            )
        }
        var roots: [ShareRoot] = []
        do {
            let projectChain = try Self.checkedChain(project.descriptor, path: project.url.path)
            let projectIdentity = FileIdentity(device: project.device, inode: project.inode)
            var chains: [[FileIdentity]] = []
            for (index, path) in paths.enumerated() {
                try Self.checkText(
                    path, projectMountPath: projectMountPath, earlier: Array(paths[..<index]),
                    home: guestHome)
                let root: ShareRoot
                do {
                    root = try ShareRoot.open(
                        path: path, forbidden: forbidden, kind: .project, scanLimit: scanLimit)
                } catch let error as AviaryError {
                    throw Self.refused(path, Self.reason(of: error, path: path))
                }
                roots.append(root)
                let resolved = root.url.path
                guard resolved == path || resolved == "/private" + path else {
                    throw Self.refused(
                        path,
                        "it is reached through a symbolic link (it resolves to \(resolved)); "
                            + "give the folder's own path")
                }
                let identity = FileIdentity(device: root.device, inode: root.inode)
                let chain = try Self.checkedChain(root.descriptor, path: path)
                try checkCredentials(path, identity: identity, chain: chain)
                if identity == projectIdentity {
                    throw Self.refused(path, "it is the project folder")
                }
                if chain.contains(projectIdentity) {
                    throw Self.refused(path, "it lies inside the project folder")
                }
                if projectChain.contains(identity) {
                    throw Self.refused(path, "it holds the project folder")
                }
                for (other, otherChain) in zip(roots.dropLast(), chains) {
                    let otherIdentity = FileIdentity(device: other.device, inode: other.inode)
                    if chain.contains(otherIdentity) || otherChain.contains(identity) {
                        throw Self.refused(path, "it overlaps the further folder \(other.url.path)")
                    }
                }
                chains.append(chain)
            }
        } catch {
            for root in roots { root.close() }
            throw error
        }
        return roots
    }

    /// The checks by text, before the folder is opened.
    static func checkText(
        _ path: String, projectMountPath: String, earlier: [String], home: String
    ) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), path != "/", !path.hasSuffix("/"),
            parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
            path.utf8.count <= GuestLimits.pathBytes,
            !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            throw refused(path, "it is not a clean absolute path")
        }
        if let why = ConfigureRun.mountPathRefusal(path, home: home) {
            throw refused(path, "its path in the VM \(why)")
        }
        if path == projectMountPath { throw refused(path, "it is the project folder") }
        if ConfigureRun.overlaps(path, projectMountPath) {
            let inside = path.hasPrefix(projectMountPath + "/")
            throw refused(
                path, inside ? "it lies inside the project folder" : "it holds the project folder")
        }
        for other in earlier where ConfigureRun.overlaps(path, other) {
            throw refused(path, "it overlaps the further folder \(other)")
        }
    }

    /// Refuses `path` when the disk of the run's folder would keep less than
    /// `minimumFreeBytes` free after `adding` more bytes (ADR 0007).
    func checkFree(_ path: String, runFD: Int32, adding: Int64) throws {
        guard let free = freeBytes(runFD) else {
            throw Self.refused(
                path, "the free space of the disk of Aviary's data folder can't be read")
        }
        let needed = minimumFreeBytes &+ UInt64(max(0, adding))
        guard free >= needed else {
            throw AviaryError(
                .capacity,
                message: "The further folder \(path) (run.filesystem.volumes) can't be shared: "
                    + "it needs \(Self.size(Int64(clamping: needed))) free on the disk of "
                    + "Aviary's data folder, and only \(Self.size(Int64(clamping: free))) is free.")
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// The part of a `ShareRoot` refusal after the path, so the message names the folder once.
    static func reason(of error: AviaryError, path: String) -> String {
        var text = error.message
        if text.hasPrefix(path + " ") { text.removeFirst(path.count + 1) }
        if let cut = text.range(of: ", which a VM can't share") {
            text = String(text[..<cut.lowerBound])
        }
        while text.hasSuffix(".") { text.removeLast() }
        return "it " + text
    }

    /// Where one further folder lives: the Mac's folder and the run's copy of it in the share.
    /// The copy is the baseline of the folder and also the folder the VM sees, read-only, so a
    /// refresh of it needs no second side (next version plan, E5).
    public struct Placement: Sendable, Equatable {
        public let mac: String
        public let copy: URL
    }

    /// The Mac root and the copy root of each volume, in order. `share` is the share folder
    /// (`vms/<vm-id>/share`); the copy of a volume is its `subpath` below it.
    public static func placements(of volumes: [RunVolume], share: URL) -> [Placement] {
        volumes.map {
            Placement(
                mac: $0.mountPath, copy: share.appendingPathComponent($0.subpath, isDirectory: true)
            )
        }
    }

    /// Checks and clones every folder of `paths` into `share` as `volumes/<n>`. Returns the
    /// entries of the run message. With no folder it does nothing. On a failure nothing of it
    /// is left in the run's folder or the share.
    public func build(
        _ paths: [String], project: ShareRoot, projectMountPath: String, share: ShareRoot,
        run: RunID, copiedBytes: Int64 = 0
    ) throws -> [RunVolume] {
        guard !paths.isEmpty else { return [] }
        guard share.kind == .workspace else {
            throw AviaryError(.invalidState, message: "The further folders need a share folder.")
        }
        let roots = try open(paths, project: project, projectMountPath: projectMountPath)
        defer { for root in roots { root.close() } }
        try afterOpen?()

        let runsFD = DirOps.openFolder(AT_FDCWD, data.runs.path)
        guard runsFD >= 0 else { throw DirOps.fail("Can't open", data.runs.path) }
        defer { Darwin.close(runsFD) }
        if mkdirat(runsFD, run.rawValue, 0o700) != 0 && errno != EEXIST {
            throw DirOps.fail("Can't make", data.runFolder(run).path)
        }
        let runFD = DirOps.openFolder(runsFD, run.rawValue)
        guard runFD >= 0 else { throw DirOps.fail("Can't open", data.runFolder(run).path) }
        defer { Darwin.close(runFD) }
        guard mkdirat(runFD, Self.stagingName, 0o700) == 0 else {
            if errno == EEXIST {
                throw AviaryError(
                    .conflict,
                    message: "\(data.runFolder(run).path)/\(Self.stagingName) already exists.")
            }
            throw DirOps.fail("Can't make", Self.stagingName)
        }
        do {
            try buildInside(
                roots: roots, share: share, runFD: runFD, copiedBytes: max(0, copiedBytes))
        } catch {
            try? DirOps.removeTree(parent: runFD, name: Self.stagingName)
            throw error
        }
        return paths.indices.map {
            RunVolume(subpath: ConfigureRun.volumeSubpath($0), mountPath: paths[$0])
        }
    }

    private func buildInside(
        roots: [ShareRoot], share: ShareRoot, runFD: Int32, copiedBytes: Int64
    ) throws {
        var used = copiedBytes
        let stagingFD = DirOps.openFolder(runFD, Self.stagingName)
        guard stagingFD >= 0 else { throw DirOps.fail("Can't open", Self.stagingName) }
        defer { Darwin.close(stagingFD) }
        for (index, root) in roots.enumerated() {
            let name = String(index + 1)
            guard mkdirat(stagingFD, name, 0o700) == 0 else {
                throw DirOps.fail("Can't make", name)
            }
            let folderFD = DirOps.openFolder(stagingFD, name)
            guard folderFD >= 0 else { throw DirOps.fail("Can't open", name) }
            defer { Darwin.close(folderFD) }
            // Checked again right before the copy: a path swapped for a link is refused.
            do {
                try root.verify()
            } catch let error as AviaryError {
                throw Self.refused(root.url.path, Self.reason(of: error, path: root.url.path))
            }
            let path = root.url.path
            try checkFree(path, runFD: runFD, adding: 0)
            var walk = self.walk
            let left = max(0, maxCopyBytes - used)
            walk.beforeCopy = { [self] total in
                guard total <= left else {
                    throw Self.refused(
                        path,
                        "this disk can't clone it, so it would be copied (\(Self.size(total))), "
                            + "and the copies of the project and the further folders together "
                            + "may not pass \(Self.size(maxCopyBytes)); \(Self.size(left)) is left")
                }
                try checkFree(path, runFD: runFD, adding: total)
            }
            let report = try walk.run(from: root.descriptor, to: folderFD)
            if report.copied { used += report.bytes }
            _ = try exclusions.apply(to: folderFD)
        }
        // The last steps, as for the workspace: check the share again, then one rename that
        // refuses to replace anything.
        try share.verify()
        guard
            renameatx_np(
                runFD, Self.stagingName, share.descriptor, ConfigureRun.volumesFolder,
                UInt32(RENAME_EXCL)) == 0
        else {
            if errno == EEXIST {
                throw AviaryError(
                    .conflict, message: "\(share.url.path)/volumes already exists.")
            }
            throw DirOps.fail("Can't move the further folders into", share.url.path)
        }
    }
}
