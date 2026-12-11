import AviaryKit
import Darwin
import Foundation

/// Descriptor-relative helpers shared by the workspace engine. No function here follows a link.
enum DirOps {
    /// The most entries one folder may hold when the caller gives no limit.
    static let defaultFolderLimit = 1_000_000
    static let readFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    static let dirFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    static func fail(_ what: String, _ path: String, code: Int32 = errno) -> AviaryError {
        AviaryError(
            .internal, message: "\(what) \(path): \(String(cString: strerror(code))).")
    }

    /// The names in the folder behind `fd`, sorted. `.` and `..` are left out. A name that is
    /// not valid UTF-8 is counted in `unreadable` and left out. Entries are counted while the
    /// folder is read, and a folder with more than `limit` entries is refused (finding L4).
    /// Spec is silent on a limit for one folder: the default is 1,000,000 entries.
    static func names(
        of fd: Int32, unreadable: inout Int, limit: Int = defaultFolderLimit
    ) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0, let dir = fdopendir(copy) else {
            let code = errno
            if copy >= 0 { Darwin.close(copy) }
            throw fail("Can't read the folder", "", code: code)
        }
        defer { closedir(dir) }
        rewinddir(dir)
        var result: [String] = []
        var seen = 0
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(validatingCString: $0)
                }
            }
            if let name, name == "." || name == ".." { continue }
            seen += 1
            guard seen <= limit else {
                throw AviaryError(
                    .capacity,
                    message:
                        "A folder in the project has more than \(limit) entries. "
                        + "Aviary does not copy a project this large."
                )
            }
            guard let name else {
                unreadable += 1
                continue
            }
            result.append(name)
        }
        return result.sorted()
    }

    /// Opens a folder below `parent` without following a link.
    static func openFolder(_ parent: Int32, _ name: String) -> Int32 {
        openat(parent, name, dirFlags)
    }

    /// Removes `name` below `parent` and everything under it. Links are removed, never followed.
    static func removeTree(parent: Int32, name: String, depth: Int = 0) throws {
        var st = stat()
        guard fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw fail("Can't remove", name)
        }
        guard st.st_mode & S_IFMT == S_IFDIR else {
            if unlinkat(parent, name, 0) != 0 && errno != ENOENT {
                throw fail("Can't remove", name)
            }
            return
        }
        guard depth < 512 else {
            throw AviaryError(.internal, message: "Can't remove \(name): the folder is too deep.")
        }
        let fd = openFolder(parent, name)
        guard fd >= 0 else { throw fail("Can't open", name) }
        fchmod(fd, 0o700)
        var skipped = 0
        do {
            for child in try names(of: fd, unreadable: &skipped) {
                try removeTree(parent: fd, name: child, depth: depth + 1)
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        Darwin.close(fd)
        if unlinkat(parent, name, AT_REMOVEDIR) != 0 && errno != ENOENT {
            throw fail("Can't remove", name)
        }
    }
}

/// The walk that makes the baseline and the workspace (spec 9.3, amendment B13, ruling R10).
///
/// It clones file by file with `fclonefileat`, follows no link, recreates links as links, makes
/// folders, skips the VM-local folder names at any depth and skips anything else (sockets,
/// devices, pipes) and counts it. The source is untrusted: every step is relative to an open
/// descriptor, every open uses `O_NOFOLLOW`, and a name that changes type between the listing
/// and the open is refused.
public struct CloneWalk: Sendable {
    /// The folder names of spec 9.4 that stay inside the VM.
    public static let defaultVMLocalNames = [
        "node_modules", ".venv", "venv", "target", ".gradle", "DerivedData", "__pycache__",
        ".pytest_cache",
    ]
    /// The most entries a walk reads (task 9).
    public static let defaultMaxEntries = 200_000
    /// Above this size a copy is refused (spec 9.3 step 2, ruling R10).
    public static let defaultMaxCopyBytes: Int64 = 5 * 1024 * 1024 * 1024
    /// The deepest folder the walk enters. Spec is silent: a bound keeps open descriptors few.
    public static let maxDepth = 100

    /// How files are made.
    public enum Mode: Sendable {
        /// Clone, and copy when the volume cannot clone.
        case automatic
        /// Copy every file. For volumes without clones, and for tests.
        case copyOnly
    }

    /// What a walk did.
    public struct Report: Sendable, Equatable {
        public var files = 0
        public var folders = 0
        public var links = 0
        /// Sockets, devices, pipes and names that are not valid UTF-8.
        public var skippedSpecial = 0
        /// VM-local folders (and links with their names) left out, as relative paths.
        public var skippedVMLocal: [String] = []
        public var bytes: Int64 = 0
        /// True when at least one file was copied because the volume could not clone it.
        public var copied = false

        public init() {}
    }

    public var vmLocalNames: Set<String>
    public var maxEntries: Int
    public var maxCopyBytes: Int64
    public var mode: Mode
    /// Called once, at the first file that has to be copied, with the measured size of the
    /// whole tree, after the copy limit passed. It may throw to refuse the copy. The further
    /// folders use it for their shared limit and the free-space check (review M2).
    public var beforeCopy: (@Sendable (Int64) throws -> Void)?

    public init(
        vmLocalNames: [String] = CloneWalk.defaultVMLocalNames,
        maxEntries: Int = CloneWalk.defaultMaxEntries,
        maxCopyBytes: Int64 = CloneWalk.defaultMaxCopyBytes, mode: Mode = .automatic
    ) {
        self.vmLocalNames = Set(vmLocalNames)
        self.maxEntries = maxEntries
        self.maxCopyBytes = maxCopyBytes
        self.mode = mode
    }

    /// Walks the folder behind `source` into the empty folder behind `destination`.
    public func run(from source: Int32, to destination: Int32) throws -> Report {
        let walker = Walker(config: self, root: source)
        try walker.walk(source: source, destination: destination, relative: "", depth: 0)
        return walker.report
    }

    /// Copies the one entry `name` of the folder behind `source` into the folder behind
    /// `destination`, which must not hold that name. A folder is walked as `run` walks it.
    /// `path` is the entry's relative path, for messages.
    public func copyEntry(
        _ name: String, from source: Int32, to destination: Int32, path: String
    ) throws -> Report {
        let walker = Walker(config: self, root: source)
        try walker.entry(
            source: source, destination: destination, name: name, path: path, depth: 0)
        return walker.report
    }

    private final class Walker {
        let config: CloneWalk
        let root: Int32
        var report = Report()
        var entries = 0
        var copying: Bool
        /// The VM-local names folded to lower case: the default volume ignores case (L5).
        let vmLocal: Set<String>

        init(config: CloneWalk, root: Int32) {
            self.config = config
            vmLocal = Set(config.vmLocalNames.map { $0.lowercased() })
            self.root = root
            copying = false
        }

        func walk(source: Int32, destination: Int32, relative: String, depth: Int) throws {
            guard depth <= CloneWalk.maxDepth else {
                throw AviaryError(
                    .capacity,
                    message:
                        "The project has folders nested more than \(CloneWalk.maxDepth) levels deep, at \(relative)."
                )
            }
            for name in try DirOps.names(
                of: source, unreadable: &report.skippedSpecial, limit: config.maxEntries)
            {
                entries += 1
                guard entries <= config.maxEntries else {
                    throw AviaryError(
                        .capacity,
                        message:
                            "The project has more than \(config.maxEntries) files and folders. Aviary does not copy a project this large."
                    )
                }
                let path = relative.isEmpty ? name : relative + "/" + name
                try entry(
                    source: source, destination: destination, name: name, path: path,
                    depth: depth)
            }
        }

        /// Copies the one entry `name` of `source` into `destination`, as the walk does for
        /// each entry. An entry that is gone is skipped.
        func entry(
            source: Int32, destination: Int32, name: String, path: String, depth: Int
        ) throws {
            var st = stat()
            guard fstatat(source, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return }
                throw DirOps.fail("Can't read", path)
            }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                if vmLocal.contains(name.lowercased()) {
                    report.skippedVMLocal.append(path)
                    return
                }
                try makeFolder(
                    source: source, destination: destination, name: name, path: path,
                    stat: st, depth: depth)
            case S_IFREG:
                try makeFile(
                    source: source, destination: destination, name: name, path: path, stat: st)
            case S_IFLNK:
                if vmLocal.contains(name.lowercased()) {
                    report.skippedVMLocal.append(path)
                    return
                }
                try makeLink(source: source, destination: destination, name: name, path: path)
            default:
                report.skippedSpecial += 1
            }
        }

        private func makeFolder(
            source: Int32, destination: Int32, name: String, path: String, stat st: stat,
            depth: Int
        ) throws {
            let from = DirOps.openFolder(source, name)
            guard from >= 0 else { throw DirOps.fail("Can't open", path) }
            defer { Darwin.close(from) }
            var now = stat()
            guard fstat(from, &now) == 0, now.st_dev == st.st_dev, now.st_ino == st.st_ino else {
                throw AviaryError(.conflict, message: "\(path) changed while it was being copied.")
            }
            guard mkdirat(destination, name, 0o700) == 0 else {
                throw DirOps.fail("Can't make", path)
            }
            let to = DirOps.openFolder(destination, name)
            guard to >= 0 else { throw DirOps.fail("Can't open the copy of", path) }
            defer { Darwin.close(to) }
            report.folders += 1
            try walk(source: from, destination: to, relative: path, depth: depth + 1)
            fchmod(to, st.st_mode & 0o7777)
            var times = [st.st_atimespec, st.st_mtimespec]
            futimens(to, &times)
        }

        private func makeLink(
            source: Int32, destination: Int32, name: String, path: String
        ) throws {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
            let length = readlinkat(source, name, &buffer, buffer.count - 1)
            guard length >= 0 else { throw DirOps.fail("Can't read the link", path) }
            buffer[length] = 0
            guard symlinkat(buffer, destination, name) == 0 else {
                throw DirOps.fail("Can't make the link", path)
            }
            report.links += 1
        }

        private func makeFile(
            source: Int32, destination: Int32, name: String, path: String, stat st: stat
        ) throws {
            let from = openat(source, name, DirOps.readFlags)
            guard from >= 0 else { throw DirOps.fail("Can't open", path) }
            defer { Darwin.close(from) }
            var now = stat()
            guard fstat(from, &now) == 0, now.st_mode & S_IFMT == S_IFREG,
                now.st_dev == st.st_dev, now.st_ino == st.st_ino
            else {
                throw AviaryError(.conflict, message: "\(path) changed while it was being copied.")
            }
            if config.mode == .automatic && !copying {
                if fclonefileat(from, destination, name, UInt32(CLONE_NOFOLLOW)) == 0 {
                    report.files += 1
                    report.bytes += Int64(now.st_size)
                    return
                }
                let code = errno
                guard code == ENOTSUP || code == EXDEV else {
                    throw DirOps.fail("Can't clone", path, code: code)
                }
            }
            try beginCopying()
            try copy(from: from, destination: destination, name: name, path: path, stat: now)
            report.files += 1
            report.bytes += Int64(now.st_size)
            report.copied = true
        }

        /// Called at the first file that has to be copied: measures the whole project once and
        /// refuses above the limit (spec 9.3 step 2).
        private func beginCopying() throws {
            guard !copying else { return }
            copying = true
            var total: Int64 = 0
            var count = 0
            try measure(fd: root, depth: 0, total: &total, count: &count)
            if total > config.maxCopyBytes {
                let size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                let limit = ByteCountFormatter.string(
                    fromByteCount: config.maxCopyBytes, countStyle: .file)
                throw AviaryError(
                    .capacity,
                    message:
                        "The project is \(size) and this volume can't clone files, so Aviary would have to copy it. Copies above \(limit) are not made. Move the data folder to the project's volume."
                )
            }
            try config.beforeCopy?(total)
        }

        private func measure(fd: Int32, depth: Int, total: inout Int64, count: inout Int) throws {
            guard depth <= CloneWalk.maxDepth else { return }
            var ignored = 0
            for name in try DirOps.names(of: fd, unreadable: &ignored, limit: config.maxEntries) {
                count += 1
                guard count <= config.maxEntries else { return }
                var st = stat()
                guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                switch st.st_mode & S_IFMT {
                case S_IFREG: total += Int64(st.st_size)
                case S_IFDIR:
                    if vmLocal.contains(name.lowercased()) { continue }
                    let child = DirOps.openFolder(fd, name)
                    guard child >= 0 else { continue }
                    defer { Darwin.close(child) }
                    try measure(fd: child, depth: depth + 1, total: &total, count: &count)
                default: continue
                }
            }
        }

        private func copy(
            from: Int32, destination: Int32, name: String, path: String, stat st: stat
        ) throws {
            let to = openat(
                destination, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard to >= 0 else { throw DirOps.fail("Can't make", path) }
            defer { Darwin.close(to) }
            let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_XATTR)
            guard fcopyfile(from, to, nil, flags) == 0 else {
                throw DirOps.fail("Can't copy", path)
            }
            fchmod(to, st.st_mode & 0o7777)
            var times = [st.st_atimespec, st.st_mtimespec]
            futimens(to, &times)
        }
    }
}
