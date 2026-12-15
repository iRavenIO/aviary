import AviaryKit
import CryptoKit
import Darwin
import Foundation

/// One path that changed in a Direct mount run since the start snapshot (spec 9.12).
public struct DirectChange: Sendable, Equatable {
    /// `added`, `modified`, `deleted`, `renamed`, `mode-changed` or `type-changed`.
    public var kind: String
    public var path: String
    /// True when the path matches spec 9.7 or `.git/hooks/**` or `.git/config`: "Can run on
    /// your Mac".
    public var flagged: Bool

    public init(kind: String, path: String, flagged: Bool) {
        self.kind = kind
        self.path = path
        self.flagged = flagged
    }
}

/// The list at the end of a Direct mount run.
public struct DirectChangeList: Sendable, Equatable {
    /// False when there was no start snapshot: the changes are not listed.
    public var snapshot: Bool
    public var changes: [DirectChange]
    /// Why the list is missing or cut, or nil.
    public var note: String?

    public var flagged: [String] { changes.filter(\.flagged).map(\.path) }

    /// Spec 9.12: `direct` with the file count, or `none` when nothing changed. A run with no
    /// list stays `direct`: nothing says that nothing changed.
    public var status: RunChangeStatus {
        snapshot && note == nil && changes.isEmpty ? .none : .direct
    }

    /// The members of `runs.stats.direct`.
    public var json: RecordJSON {
        var members: [String: RecordJSON] = [
            "snapshot": .bool(snapshot), "count": .int(Int64(changes.count)),
            "changes": .array(
                changes.map {
                    .object([
                        "kind": .string($0.kind), "path": .string($0.path),
                        "flagged": .bool($0.flagged),
                    ])
                }),
        ]
        if let note { members["note"] = .string(note) }
        return .object(members)
    }

    /// The lines for the run's summary, which the CLI prints before its result line.
    public var notes: [String] {
        var out: [String] = []
        if let note { out.append(note) }
        guard snapshot else { return out }
        let noun = changes.count == 1 ? "file" : "files"
        out.append("Direct mount: \(changes.count) \(noun) changed since the start snapshot.")
        let risky = flagged
        if !risky.isEmpty {
            let shown = risky.prefix(5).joined(separator: ", ")
            let more = risky.count > 5 ? ", and \(risky.count - 5) more" : ""
            out.append("Can run on your Mac: \(shown)\(more).")
        }
        return out
    }

    /// Names flagged "Can run on your Mac" in a Direct mount run, on top of spec 9.7. Patterns
    /// with a slash match at any depth and ignore case, so nested `.git` folders and `.GIT/hooks`
    /// are covered, and a name that did not exist at the start is flagged when it appears.
    public static let alwaysFlagged = [
        ".git/hooks/**", ".git/config", ".git/config.worktree", ".git/commondir",
        ".git/gitdir", ".git/modules/**", ".git/worktrees/**", ".git/info/**",
        ".lefthook.yml", ".envrc",
    ]

    public static let noSnapshotNote = "No start snapshot: the changed files are not listed"
}

/// The changes below every `.git` that av-diff never reads (it skips `.git`): the files Git
/// trusts and runs code from, `config`, `config.worktree`, `commondir`, `gitdir`, `hooks/**`
/// and `info/**` of the repository, of `modules/**` and of `worktrees/**`, and a `.git` that is a
/// file or a link. It finds every `.git` below the root, at any depth, and matches names with
/// the fold of the default volume (`.GIT`, `.Git/CONFIG`). Files are compared by content
/// hash, so restoring the time hides nothing. No link is followed, nothing is executed.
enum GitSensitiveCompare {
    struct Signature: Equatable {
        var type: mode_t
        var size: Int64
        var mode: mode_t
        /// SHA-256 of a regular file's content, or the target of a link; nil for a folder.
        var digest: String?
    }

    static let maxDepth = 8
    static let maxTreeDepth = 64
    static let maxEntries = 1_000_000
    static let maxHashBytes = 16 << 20

    private static let gitFiles: Set<String> = ["config", "config.worktree", "commondir", "gitdir"]
    private static let gitTrees: Set<String> = ["hooks", "info"]
    private static let gitContainers: Set<String> = ["modules", "worktrees"]

    static func changes(base: String, head: String) -> [(kind: String, path: String)] {
        let old = entries(root: base)
        let new = entries(root: head)
        var out: [(String, String)] = []
        for (path, sig) in new {
            guard let before = old[path] else {
                out.append(("added", path))
                continue
            }
            if before.type != sig.type {
                out.append(("type-changed", path))
            } else if before.size != sig.size || before.digest != sig.digest {
                out.append(("modified", path))
            } else if before.mode != sig.mode {
                out.append(("mode-changed", path))
            }
        }
        for path in old.keys where new[path] == nil { out.append(("deleted", path)) }
        return out.sorted { $0.1 < $1.1 }
    }

    private static func fold(_ name: String) -> String {
        String(decoding: DiffPath.fold(name), as: UTF8.self)
    }

    private static func signature(_ info: stat, at fd: Int32, name: String) -> Signature {
        var digest: String?
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            digest = hashFile(fd, name, size: Int64(info.st_size))
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = readlinkat(fd, name, &buffer, Int(PATH_MAX))
            digest = count >= 0 ? "link:" + String(cString: buffer) : "link:?"
        default:
            break
        }
        return Signature(
            type: info.st_mode & S_IFMT,
            size: info.st_mode & S_IFMT == S_IFDIR ? 0 : Int64(info.st_size),
            mode: info.st_mode & 0o7777, digest: digest)
    }

    private static func hashFile(_ dir: Int32, _ name: String, size: Int64) -> String {
        guard size <= maxHashBytes else { return "big:\(size)" }
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return "unreadable" }
        defer { Darwin.close(fd) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { return "unreadable" }
            if count == 0 { break }
            hasher.update(data: buffer[0..<count])
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func names(_ dir: UnsafeMutablePointer<DIR>) -> [String] {
        var out: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { out.append(name) }
        }
        return out
    }

    private static func entries(root: String) -> [String: Signature] {
        var out: [String: Signature] = [:]
        let rootFD = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard rootFD >= 0 else { return out }
        var budget = maxEntries
        walkTree(rootFD, prefix: "", depth: 0, budget: &budget, into: &out)
        return out
    }

    /// Looks for every `.git` below the root. Takes over `fd`.
    private static func walkTree(
        _ fd: Int32, prefix: String, depth: Int, budget: inout Int,
        into out: inout [String: Signature]
    ) {
        guard let dir = fdopendir(fd) else {
            Darwin.close(fd)
            return
        }
        defer { closedir(dir) }
        for name in names(dir) {
            budget -= 1
            if budget < 0 { return }
            var info = stat()
            guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let path = prefix + name
            if fold(name) == ".git" {
                out[path] = signature(info, at: dirfd(dir), name: name)
                if info.st_mode & S_IFMT == S_IFDIR {
                    let child = openat(dirfd(dir), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    if child >= 0 { gitDir(child, prefix: path, depth: 0, into: &out) }
                }
            } else if info.st_mode & S_IFMT == S_IFDIR, depth < maxTreeDepth {
                let child = openat(dirfd(dir), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if child >= 0 {
                    walkTree(
                        child, prefix: path + "/", depth: depth + 1, budget: &budget, into: &out)
                }
            }
        }
    }

    /// One Git directory: the files and folders Git trusts. Takes over `fd`.
    private static func gitDir(
        _ fd: Int32, prefix: String, depth: Int, into out: inout [String: Signature]
    ) {
        guard let dir = fdopendir(fd) else {
            Darwin.close(fd)
            return
        }
        defer { closedir(dir) }
        for name in names(dir) {
            var info = stat()
            guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let folded = fold(name)
            let path = prefix + "/" + name
            let isDir = info.st_mode & S_IFMT == S_IFDIR
            if gitFiles.contains(folded) {
                out[path] = signature(info, at: dirfd(dir), name: name)
            } else if gitTrees.contains(folded) {
                out[path] = signature(info, at: dirfd(dir), name: name)
                if isDir {
                    let child = openat(dirfd(dir), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                    if child >= 0 { walkAll(child, prefix: path, depth: 0, into: &out) }
                }
            } else if gitContainers.contains(folded), isDir, depth < maxDepth {
                let child = openat(dirfd(dir), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if child >= 0 { container(child, prefix: path, depth: depth + 1, into: &out) }
            }
        }
    }

    /// `modules` or `worktrees`: each folder below is a Git directory. Takes over `fd`.
    private static func container(
        _ fd: Int32, prefix: String, depth: Int, into out: inout [String: Signature]
    ) {
        guard let dir = fdopendir(fd) else {
            Darwin.close(fd)
            return
        }
        defer { closedir(dir) }
        for name in names(dir) {
            var info = stat()
            guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let path = prefix + "/" + name
            guard info.st_mode & S_IFMT == S_IFDIR else {
                out[path] = signature(info, at: dirfd(dir), name: name)
                continue
            }
            let child = openat(dirfd(dir), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if child >= 0 { gitDir(child, prefix: path, depth: depth, into: &out) }
        }
    }

    /// Every entry below a folder. Takes over `fd`.
    private static func walkAll(
        _ fd: Int32, prefix: String, depth: Int, into out: inout [String: Signature]
    ) {
        guard let dir = fdopendir(fd) else {
            Darwin.close(fd)
            return
        }
        defer { closedir(dir) }
        for name in names(dir) {
            var info = stat()
            guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let path = prefix + "/" + name
            out[path] = signature(info, at: dirfd(dir), name: name)
            if info.st_mode & S_IFMT == S_IFDIR, depth < maxDepth {
                let child = openat(dirfd(dir), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if child >= 0 { walkAll(child, prefix: path, depth: depth + 1, into: &out) }
            }
        }
    }
}
