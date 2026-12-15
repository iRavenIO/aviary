import AviaryKit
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

    public static let noSnapshotNote = "No start snapshot: the changed files are not listed"
}

/// The changes below `.git` that av-diff never reads (it skips `.git`): `.git/config` and
/// `.git/hooks/**`, which run code on the Mac. Compared by `lstat` only (type, size, time and
/// mode); no file is opened, no link followed, nothing executed.
enum GitSensitiveCompare {
    struct Signature: Equatable {
        var type: mode_t
        var size: Int64
        var seconds: Int
        var nanos: Int
        var mode: mode_t
    }

    static let maxDepth = 8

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
            } else if before.size != sig.size || before.seconds != sig.seconds
                || before.nanos != sig.nanos
            {
                out.append(("modified", path))
            } else if before.mode != sig.mode {
                out.append(("mode-changed", path))
            }
        }
        for path in old.keys where new[path] == nil { out.append(("deleted", path)) }
        return out.sorted { $0.1 < $1.1 }
    }

    private static func signature(_ info: stat) -> Signature {
        Signature(
            type: info.st_mode & S_IFMT, size: Int64(info.st_size),
            seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec,
            mode: info.st_mode & 0o7777)
    }

    private static func entries(root: String) -> [String: Signature] {
        var out: [String: Signature] = [:]
        let rootFD = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard rootFD >= 0 else { return out }
        defer { Darwin.close(rootFD) }
        let gitFD = openat(rootFD, ".git", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard gitFD >= 0 else { return out }
        defer { Darwin.close(gitFD) }
        var info = stat()
        if fstatat(gitFD, "config", &info, AT_SYMLINK_NOFOLLOW) == 0 {
            out[".git/config"] = signature(info)
        }
        let hooksFD = openat(gitFD, "hooks", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if hooksFD >= 0 { walk(hooksFD, prefix: ".git/hooks", depth: 0, into: &out) }
        return out
    }

    /// Takes over `fd`.
    private static func walk(
        _ fd: Int32, prefix: String, depth: Int, into out: inout [String: Signature]
    ) {
        guard let dir = fdopendir(fd) else {
            Darwin.close(fd)
            return
        }
        defer { closedir(dir) }
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let path = prefix + "/" + name
            out[path] = signature(info)
            if info.st_mode & S_IFMT == S_IFDIR, depth < maxDepth {
                let child = openat(dirfd(dir), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if child >= 0 { walk(child, prefix: path, depth: depth + 1, into: &out) }
            }
        }
    }
}
