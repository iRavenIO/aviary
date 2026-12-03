import AviaryKit
import CryptoKit
import Darwin
import Foundation

/// What `ShareFileReader` found at a path of the shared folder.
public enum ShareFile: Sendable, Equatable {
    /// A regular file. `Data` is its content when it is text no larger than the cap, else nil.
    /// `hash` is the SHA-256 of the content and `size` its size in bytes.
    case regular(Data?, hash: String, size: Int64)
    /// Nothing is at the path, or a part of it is not a folder.
    case absent
    /// The path was refused, with the reason in words.
    case skipped(String)
}

/// Reads one file of the shared workspace folder (ruling E70). The guest writes this folder, so
/// everything in it is untrusted: the path is walked one part at a time with `openat` and
/// `O_NOFOLLOW`, so no part can be a link, and only a regular file is read.
public enum ShareFileReader {
    /// Flags for every open below the root. `O_NOFOLLOW_ANY` refuses a link in any part (and
    /// replaces `O_NOFOLLOW`, which it can't be combined with), next to the part-by-part walk.
    static let folderFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
    static let fileFlags = O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC

    /// The most bytes of one path that are read: `cap + 1`, to tell "exactly the cap" from
    /// "more than the cap".
    ///
    /// - Parameters:
    ///   - root: the shared workspace folder. It is opened without following a link.
    ///   - relative: the path below `root`, `/` separated, with no `..`, no `.`, no empty part
    ///     and no NUL. Anything else throws.
    ///   - cap: the largest text file whose content is returned.
    public static func read(root: URL, relative: String, cap: Int) throws -> ShareFile {
        let parts = try validatedParts(relative)
        var current = open(
            root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else {
            return outcome(
                forOpenError: errno, what: "the share root", parent: nil, name: root.path)
        }
        defer { Darwin.close(current) }
        for part in parts.dropLast() {
            let next = openat(
                current, part, folderFlags)
            guard next >= 0 else {
                return outcome(forOpenError: errno, what: "a folder", parent: current, name: part)
            }
            Darwin.close(current)
            current = next
        }
        // O_NONBLOCK: a fifo must not block the open. It is refused after fstat.
        let fd = openat(
            current, parts[parts.count - 1], fileFlags)
        guard fd >= 0 else {
            return outcome(
                forOpenError: errno, what: "the file", parent: current, name: parts[parts.count - 1]
            )
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .absent }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return .skipped("not a regular file")
        }
        return try content(of: fd, declaredSize: Int64(info.st_size), cap: cap)
    }

    /// The parts of `relative`, or an error when the path could leave the share. The path is
    /// split by byte, never by `Character`: a Prepend or combining character would otherwise
    /// join a `/` to its neighbour and hide it from every check while the kernel still sees it.
    static func validatedParts(_ relative: String) throws -> [String] {
        let refusal = AviaryError(
            .invalidState, message: "Not a path below the share: \"\(relative)\".")
        guard let parts = bytePartsOrNil(relative) else { throw refusal }
        return parts
    }

    /// The `/` separated parts of `path` split on bytes, or nil when the path is empty,
    /// absolute, holds NUL, an empty part, `.` or `..`, or is longer than the limits of a path.
    static func bytePartsOrNil(_ path: String) -> [String]? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= 4096, !bytes.contains(0),
            bytes[0] != UInt8(ascii: "/")
        else { return nil }
        var parts: [String] = []
        for raw in bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false) {
            if raw.isEmpty || raw.count > 255 || raw.elementsEqual(".".utf8)
                || raw.elementsEqual("..".utf8)
            {
                return nil
            }
            parts.append(String(decoding: raw, as: UTF8.self))
        }
        return parts
    }

    /// `O_DIRECTORY` with `O_NOFOLLOW` reports a link as "not a directory", so a link is told
    /// from a missing part by looking at the entry itself, without following it.
    private static func outcome(
        forOpenError code: Int32, what: String, parent: Int32?, name: String
    ) -> ShareFile {
        switch code {
        case ENOENT:
            return .absent
        case ENOTDIR, ELOOP:
            var info = stat()
            let found =
                if let parent { fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) } else {
                    lstat(name, &info)
                }
            if found == 0, info.st_mode & S_IFMT == S_IFLNK {
                return .skipped("a link in the path")
            }
            return code == ELOOP ? .skipped("a link in the path") : .absent
        default:
            return .skipped("can't open \(what): \(String(cString: strerror(code)))")
        }
    }

    private static func content(of fd: Int32, declaredSize: Int64, cap: Int) throws -> ShareFile {
        let limit = max(cap, 0) + 1
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count < limit {
            let want = min(buffer.count, limit - data.count)
            let count = Darwin.read(fd, &buffer, want)
            if count < 0 {
                if errno == EINTR { continue }
                return .skipped("can't read: \(String(cString: strerror(errno)))")
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        if data.count <= cap {
            let hash = ContentHash.sha256Hex(data)
            let size = Int64(data.count)
            return .regular(looksLikeText(data) ? data : nil, hash: hash, size: size)
        }
        // Spec is silent: the hash of a file above the cap. At most `cap + 1` bytes are read,
        // so the hash covers those bytes and the size the file has now. It changes whenever
        // the size or the first bytes change; an edit of the same size past the first
        // `cap + 1` bytes is not seen.
        let size = max(declaredSize, Int64(data.count))
        let hash = ContentHash.sha256Hex(data + Data("\n\(size)".utf8))
        return .regular(nil, hash: hash, size: size)
    }

    /// Text means valid UTF-8 with no NUL byte.
    static func looksLikeText(_ data: Data) -> Bool {
        !data.contains(0) && String(data: data, encoding: .utf8) != nil
    }
}
