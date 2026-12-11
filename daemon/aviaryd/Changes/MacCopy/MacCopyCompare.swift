import Darwin
import Foundation

/// Compares one path of a Mac folder with the same path of the run's baseline copy (ruling L7).
///
/// Every part is opened with `openat` and `O_NOFOLLOW`, so no link is followed: a link is
/// compared by its own text, read with `readlinkat`, and a path below a link counts as absent,
/// as the clone left it. A special file (a pipe, a socket, a device) is never opened; it counts
/// as absent, as the clone leaves it out. Nothing is written.
enum MacCopyCompare {
    /// Files up to this size are compared by content when their time differs (64 MiB).
    static let maxContentBytes = 64 << 20
    static let chunkBytes = 64 << 10
    static let folderFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    static let fileFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC

    /// What one side holds at a path.
    enum Entry: Equatable {
        case absent
        case folder
        case link(String)
        case file(size: Int64, seconds: Int, nanoseconds: Int)
    }

    /// The entry `name` in the open folder `parent`; `.absent` when `parent` is nil.
    static func entry(parent: Int32?, name: String) -> Entry {
        guard let parent else { return .absent }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return .absent }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            return .folder
        case S_IFREG:
            return .file(
                size: Int64(info.st_size), seconds: Int(info.st_mtimespec.tv_sec),
                nanoseconds: Int(info.st_mtimespec.tv_nsec))
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = readlinkat(parent, name, &buffer, Int(PATH_MAX))
            guard count >= 0 else { return .absent }
            let bytes = buffer.prefix(count).map { UInt8(bitPattern: $0) }
            return .link(String(decoding: bytes, as: UTF8.self))
        default:
            // Never read; the clone leaves special files out.
            return .absent
        }
    }

    /// True when the two sides of `name` differ. A folder on either side is not a file
    /// difference: the caller walks it.
    /// Any two parents may be given; `limit` is the largest size compared by content, and a
    /// larger file with another time counts as different.
    static func differs(
        macParent: Int32?, baseParent: Int32?, name: String,
        limit: Int64 = Int64(maxContentBytes)
    ) -> Bool {
        let mac = entry(parent: macParent, name: name)
        let base = entry(parent: baseParent, name: name)
        switch (mac, base) {
        case (.absent, .absent), (.folder, .folder):
            return false
        case (.link(let left), .link(let right)):
            return left != right
        case (
            .file(let size, let seconds, let nanoseconds),
            .file(let baseSize, let baseSeconds, let baseNanoseconds)
        ):
            if size != baseSize { return true }
            if seconds == baseSeconds && nanoseconds == baseNanoseconds { return false }
            if size > limit { return true }
            guard let macParent, let baseParent else { return true }
            return !sameContent(macParent, baseParent, name: name, size: size, limit: limit)
        default:
            return true
        }
    }

    /// Compares two regular files of `size` bytes in chunks, never holding more than one chunk
    /// of each, and stops at the first difference. False when a file cannot be read, is not
    /// a regular file, has another size, or `size` is over `limit`.
    static func sameContent(
        _ macParent: Int32, _ baseParent: Int32, name: String, size: Int64,
        limit: Int64 = Int64(maxContentBytes)
    ) -> Bool {
        guard size <= limit else { return false }
        let left = openat(macParent, name, fileFlags)
        guard left >= 0 else { return false }
        defer { Darwin.close(left) }
        let right = openat(baseParent, name, fileFlags)
        guard right >= 0 else { return false }
        defer { Darwin.close(right) }
        for fd in [left, right] {
            var info = stat()
            // The file may have been swapped for a special file since the check.
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                Int64(info.st_size) == size
            else { return false }
        }
        var one = [UInt8](repeating: 0, count: chunkBytes)
        var two = [UInt8](repeating: 0, count: chunkBytes)
        var remaining = size
        while remaining > 0 {
            let want = Int(min(Int64(chunkBytes), remaining))
            guard readFull(left, &one, want), readFull(right, &two, want) else { return false }
            if !one.prefix(want).elementsEqual(two.prefix(want)) { return false }
            remaining -= Int64(want)
        }
        return true
    }

    /// Reads exactly `count` bytes into `buffer`; false on an error or an early end.
    private static func readFull(_ fd: Int32, _ buffer: inout [UInt8], _ count: Int) -> Bool {
        var done = 0
        while done < count {
            let got = buffer.withUnsafeMutableBytes {
                read(fd, $0.baseAddress! + done, count - done)
            }
            if got < 0 {
                if errno == EINTR { continue }
                return false
            }
            if got == 0 { return false }
            done += got
        }
        return true
    }

    /// Opens the folders of `parts` below `root`, one at a time without following a link, and
    /// returns the descriptor of the last one, or nil when a part is missing, a link or not a
    /// folder. The caller closes a returned descriptor that is not `root`.
    static func openFolder(root: Int32?, parts: ArraySlice<String>) -> Int32? {
        guard let root else { return nil }
        var current = root
        for part in parts {
            let next = openat(current, part, folderFlags)
            if current != root { Darwin.close(current) }
            guard next >= 0 else { return nil }
            current = next
        }
        return current
    }

    /// The names in the open folder `fd`, at most `limit`, without `.` and `..`.
    static func names(in fd: Int32, limit: Int) -> [String] {
        let copy = dup(fd)
        guard copy >= 0 else { return [] }
        guard let dir = fdopendir(copy) else {
            Darwin.close(copy)
            return []
        }
        defer { closedir(dir) }
        // A copy shares the read position of `fd`, which an earlier walk left at the end.
        rewinddir(dir)
        var names: [String] = []
        while names.count < limit, let item = readdir(dir) {
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
}
