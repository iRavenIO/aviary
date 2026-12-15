import AviaryKit
import Darwin
import Foundation

/// The start snapshot of a Direct mount run (spec 9.12 step 4): the project root cloned into
/// `runs/<run-id>/baseline/` with `clonefile(2)`. A record on the Mac only; never shared.
///
/// The clone never follows a link (`CLONE_NOFOLLOW`; links inside the tree are cloned as links).
/// It is skipped, with the reason, when the project is on another volume than the data folder,
/// when the volume cannot clone, or when the project is above `limit` bytes.
public enum DirectSnapshot {
    /// Spec 9.12: above this size the snapshot is skipped.
    public static let defaultLimit: Int64 = 5 * 1024 * 1024 * 1024
    /// The deepest folder the size measure enters.
    static let maxDepth = 100

    public enum Outcome: Sendable, Equatable {
        case taken
        case skipped(String)
    }

    /// Seams for tests: the clone call and the volume of a path.
    struct Calls: Sendable {
        var clone: @Sendable (_ source: String, _ destination: String) -> Int32 = { src, dst in
            clonefile(src, dst, UInt32(CLONE_NOFOLLOW)) == 0 ? 0 : errno
        }
        var device: @Sendable (String) -> dev_t? = { path in
            var info = stat()
            return lstat(path, &info) == 0 ? info.st_dev : nil
        }
    }

    /// Clones `project` to `destination`, which must not exist; its parent is made if needed.
    public static func take(
        project: String, destination: URL, dataRoot: URL, limit: Int64 = defaultLimit
    ) -> Outcome {
        take(
            project: project, destination: destination, dataRoot: dataRoot, limit: limit,
            calls: Calls())
    }

    static func take(
        project: String, destination: URL, dataRoot: URL, limit: Int64, calls: Calls
    ) -> Outcome {
        guard let projectDevice = calls.device(project),
            let dataDevice = calls.device(dataRoot.path)
        else { return .skipped("the project or the data folder could not be read") }
        guard projectDevice == dataDevice else {
            return .skipped("the data folder is on another volume than the project")
        }
        guard measure(project, limit: limit) <= limit else {
            return .skipped("the project is larger than \(limit / (1 << 30)) GB")
        }
        let parent = destination.deletingLastPathComponent().path
        if mkdir(parent, 0o700) != 0 && errno != EEXIST {
            return .skipped(
                "the run folder could not be made (\(String(cString: strerror(errno))))")
        }
        let code = calls.clone(project, destination.path)
        switch code {
        case 0:
            return .taken
        case ENOTSUP, EXDEV, ENOSYS, EINVAL:
            return .skipped("the volume cannot clone files")
        default:
            // A partial clone is removed: a baseline that is not whole would list false changes.
            try? FileManager.default.removeItem(at: destination)
            return .skipped("the clone failed (\(String(cString: strerror(code))))")
        }
    }

    /// The summed size of the files below `path`, links not followed. Stops as soon as the sum
    /// passes `limit` and returns the sum so far (so a result above `limit` means too large).
    static func measure(_ path: String, limit: Int64) -> Int64 {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return 0 }
        var total: Int64 = 0
        walk(fd, depth: 0, total: &total, limit: limit)
        return total
    }

    /// Takes over `fd` (closes it).
    private static func walk(_ fd: Int32, depth: Int, total: inout Int64, limit: Int64) {
        guard let dir = fdopendir(fd) else {
            Darwin.close(fd)
            return
        }
        defer { closedir(dir) }
        while total <= limit, let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                total += Int64(info.st_size)
            case S_IFDIR where depth < maxDepth:
                let child = openat(dirfd(dir), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if child >= 0 { walk(child, depth: depth + 1, total: &total, limit: limit) }
            default:
                break
            }
        }
    }
}
