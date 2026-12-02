import CryptoKit
import Darwin
import Foundation

/// Device and inode of a folder. The values match `ProjectRecord.volumeID` and `fileID`.
public struct FolderIdentity: Hashable, Sendable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    init(_ st: stat) {
        self.init(
            device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino))
    }
}

/// An open descriptor, closed when the value goes away.
final class Descriptor {
    let fd: Int32

    init(_ fd: Int32) {
        self.fd = fd
    }

    deinit {
        Darwin.close(fd)
    }
}

/// What is at a path, seen without following a link.
public enum EntryState: Equatable, Sendable {
    case absent
    /// A regular file with its size and its permission bits (`st_mode & 0o7777`).
    case regular(size: Int64, mode: mode_t)
    /// A folder, a symlink or a special file.
    case other
}

/// An open regular file of the project. Opened without following a link and without blocking.
public final class RegularFile {
    let descriptor: Descriptor
    public let path: RelativePath
    public let size: Int64
    /// Permission bits, `st_mode & 0o7777`.
    public let mode: mode_t

    init(descriptor: Descriptor, path: RelativePath, stat st: stat) {
        self.descriptor = descriptor
        self.path = path
        self.size = Int64(st.st_size)
        self.mode = st.st_mode & 0o7777
    }

    /// SHA-256 of the content in lowercase hex, read in blocks from the start.
    public func sha256() throws -> String {
        try SafeIO.sha256(descriptor.fd, shown: path.description)
    }
}

/// The project folder, opened once and checked against the project's record (H20, AI-17, A8).
/// Every other operation starts from its descriptor and walks one part at a time with
/// `openat` and `O_NOFOLLOW`, so nothing outside the root can be reached.
public final class ProjectRoot: @unchecked Sendable {
    // The only state is the descriptor and two values fixed at open; descriptors may be used
    // from any thread.
    let root: Descriptor
    public let identity: FolderIdentity
    let forbidden: Set<FolderIdentity>

    static let folderFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    static let fileFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC

    /// Opens `path` as the project root. Throws `rootReplaced` when its device and inode are not
    /// `expected`, and `forbidden` when they are one of `forbidden`, before anything else runs.
    /// The root itself may not be a link. The scan of the root's ancestors and descendants for
    /// forbidden folders is the run start check (`ShareRoot.swift`); here each folder the walk
    /// enters is compared with `forbidden` as well.
    public init(path: String, expected: FolderIdentity, forbidden: [FolderIdentity]) throws {
        let fd = Darwin.open(path, Self.folderFlags)
        guard fd >= 0 else { throw SafeFSError.rootUnavailable(path: path, errno: errno) }
        let descriptor = Descriptor(fd)
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw SafeFSError.rootUnavailable(path: path, errno: errno)
        }
        guard st.st_mode & S_IFMT == S_IFDIR else {
            throw SafeFSError.rootUnavailable(path: path, errno: ENOTDIR)
        }
        let found = FolderIdentity(st)
        guard found == expected else { throw SafeFSError.rootReplaced }
        let forbiddenSet = Set(forbidden)
        guard !forbiddenSet.contains(found) else { throw SafeFSError.forbidden(part: path) }
        root = descriptor
        identity = found
        self.forbidden = forbiddenSet
    }

    // MARK: Parent walk

    /// The parent folder of `path`, reached one part at a time. A part that is a link, is not a
    /// folder, is on another volume or is a forbidden folder throws, naming the part. A missing
    /// part throws `missing`.
    func openParent(_ path: RelativePath) throws -> Descriptor {
        var created: [RelativePath] = []
        return try walk(path, create: false, created: &created, names: FolderNames(), fault: .none)
    }

    /// As `openParent`, creating missing folders with mode 0755. Returns the parent and the
    /// folders it created, highest first.
    func openParent(
        _ path: RelativePath, creating fault: FaultPoint, names: FolderNames? = nil
    ) throws -> (Descriptor, [RelativePath]) {
        var created: [RelativePath] = []
        let parent = try walk(
            path, create: true, created: &created, names: names ?? FolderNames(), fault: fault)
        return (parent, created)
    }

    /// Creates the missing folders above `path` (H19, mode 0755) and returns those it created,
    /// highest first. Each new name is checked for a collision first. A path with a `.git` part
    /// throws `gitFolder`.
    public func makeParentFolders(
        of path: RelativePath, names: FolderNames? = nil, fault: FaultPoint = .none
    ) throws -> [RelativePath] {
        try Self.refuseGit(path)
        return try openParent(path, creating: fault, names: names).1
    }

    /// Creates the folder `path` and the missing folders above it. Returns those it created.
    public func makeFolder(
        _ path: RelativePath, names: FolderNames? = nil, fault: FaultPoint = .none
    ) throws -> [RelativePath] {
        try Self.refuseGit(path)
        // The walk treats every part but the last as a folder; a dummy last part makes it
        // walk the whole path.
        let inner = try RelativePath(path.description + "/x")
        return try openParent(inner, creating: fault, names: names).1
    }

    private func walk(
        _ path: RelativePath, create: Bool, created: inout [RelativePath], names: FolderNames,
        fault: FaultPoint
    ) throws -> Descriptor {
        var current = root
        for (index, part) in path.folderParts.enumerated() {
            let shown = path.prefix(index + 1)
            var fd = openat(current.fd, part, Self.folderFlags)
            if fd < 0 {
                let code = errno
                guard code == ENOENT, create else {
                    throw Self.classify(current.fd, part, shown: shown, code: code)
                }
                try checkCollision(
                    in: current.fd, name: part, folder: path.prefix(index), names: names)
                try fault.before(.mkdir, shown)
                if mkdirat(current.fd, part, 0o755) == 0 {
                    created.append(try RelativePath(shown))
                    names.added(part, in: current.fd)
                } else if errno != EEXIST {
                    throw SafeFSError.system(call: "mkdirat", path: shown, errno: errno)
                }
                fd = openat(current.fd, part, Self.folderFlags)
                guard fd >= 0 else {
                    throw Self.classify(current.fd, part, shown: shown, code: errno)
                }
                if created.last?.description == shown {
                    // The process umask may have narrowed the mode.
                    try fault.before(.fchmod, shown)
                    guard fchmod(fd, 0o755) == 0 else {
                        let code = errno
                        Darwin.close(fd)
                        throw SafeFSError.system(call: "fchmod", path: shown, errno: code)
                    }
                }
            }
            let next = Descriptor(fd)
            var st = stat()
            guard fstat(fd, &st) == 0 else {
                throw SafeFSError.system(call: "fstat", path: shown, errno: errno)
            }
            guard st.st_mode & S_IFMT == S_IFDIR else { throw SafeFSError.notAFolder(part: shown) }
            let found = FolderIdentity(st)
            guard found.device == identity.device else {
                throw SafeFSError.crossesMount(part: shown)
            }
            guard !forbidden.contains(found) else { throw SafeFSError.forbidden(part: shown) }
            try Self.checkStoredName(current.fd, part, folder: path.prefix(index))
            current = next
        }
        return current
    }

    /// The typed error for an `openat` of `part` that failed with `code`.
    static func classify(_ folder: Int32, _ part: String, shown: String, code: Int32) -> SafeFSError
    {
        var st = stat()
        if fstatat(folder, part, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            switch st.st_mode & S_IFMT {
            case S_IFLNK: return .symlink(part: shown)
            case S_IFDIR: return .system(call: "openat", path: shown, errno: code)
            default: return .notAFolder(part: shown)
            }
        }
        if code == ENOENT { return .missing(part: shown) }
        return .system(call: "openat", path: shown, errno: code)
    }

    // MARK: Collision check

    /// The name an entry is stored under, read without following a link. On a volume that
    /// ignores case or normalisation, a lookup of `Readme.md` finds `README.md`; this returns
    /// `README.md`. `nil` when the entry is absent or the volume does not say.
    static func storedName(_ folder: Int32, _ name: String) -> [UInt8]? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var buffer = [UInt8](repeating: 0, count: 4096)
        let result = buffer.withUnsafeMutableBytes {
            getattrlistat(folder, name, &list, $0.baseAddress!, $0.count, UInt(FSOPT_NOFOLLOW))
        }
        guard result == 0 else { return nil }
        // Layout: u_int32 total length, then an attrreference_t (int32 offset from itself,
        // u_int32 length with the NUL).
        func word(_ at: Int) -> UInt32 {
            buffer[at..<at + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }
        let start = 4 + Int(Int32(bitPattern: word(4)))
        let length = Int(word(8))
        guard length >= 1, start >= 12, start + length <= buffer.count else { return nil }
        return Array(buffer[start..<start + length - 1])
    }

    /// Refuses when `name` was found in `folder` under a stored name with other bytes.
    static func checkStoredName(_ folder: Int32, _ name: String, folder shownFolder: String)
        throws
    {
        guard let stored = storedName(folder, name), stored != Array(name.utf8) else { return }
        let other = String(decoding: stored, as: UTF8.self)
        func join(_ last: String) -> String {
            shownFolder.isEmpty ? last : shownFolder + "/" + last
        }
        throw SafeFSError.collision(path: join(name), existing: join(other))
    }

    /// Refuses when the folder holds a name that differs from `name` in its bytes but is equal
    /// after case folding and Unicode normalisation (AI-6). Runs on every volume, case
    /// sensitive or not (H20). `folder` is the folder's relative path, for messages. The
    /// folder's names come from `names`, listed once per folder (review A-5); without a cache
    /// the folder is listed for this one call.
    func checkCollision(
        in folder: Int32, name: String, folder shownFolder: String, names: FolderNames? = nil
    ) throws {
        try Self.checkStoredName(folder, name, folder: shownFolder)
        try (names ?? FolderNames()).check(name, in: folder, folder: shownFolder)
    }

    /// Checks that no other name in the parent folder of `path` collides with its last part.
    public func checkCollision(_ path: RelativePath, names: FolderNames? = nil) throws {
        let parent = try openParent(path)
        try checkCollision(
            in: parent.fd, name: path.name, folder: path.prefix(path.parts.count - 1),
            names: names)
    }

    // MARK: .git

    static let gitKey = NameKey(".git")

    /// True when `part` is `.git` after case folding and normalisation, with default
    /// ignorable code points left out (HFS+ ignores some of them in names).
    static func isGit(_ part: String) -> Bool {
        var visible = String.UnicodeScalarView()
        visible.append(
            contentsOf: part.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
        return NameKey(String(visible)) == gitKey
    }

    /// Refuses a path with a part equal to `.git` in any letter case (H7, review A-4). The
    /// helper skips `.git` as well; the daemon does not rely on it (B2).
    static func refuseGit(_ path: RelativePath) throws {
        if path.parts.contains(where: isGit) {
            throw SafeFSError.gitFolder(path: path.description)
        }
    }

    // MARK: Reading

    /// What is at `path`, without following a link (`fstatat` with `AT_SYMLINK_NOFOLLOW`).
    /// A missing parent folder means `absent`; a parent that is a link or a file throws.
    public func entry(_ path: RelativePath) throws -> EntryState {
        let parent: Descriptor
        do {
            parent = try openParent(path)
        } catch SafeFSError.missing {
            return .absent
        }
        var st = stat()
        guard fstatat(parent.fd, path.name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT { return .absent }
            throw SafeFSError.system(call: "fstatat", path: path.description, errno: code)
        }
        try Self.checkStoredName(
            parent.fd, path.name, folder: path.prefix(path.parts.count - 1))
        guard st.st_mode & S_IFMT == S_IFREG else { return .other }
        return .regular(size: Int64(st.st_size), mode: st.st_mode & 0o7777)
    }

    /// Opens an existing regular file with `O_NOFOLLOW` and `O_NONBLOCK` and refuses anything
    /// else (A8): a link throws `symlink`, a folder, FIFO, socket or device throws `notRegular`.
    public func openRegular(_ path: RelativePath) throws -> RegularFile {
        let parent = try openParent(path)
        return try Self.openRegular(in: parent.fd, path: path, flags: Self.fileFlags)
    }

    static func openRegular(in folder: Int32, path: RelativePath, flags: Int32) throws
        -> RegularFile
    {
        let fd = openat(folder, path.name, flags)
        guard fd >= 0 else {
            let code = errno
            var st = stat()
            if fstatat(folder, path.name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                if st.st_mode & S_IFMT == S_IFLNK {
                    throw SafeFSError.symlink(part: path.description)
                }
                if st.st_mode & S_IFMT != S_IFREG {
                    throw SafeFSError.notRegular(path: path.description)
                }
            }
            if code == ENOENT { throw SafeFSError.missing(part: path.description) }
            if code == EACCES { throw SafeFSError.unreadable(path: path.description) }
            throw SafeFSError.system(call: "openat", path: path.description, errno: code)
        }
        let descriptor = Descriptor(fd)
        try checkStoredName(folder, path.name, folder: path.prefix(path.parts.count - 1))
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw SafeFSError.system(call: "fstat", path: path.description, errno: errno)
        }
        guard st.st_mode & S_IFMT == S_IFREG else {
            throw SafeFSError.notRegular(path: path.description)
        }
        return RegularFile(descriptor: descriptor, path: path, stat: st)
    }

    /// SHA-256 of the regular file at `path`.
    public func sha256(_ path: RelativePath) throws -> String {
        try openRegular(path).sha256()
    }

    // MARK: Changes in place

    /// Sets the permission bits of the regular file at `path` with `fchmod` on the opened file
    /// (H19). Only the read, write and execute bits are kept. A file with more than one hard
    /// link throws `hardLinked` (its other names may be outside the root); a file with no read
    /// bit throws `unreadable` (review A-11).
    public func setMode(
        _ path: RelativePath, _ mode: mode_t, names: FolderNames? = nil, fault: FaultPoint = .none
    ) throws {
        try Self.refuseGit(path)
        let parent = try openParent(path)
        try checkCollision(
            in: parent.fd, name: path.name, folder: path.prefix(path.parts.count - 1),
            names: names)
        let file = try Self.openRegular(in: parent.fd, path: path, flags: Self.fileFlags)
        try file.setMode(mode, fault: fault)
    }

    /// Removes the regular file at `path`. Anything that is not a regular file with one link is
    /// refused.
    ///
    /// The steps keep the order of H19 (review A2-3). The file is opened by name with
    /// `O_NOFOLLOW` and hashed; a hash other than `expected` throws `changed` before anything
    /// moves (A2-5). `preserve` then gets it, to copy it to `pre/` with
    /// `copyOut(_:toFolder:as:expected:fault:)` while it still has its name. Only then is it
    /// renamed, in the same folder and with `RENAME_EXCL`, to the temporary name `tempName`
    /// (made when nil; see `makeTemporaryName()`), checked again on the descriptor of what
    /// arrived there (a regular file, one link, the same hash), and unlinked. So at every
    /// moment either the name holds the file or `pre/` holds a full, checked copy.
    ///
    /// On a mismatch or a failure after the rename the file is renamed back with
    /// `RENAME_EXCL`. A file another program saves under the name by a rename after the move
    /// aside is never touched. When the move back fails (the name was taken again, or any
    /// other error) the call throws `strandedAside`, which names where the file is (A2-1).
    /// Not covered: a program that already holds the file open for writing can still write
    /// between the last hash and the unlink (A2-4).
    public func unlinkFile(
        _ path: RelativePath, expected: String? = nil,
        preserve: ((RegularFile) throws -> Void)? = nil, tempName: String? = nil,
        names: FolderNames? = nil, fault: FaultPoint = .none
    ) throws {
        try Self.refuseGit(path)
        let aside = try Self.temporaryName(tempName)
        let shown = path.description
        let parent = try openParent(path)
        try checkCollision(
            in: parent.fd, name: path.name, folder: path.prefix(path.parts.count - 1),
            names: names)
        var st = stat()
        guard fstatat(parent.fd, path.name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT { throw SafeFSError.missing(part: shown) }
            throw SafeFSError.system(call: "fstatat", path: shown, errno: code)
        }
        switch st.st_mode & S_IFMT {
        case S_IFREG: break
        case S_IFLNK: throw SafeFSError.symlink(part: shown)
        default: throw SafeFSError.notRegular(path: shown)
        }
        guard st.st_nlink == 1 else { throw SafeFSError.hardLinked(path: shown) }
        let reference = try checkAndPreserve(
            parent.fd, path: path, expected: expected, preserve: preserve)

        try fault.before(.rename, shown)
        guard renameatx_np(parent.fd, path.name, parent.fd, aside, UInt32(RENAME_EXCL)) == 0
        else {
            let code = errno
            // The file went away after it was checked and saved.
            if code == ENOENT { throw SafeFSError.changed(path: shown) }
            throw SafeFSError.system(call: "renameatx_np", path: shown, errno: code)
        }
        do {
            let file = try Self.openAside(parent.fd, aside, path: path)
            guard try file.sha256() == reference else { throw SafeFSError.changed(path: shown) }
            try fault.before(.unlink, shown)
            guard unlinkat(parent.fd, aside, 0) == 0 else {
                throw SafeFSError.system(call: "unlinkat", path: shown, errno: errno)
            }
        } catch {
            guard renameatx_np(parent.fd, aside, parent.fd, path.name, UInt32(RENAME_EXCL)) == 0
            else {
                throw SafeFSError.strandedAside(
                    path: shown, aside: aside, cause: SafeFSError.text(error))
            }
            throw error
        }
        names?.removed(path.name, in: parent.fd)
        // The removal is done; a failed folder sync does not undo it.
        _ = fsync(parent.fd)
    }

    /// Opens what a rename moved to the temporary name `aside`, without following a link, and
    /// checks it on the descriptor: a regular file with one link. A link, folder or special
    /// file swapped in throws `changed`.
    static func openAside(_ folder: Int32, _ aside: String, path: RelativePath) throws
        -> RegularFile
    {
        let shown = path.description
        let fd = openat(folder, aside, fileFlags)
        guard fd >= 0 else {
            let code = errno
            if code == EACCES { throw SafeFSError.unreadable(path: shown) }
            if code == ELOOP || code == ENOENT { throw SafeFSError.changed(path: shown) }
            throw SafeFSError.system(call: "openat", path: shown, errno: code)
        }
        let descriptor = Descriptor(fd)
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw SafeFSError.system(call: "fstat", path: shown, errno: errno)
        }
        guard st.st_mode & S_IFMT == S_IFREG else { throw SafeFSError.changed(path: shown) }
        guard st.st_nlink == 1 else { throw SafeFSError.hardLinked(path: shown) }
        return RegularFile(descriptor: descriptor, path: path, stat: st)
    }

    /// Removes the empty folder at `path` (`unlinkat` with `AT_REMOVEDIR`).
    public func removeFolder(
        _ path: RelativePath, names: FolderNames? = nil, fault: FaultPoint = .none
    ) throws {
        try Self.refuseGit(path)
        let parent = try openParent(path)
        try checkCollision(
            in: parent.fd, name: path.name, folder: path.prefix(path.parts.count - 1),
            names: names)
        var st = stat()
        guard fstatat(parent.fd, path.name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT { throw SafeFSError.missing(part: path.description) }
            throw SafeFSError.system(call: "fstatat", path: path.description, errno: code)
        }
        switch st.st_mode & S_IFMT {
        case S_IFDIR: break
        case S_IFLNK: throw SafeFSError.symlink(part: path.description)
        default: throw SafeFSError.notAFolder(part: path.description)
        }
        try fault.before(.rmdir, path.description)
        guard unlinkat(parent.fd, path.name, AT_REMOVEDIR) == 0 else {
            let code = errno
            if code == ENOTEMPTY || code == EEXIST {
                throw SafeFSError.notEmpty(path: path.description)
            }
            throw SafeFSError.system(call: "unlinkat", path: path.description, errno: code)
        }
        names?.removed(path.name, in: parent.fd)
        // The inode of the removed folder may be used again by a new folder.
        names?.forget(FolderIdentity(st))
    }
}

extension RegularFile {
    /// `fchmod` with the read, write and execute bits of `mode` only (never setuid, setgid or
    /// sticky).
    /// A file with more than one hard link throws `hardLinked`: `fchmod` would change the mode
    /// of every name of the file, also names outside the project root (review A-11).
    public func setMode(_ mode: mode_t, fault: FaultPoint = .none) throws {
        var st = stat()
        guard fstat(descriptor.fd, &st) == 0 else {
            throw SafeFSError.system(call: "fstat", path: path.description, errno: errno)
        }
        guard st.st_nlink == 1 else { throw SafeFSError.hardLinked(path: path.description) }
        try fault.before(.fchmod, path.description)
        guard fchmod(descriptor.fd, mode & 0o777) == 0 else {
            throw SafeFSError.system(call: "fchmod", path: path.description, errno: errno)
        }
    }

    /// Sets `com.apple.quarantine` on the open file (AI-7).
    public func setQuarantine(fault: FaultPoint = .none) throws {
        try SafeIO.setQuarantine(descriptor.fd, shown: path.description, fault: fault)
    }
}

/// The folded names of the folders one apply touches (AI-6, H20, review A-5). A folder is
/// listed once, keyed by its device and inode, and kept up to date after each write, folder
/// creation and removal made through it, so adding n files to one folder costs n lookups, not
/// n listings. The caller holds one value for one apply and passes it to every call.
///
/// A listing is used again only while the folder's modification and change times are the ones
/// seen after the last change made through the cache; a change by another program makes the
/// next call list the folder again. `ProjectRoot.checkStoredName` stays the per-file check on
/// the real volume.
public final class FolderNames: @unchecked Sendable {
    // Guarded by `lock`.
    private struct Listing {
        var composed: [[Unicode.Scalar]: Set<[UInt8]>] = [:]
        var decomposed: [[Unicode.Scalar]: Set<[UInt8]>] = [:]
        var stamp: Stamp

        mutating func insert(_ bytes: [UInt8]) {
            let key = NameKey(String(decoding: bytes, as: UTF8.self))
            composed[key.composed, default: []].insert(bytes)
            decomposed[key.decomposed, default: []].insert(bytes)
        }

        mutating func remove(_ bytes: [UInt8]) {
            let key = NameKey(String(decoding: bytes, as: UTF8.self))
            composed[key.composed]?.remove(bytes)
            decomposed[key.decomposed]?.remove(bytes)
        }
    }

    private struct Stamp: Equatable {
        let modified: timespec
        let changed: timespec

        init(_ st: stat) {
            modified = st.st_mtimespec
            changed = st.st_ctimespec
        }

        static func == (lhs: Stamp, rhs: Stamp) -> Bool {
            lhs.modified.tv_sec == rhs.modified.tv_sec
                && lhs.modified.tv_nsec == rhs.modified.tv_nsec
                && lhs.changed.tv_sec == rhs.changed.tv_sec
                && lhs.changed.tv_nsec == rhs.changed.tv_nsec
        }
    }

    private let lock = NSLock()
    private var folders: [FolderIdentity: Listing] = [:]
    private var listingCount = 0

    public init() {}

    /// How many times a folder was listed; for tests.
    var listings: Int {
        lock.lock()
        defer { lock.unlock() }
        return listingCount
    }

    /// Throws `collision` when `folder` holds a name other than `name` that folds to it.
    func check(_ name: String, in folder: Int32, folder shownFolder: String) throws {
        var st = stat()
        guard fstat(folder, &st) == 0 else {
            throw SafeFSError.system(call: "fstat", path: shownFolder, errno: errno)
        }
        let identity = FolderIdentity(st)
        let stamp = Stamp(st)
        lock.lock()
        defer { lock.unlock() }
        if folders[identity]?.stamp != stamp {
            folders[identity] = try Self.list(folder, stamp: stamp, shown: shownFolder)
            listingCount += 1
        }
        let listing = folders[identity]!
        let nameBytes = Array(name.utf8)
        let key = NameKey(name)
        let found = (listing.composed[key.composed] ?? []).union(
            listing.decomposed[key.decomposed] ?? [])
        let others = found.filter { $0 != nameBytes }
        guard let first = others.min(by: { $0.lexicographicallyPrecedes($1) }) else { return }
        let other = String(decoding: first, as: UTF8.self)
        func join(_ last: String) -> String {
            shownFolder.isEmpty ? last : shownFolder + "/" + last
        }
        throw SafeFSError.collision(path: join(name), existing: join(other))
    }

    /// Records that `name` now exists in `folder`.
    func added(_ name: String, in folder: Int32) {
        update(folder) { $0.insert(Array(name.utf8)) }
    }

    /// Records that `name` no longer exists in `folder`.
    func removed(_ name: String, in folder: Int32) {
        update(folder) { $0.remove(Array(name.utf8)) }
    }

    /// Drops the listing of a folder that was removed.
    func forget(_ identity: FolderIdentity) {
        lock.lock()
        defer { lock.unlock() }
        folders[identity] = nil
    }

    private func update(_ folder: Int32, _ change: (inout Listing) -> Void) {
        var st = stat()
        let known = fstat(folder, &st) == 0
        let identity = FolderIdentity(st)
        lock.lock()
        defer { lock.unlock() }
        guard known, var listing = folders[identity] else {
            // Without a fresh stamp the next call lists the folder again.
            if known { folders[identity] = nil }
            return
        }
        change(&listing)
        listing.stamp = Stamp(st)
        folders[identity] = listing
    }

    private static func list(_ folder: Int32, stamp: Stamp, shown: String) throws -> Listing {
        let listFd = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard listFd >= 0 else {
            throw SafeFSError.system(call: "openat", path: shown, errno: errno)
        }
        guard let dir = fdopendir(listFd) else {
            let code = errno
            Darwin.close(listFd)
            throw SafeFSError.system(call: "fdopendir", path: shown, errno: code)
        }
        defer { closedir(dir) }
        var listing = Listing(stamp: stamp)
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 {
                    throw SafeFSError.system(call: "readdir", path: shown, errno: errno)
                }
                return listing
            }
            let length = Int(entry.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: &entry.pointee.d_name) { Array($0.prefix(length)) }
            if bytes == [0x2E] || bytes == [0x2E, 0x2E] { continue }
            listing.insert(bytes)
        }
    }
}

/// The key two names are compared by: case folded, in NFC and in NFD (AI-6).
struct NameKey: Equatable {
    let composed: [Unicode.Scalar]
    let decomposed: [Unicode.Scalar]

    init(_ name: String) {
        let nfc = name.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping
        let nfd = name.decomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive], locale: nil)
            .decomposedStringWithCanonicalMapping
        composed = Array(nfc.unicodeScalars)
        decomposed = Array(nfd.unicodeScalars)
    }

    static func == (lhs: NameKey, rhs: NameKey) -> Bool {
        lhs.composed == rhs.composed || lhs.decomposed == rhs.decomposed
    }
}

/// Reading, copying and attribute helpers on descriptors.
enum SafeIO {
    static let blockSize = 1 << 20

    static func sha256(_ fd: Int32, shown: String) throws -> String {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: blockSize)
        var offset: off_t = 0
        while true {
            let count = buffer.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress, blockSize, offset)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw SafeFSError.system(call: "pread", path: shown, errno: errno)
            }
            if count == 0 { break }
            buffer.withUnsafeBytes {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count)))
            }
            offset += off_t(count)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Writes all of `bytes` to `fd`, calling `fault` before each `write`.
    static func writeAll(
        _ fd: Int32, _ bytes: UnsafeRawBufferPointer, shown: String, fault: FaultPoint
    ) throws {
        var done = 0
        while done < bytes.count {
            try fault.before(.write, shown)
            let count = write(fd, bytes.baseAddress! + done, bytes.count - done)
            if count < 0 {
                if errno == EINTR { continue }
                throw SafeFSError.system(call: "write", path: shown, errno: errno)
            }
            done += count
        }
    }

    /// Copies the content of `source` from its start into `destination`.
    static func copy(from source: Int32, to destination: Int32, shown: String, fault: FaultPoint)
        throws
    {
        var buffer = [UInt8](repeating: 0, count: blockSize)
        var offset: off_t = 0
        while true {
            let count = buffer.withUnsafeMutableBytes {
                pread(source, $0.baseAddress, blockSize, offset)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw SafeFSError.system(call: "pread", path: shown, errno: errno)
            }
            if count == 0 { return }
            try buffer.withUnsafeBytes {
                try writeAll(
                    destination, UnsafeRawBufferPointer(rebasing: $0.prefix(count)),
                    shown: shown, fault: fault)
            }
            offset += off_t(count)
        }
    }

    static let quarantineName = "com.apple.quarantine"

    /// Spec is silent on the value. The format is the one Gatekeeper reads: flags, time in
    /// hex, agent name. Flag 0x0081 marks a file that came from outside and was not yet
    /// approved by the person.
    static func quarantineValue() -> String {
        String(format: "0081;%08x;Aviary;", UInt32(truncatingIfNeeded: time(nil)))
    }

    static func setQuarantine(_ fd: Int32, shown: String, fault: FaultPoint) throws {
        try fault.before(.setxattr, shown)
        let value = Array(quarantineValue().utf8)
        let result = value.withUnsafeBytes {
            fsetxattr(fd, quarantineName, $0.baseAddress, $0.count, 0, 0)
        }
        guard result == 0 else {
            throw SafeFSError.system(call: "fsetxattr", path: shown, errno: errno)
        }
    }

    /// Removes every extended attribute of the open file. A clone carries the attributes of
    /// the checkpoint file, which the guest controls.
    static func removeAllAttributes(_ fd: Int32, shown: String, fault: FaultPoint) throws {
        let size = flistxattr(fd, nil, 0, 0)
        guard size >= 0 else {
            throw SafeFSError.system(call: "flistxattr", path: shown, errno: errno)
        }
        if size == 0 { return }
        var buffer = [CChar](repeating: 0, count: size)
        let read = flistxattr(fd, &buffer, size, 0)
        guard read >= 0 else {
            throw SafeFSError.system(call: "flistxattr", path: shown, errno: errno)
        }
        // Raw bytes, so a name that is not UTF-8 is removed as well.
        let names = buffer.prefix(read).split(separator: 0).map { Array($0) + [0] }
        for name in names {
            try fault.before(.removexattr, shown)
            guard fremovexattr(fd, name, 0) == 0 || errno == ENOATTR else {
                throw SafeFSError.system(call: "fremovexattr", path: shown, errno: errno)
            }
        }
    }
}
