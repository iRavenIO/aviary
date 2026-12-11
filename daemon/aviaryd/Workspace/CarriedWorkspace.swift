import AviaryKit
import AviaryStorage
import Darwin
import Foundation

/// What a run that resumes a run with undecided Changes takes over from it (migration 11): the
/// source run, and the paths where its decisions already made move the base or the working copy.
public struct WorkspaceCarry: Sendable, Equatable {
    public var source: RunID
    /// Paths of applied rows: the new base takes the source's final copy there, as the
    /// project now holds it.
    public var baseFromHead: [String]
    /// Paths of discarded or skipped rows: the new working copy takes the source's base there,
    /// so the change does not come back.
    public var workFromBase: [String]
    /// The source's own `run.security.exclude` (review S2). What it hid from the source's
    /// working copy is taken back from the base, then the new run's exclusions apply.
    public var sourceExclude: [String]

    public init(
        source: RunID, baseFromHead: [String] = [], workFromBase: [String] = [],
        sourceExclude: [String] = []
    ) {
        self.sourceExclude = sourceExclude
        self.source = source
        self.baseFromHead = baseFromHead
        self.workFromBase = workFromBase
    }
}

extension WorkspaceBuilder {
    /// The name of the source's final copy below its run folder (`checkpoints/1`, ruling H2).
    static let finalCopy = ["checkpoints", "1"]

    /// Builds the workspace of `run` from the saved copies of `carry.source` instead of the
    /// project: the base is the source's base, the working copy its final copy, both moved as
    /// `carry` says. The excluded files and `.git` are cleaned as in `build`. `project` is only
    /// checked; its identity is the caller's to compare (H36).
    public func buildCarried(
        _ carry: WorkspaceCarry, project: ShareRoot, share: ShareRoot, run: RunID, vm: VMID
    ) throws -> Outcome {
        try build(project: project, share: share, run: run, vm: vm) { runFD in
            let sourceFD = DirOps.openFolder(AT_FDCWD, data.runFolder(carry.source).path)
            guard sourceFD >= 0 else { throw Self.copiesGone(carry.source) }
            defer { Darwin.close(sourceFD) }
            let baseFD = try Self.openChain(sourceFD, ["baseline"], source: carry.source)
            defer { Darwin.close(baseFD) }
            let headFD = try Self.openChain(sourceFD, Self.finalCopy, source: carry.source)
            defer { Darwin.close(headFD) }
            let newBase = DirOps.openFolder(runFD, "baseline")
            guard newBase >= 0 else { throw DirOps.fail("Can't open", "baseline") }
            defer { Darwin.close(newBase) }
            let staging = DirOps.openFolder(runFD, "staging")
            guard staging >= 0 else { throw DirOps.fail("Can't open", "staging") }
            defer { Darwin.close(staging) }

            let baseline = try walk.run(from: baseFD, to: newBase)
            for path in carry.baseFromHead {
                try Self.mirror(path, from: headFD, into: newBase, walk: walk)
            }
            let tracked = TrackedExcluded.list(root: newBase, exclusions: exclusions)
            let workspace = try walk.run(from: headFD, to: staging)
            for path in carry.workFromBase {
                try Self.mirror(path, from: baseFD, into: staging, walk: walk)
            }
            // Review S2: a file only the source's exclusions hid is not a deletion of the
            // agent's. It comes back from the base, and the new run's exclusions decide.
            let hidden = try Exclusions(extraPatterns: carry.sourceExclude).list(in: newBase)
            for file in hidden {
                try Self.mirror(file.path, from: baseFD, into: staging, walk: walk)
            }
            // After the moves, so a file taken back from the base is cleaned like any other.
            let excluded = try exclusions.apply(to: staging)
            let git = try GitCleanup().run(on: staging)
            try publish(runFD: runFD, share: share)
            return Outcome(
                baseline: baseline, workspace: workspace, excluded: excluded, git: git,
                trackedExcluded: tracked,
                banner: Self.banner(
                    excluded: excluded, git: git, workspace: workspace, tracked: tracked))
        }
    }

    /// Why `source` cannot be carried, or nil: its base and final copy must be real folders.
    /// The reason completes "The run ... cannot be resumed: ".
    public static func carryProblem(data: DataFolder, source: RunID) -> String? {
        let gone = "its saved copies are gone, so its undecided changes can't be carried"
        let sourceFD = DirOps.openFolder(AT_FDCWD, data.runFolder(source).path)
        guard sourceFD >= 0 else { return gone }
        defer { Darwin.close(sourceFD) }
        for chain in [["baseline"], finalCopy] {
            guard let fd = try? openChain(sourceFD, chain, source: source) else { return gone }
            Darwin.close(fd)
        }
        return nil
    }

    static func openChain(_ root: Int32, _ names: [String], source: RunID) throws -> Int32 {
        var fd = dup(root)
        guard fd >= 0 else { throw copiesGone(source) }
        for name in names {
            let next = DirOps.openFolder(fd, name)
            Darwin.close(fd)
            guard next >= 0 else { throw copiesGone(source) }
            fd = next
        }
        return fd
    }

    static func copiesGone(_ source: RunID) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The saved copies of the run \(source.rawValue) are gone, so it can't be "
                + "resumed with its undecided changes.")
    }

    /// Makes `destination` hold at `path` what `source` holds there: the entry is removed, then
    /// copied when the source has one. No link is followed on either side: a parent that is a
    /// link or a file in the source means the source has nothing there; in the destination it
    /// is replaced by a folder. `path` is relative, with no empty, `.` or `..` part.
    static func mirror(_ path: String, from source: Int32, into destination: Int32, walk: CloneWalk)
        throws
    {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.isEmpty, path.utf8.count < Int(PATH_MAX), !path.utf8.contains(0),
            parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
            let name = parts.last
        else {
            throw AviaryError(.invalidState, message: "A carried change has an invalid path.")
        }
        var opened: [Int32] = []
        defer { for fd in opened { Darwin.close(fd) } }

        var from: Int32? = source
        for part in parts.dropLast() {
            guard let parent = from else { break }
            let fd = DirOps.openFolder(parent, part)
            if fd < 0 {
                guard [ENOENT, ENOTDIR, ELOOP].contains(errno) else {
                    throw DirOps.fail("Can't open", part)
                }
                from = nil
                break
            }
            opened.append(fd)
            from = fd
        }
        var present = false
        if let parent = from {
            var st = stat()
            if fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                present = true
            } else if errno != ENOENT {
                throw DirOps.fail("Can't read", path)
            }
        }

        var into = destination
        for part in parts.dropLast() {
            var st = stat()
            if fstatat(into, part, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                if st.st_mode & S_IFMT != S_IFDIR {
                    // Nothing can be below a file or a link, so there is nothing to remove.
                    guard present else { return }
                    try DirOps.removeTree(parent: into, name: part)
                    guard mkdirat(into, part, 0o700) == 0 else {
                        throw DirOps.fail("Can't make", part)
                    }
                }
            } else if errno == ENOENT {
                guard present else { return }
                guard mkdirat(into, part, 0o700) == 0 else { throw DirOps.fail("Can't make", part) }
            } else {
                throw DirOps.fail("Can't read", part)
            }
            let fd = DirOps.openFolder(into, part)
            guard fd >= 0 else { throw DirOps.fail("Can't open", part) }
            opened.append(fd)
            into = fd
        }
        try DirOps.removeTree(parent: into, name: name)
        if present, let parent = from {
            _ = try walk.copyEntry(name, from: parent, to: into, path: path)
        }
    }
}
