import AviaryKit
import Darwin
import Foundation
import GRDB

/// The run's `cleanedAt` and `diskMeasuredAt` as a measure saw them before its walk (review
/// L2). The size is stored only while both are unchanged, so an older walk never writes over
/// the size a later clean-up or measure stored.
public struct RunDiskStamp: Sendable, Equatable {
    public var cleanedAt: EpochMicroseconds?
    public var diskMeasuredAt: EpochMicroseconds?

    public init(cleanedAt: EpochMicroseconds?, diskMeasuredAt: EpochMicroseconds?) {
        self.cleanedAt = cleanedAt
        self.diskMeasuredAt = diskMeasuredAt
    }
}

/// What a run holds on disk (ruling E85).
public struct RunDiskUse: Sendable, Equatable {
    /// The private bytes: a lower bound of what deleting the run gives back. A clone of a
    /// project file shares its blocks and costs nothing here.
    ///
    /// Review M1: `ATTR_CMNEXT_PRIVATESIZE` counts a block as shared as soon as two files use
    /// it, even when both files are this run's own copies (its baseline, checkpoint and working
    /// copy are clones of each other). Once the project file changes or goes, such a block has
    /// no owner outside the run and a delete frees it, but it still counts as shared, so it
    /// adds nothing here. The app therefore words this figure as "at least".
    public var bytes: Int64
    /// The allocated bytes, shared blocks counted in full. It explains what Finder shows.
    public var apparentBytes: Int64

    public init(bytes: Int64, apparentBytes: Int64) {
        self.bytes = bytes
        self.apparentBytes = apparentBytes
    }
}

/// Measures a run's real size (ruling E85): a walk of `runs/<id>/` that sums each regular
/// file's private bytes (`ATTR_CMNEXT_PRIVATESIZE`), plus the allocated size of the blobs only
/// this run references.
///
/// The walk never follows a link: the run folder is opened from the data folder's own `runs/`
/// folder with `O_NOFOLLOW`, a link inside is neither entered nor counted, a folder or file on
/// another device is not entered or counted, and a tree deeper than `maxDepth` stops with an
/// error. A file with several hard links is counted once.
public struct RunDiskMeter: Sendable {
    public let database: AviaryDatabase
    public let data: DataFolder

    public init(database: AviaryDatabase, data: DataFolder) {
        self.database = database
        self.data = data
    }

    /// The deepest folder nesting the walk enters, the same bound as the delete's walk.
    static let maxDepth = RunDelete.maxDepth

    /// Measures the run. `notFound` for an unknown run, `invalidState` for a run that is not
    /// over. Reads only; the caller stores the result.
    public func measure(_ id: RunID) async throws -> RunDiskUse {
        try await measureStamped(id).use
    }

    /// Measures the run as `measure` does, and returns the stamp read before the walk, for
    /// `setRunDiskUse(id:use:measuredAt:ifUnchangedSince:)` (review L2).
    public func measureStamped(_ id: RunID) async throws -> (use: RunDiskUse, seen: RunDiskStamp) {
        // The same canonical form the delete requires: another spelling could name the same
        // folder on a case-insensitive volume.
        guard id.rawValue == RunIDPrefix.prefix + id.ulid.string else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        let key = id.rawValue
        let (run, hashes) = try await database.read { db -> (Run?, [String]) in
            guard let run = try db.run(id: id) else { return (nil, []) }
            // Spec is silent: a build log has no blob_refs row (BlobRefs.isUnreferenced), so a
            // hash that is also a build log stays when the run goes and is not counted.
            // Review L8: `blob_refs.runId` is NOT NULL (Migration0001); `IS NOT` keeps a NULL
            // row, should one ever exist, counted as another owner, so it can only count less.
            let hashes = try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT sha FROM blob_refs WHERE runId = ?
                        AND sha NOT IN (SELECT sha FROM blob_refs WHERE runId IS NOT ?)
                        AND sha NOT IN (
                            SELECT logBlob FROM image_builds WHERE logBlob IS NOT NULL)
                    """, arguments: [key, key])
            return (run, hashes)
        }
        guard let run else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        guard !RunDelete.isLive(run.state.rawValue) else {
            throw AviaryError(
                .invalidState, message: "The run is not over. Its size is measured when it ends.")
        }
        let seen = RunDiskStamp(cleanedAt: run.cleanedAt, diskMeasuredAt: run.diskMeasuredAt)
        let data = self.data
        // Review L9: the walk can take long on a large tree, so it runs on a dispatch thread
        // and the shared pool does not wait on the disk.
        let use = try await Self.offPool {
            var use = try Self.measureFolder(data: data, id: id)
            let store = BlobStore(folder: data)
            for hash in hashes {
                guard let path = try? store.path(forHash: hash) else { continue }
                var info = stat()
                guard lstat(path.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                    continue
                }
                let allocated = Int64(info.st_blocks) * 512
                use.bytes += allocated
                use.apparentBytes += allocated
            }
            return use
        }
        return (use, seen)
    }

    /// Runs `work` on a dispatch thread, not on the cooperative pool.
    static func offPool<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<T, any Error>) in
            DispatchQueue.global(qos: .utility).async {
                done.resume(with: Result { try work() })
            }
        }
    }

    /// Walks `runs/<id>/` from the data folder. Zero when the folder or `runs/` does not exist,
    /// or when either is a link (never followed).
    static func measureFolder(data: DataFolder, id: RunID) throws -> RunDiskUse {
        try RunDelete.checkRunsFolder(data: data)
        guard let (rootFD, runsFD) = try RunDelete.openRuns(data: data) else {
            return RunDiskUse(bytes: 0, apparentBytes: 0)
        }
        defer {
            close(runsFD)
            close(rootFD)
        }
        let fd = openat(runsFD, id.rawValue, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT || code == ELOOP || code == ENOTDIR {
                return RunDiskUse(bytes: 0, apparentBytes: 0)
            }
            throw failure("the run folder", code)
        }
        defer { close(fd) }
        var runsInfo = stat()
        guard fstat(runsFD, &runsInfo) == 0 else { throw failure("the runs folder", errno) }
        return try measureOpen(fd, device: runsInfo.st_dev)
    }

    /// Walks the folder at `path`, which is opened without following a link. `device` is the
    /// device the walk stays on; nil means the folder's own. Zero when the folder does not
    /// exist or is a link.
    static func measureTree(at path: String, device: dev_t? = nil) throws -> RunDiskUse {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT || code == ELOOP || code == ENOTDIR {
                return RunDiskUse(bytes: 0, apparentBytes: 0)
            }
            throw failure(path, code)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure(path, errno) }
        return try measureOpen(fd, device: device ?? info.st_dev)
    }

    private struct Tally {
        var bytes: Int64 = 0
        var apparentBytes: Int64 = 0
        var seen: Set<ino_t> = []
    }

    private static func measureOpen(_ fd: Int32, device: dev_t) throws -> RunDiskUse {
        var tally = Tally()
        for child in try names(in: fd, label: "the run folder") {
            try walk(parent: fd, name: child, device: device, depth: 1, tally: &tally)
        }
        return RunDiskUse(bytes: tally.bytes, apparentBytes: tally.apparentBytes)
    }

    private static func walk(
        parent: Int32, name: String, device: dev_t, depth: Int, tally: inout Tally
    ) throws {
        guard depth <= maxDepth else { throw failure(name, ELOOP) }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw failure(name, errno)
        }
        // Another device (a mount inside the run folder) is neither entered nor counted.
        guard info.st_dev == device else { return }
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            if info.st_nlink > 1, !tally.seen.insert(info.st_ino).inserted { return }
            let allocated = Int64(info.st_blocks) * 512
            tally.apparentBytes += allocated
            // A volume without the attribute counts the allocated size: never too little.
            tally.bytes += privateSize(parent: parent, name: name) ?? allocated
        case S_IFDIR:
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                let code = errno
                // Spec is silent: a folder that is gone or that the daemon may not read is
                // skipped, so one unreadable folder does not hide the size of the rest.
                if code == ENOENT || code == EACCES || code == EPERM { return }
                throw failure(name, code)
            }
            defer { close(fd) }
            // The folder opened must be the one checked: a swap in between is not entered.
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev,
                opened.st_ino == info.st_ino
            else { return }
            for child in try names(in: fd, label: name) {
                try walk(parent: fd, name: child, device: device, depth: depth + 1, tally: &tally)
            }
        default:
            // A link (never followed), a socket, a pipe or a device node.
            return
        }
    }

    /// The private bytes of a regular file: `getattrlistat` with `ATTR_CMNEXT_PRIVATESIZE`,
    /// never following a link. Nil when the volume does not return the attribute.
    static func privateSize(parent: Int32, name: String) -> Int64? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        var buffer = [UInt8](repeating: 0, count: 32)
        let options = UInt(UInt32(FSOPT_NOFOLLOW) | UInt32(FSOPT_ATTR_CMN_EXTENDED))
        let result = buffer.withUnsafeMutableBytes { raw in
            getattrlistat(parent, name, &list, raw.baseAddress, raw.count, options)
        }
        guard result == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> Int64? in
            // A 4-byte length, then the `off_t` when the volume returned it.
            let length = raw.loadUnaligned(as: UInt32.self)
            guard length >= 12 else { return nil }
            return max(0, raw.loadUnaligned(fromByteOffset: 4, as: Int64.self))
        }
    }

    /// The names in the open folder `fd`, without `.` and `..`.
    private static func names(in fd: Int32, label: String) throws -> [String] {
        let listFD = dup(fd)
        guard listFD >= 0, let dir = fdopendir(listFD) else {
            let code = errno
            if listFD >= 0 { close(listFD) }
            throw failure(label, code)
        }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let entryName = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if entryName != "." && entryName != ".." { names.append(entryName) }
        }
        return names
    }

    private static func failure(_ what: String, _ code: Int32) -> AviaryError {
        AviaryError(
            .internal,
            message:
                "The run's size could not be measured (\(what)): \(String(cString: strerror(code)))"
        )
    }
}
