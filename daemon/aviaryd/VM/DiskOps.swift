import AviaryKit
import CryptoKit
import Darwin
import Foundation

/// Disk operations on image and VM files (root disk, build and run steps).
///
/// Every function works on paths it is given. Nothing here knows where the data folder is.
public enum DiskOps {
    /// Size of one read while hashing: 4 MiB.
    static let hashChunkBytes = 4 * 1024 * 1024

    // MARK: Clone

    /// Clones `source` to `destination` with `clonefile(2)` and `CLONE_NOFOLLOW`. Only a plain file
    /// is cloned; a symlink as `source` is refused. After the clone it clears the immutable flag
    /// and sets mode 0600, because the source is sealed. The source is not changed.
    ///
    /// The destination must not exist. The clone must stay on one volume.
    public static func clone(from source: URL, to destination: URL) throws(AviaryError) {
        let src = source.path
        let dst = destination.path
        // With CLONE_NOFOLLOW the call clones a symlink as a symlink, so refuse anything that is
        // not a plain file first.
        var info = stat()
        guard lstat(src, &info) == 0 else {
            throw failure(errno, "look at \(source.lastPathComponent)")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw AviaryError(
                .invalidState, message: "\(source.lastPathComponent) is not a plain file.")
        }
        guard clonefile(src, dst, UInt32(CLONE_NOFOLLOW)) == 0 else {
            throw failure(errno, "clone \(source.lastPathComponent)")
        }
        do {
            try clearImmutable(dst)
            try setMode(dst, 0o600)
        } catch {
            // A half-prepared clone must not be left behind.
            unlink(dst)
            throw error
        }
    }

    // MARK: Move

    /// Moves a kept VM disk. Both paths must lie inside `dataRoot`, the
    /// source must be a plain file with one name, and the destination must not exist. The
    /// move is one `rename`, so the disk is at one of the two paths at every moment.
    public static func moveDisk(
        from source: URL, to destination: URL, inside dataRoot: URL
    ) throws(AviaryError) {
        guard let root = canonicalRoot(dataRoot), let from = canonicalEntry(source),
            let to = canonicalEntry(destination), isStrictlyInside(from, root),
            isStrictlyInside(to, root)
        else {
            throw AviaryError(
                .invalidState,
                message: "Aviary refused to move a disk that is not inside the data folder.")
        }
        var info = stat()
        guard lstat(from, &info) == 0 else {
            throw AviaryError(.invalidState, message: "There is no disk file to take over.")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw AviaryError(
                .invalidState,
                message: "The kept disk is a link or not a plain file, so it is not used.")
        }
        guard renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 else {
            throw failure(errno, "move \(source.lastPathComponent)")
        }
    }

    // MARK: Grow

    /// Grows a RAW file to `size` bytes, sparsely, and never shrinks it.
    /// The new bytes read as zero and use no disk. A size equal to the current size does
    /// nothing. A smaller size is refused.
    public static func grow(file: URL, to size: UInt64) throws(AviaryError) {
        let fd = open(file.path, O_RDWR | O_NOFOLLOW)
        guard fd >= 0 else { throw failure(errno, "open \(file.lastPathComponent)") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw failure(errno, "read the size of \(file.lastPathComponent)")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw AviaryError(.invalidState, message: "\(file.lastPathComponent) is not a file.")
        }
        guard size <= UInt64(Int64.max) else {
            throw AviaryError(.invalidState, message: "The disk size is too large.")
        }
        let current = UInt64(info.st_size)
        if size < current {
            throw AviaryError(
                .invalidState,
                message: "A disk is never made smaller. \(file.lastPathComponent) is "
                    + "\(current) bytes and the new size is \(size) bytes.")
        }
        if size == current { return }
        guard ftruncate(fd, off_t(size)) == 0 else {
            throw failure(errno, "grow \(file.lastPathComponent)")
        }
    }

    // MARK: Digest

    /// The SHA-256 of a whole file as 64 lowercase hex characters. It reads the file in chunks, so
    /// memory use does not depend on the size. Holes of a sparse file are read as zeros, so the
    /// digest equals `shasum -a 256` of the same file.
    public static func sha256Hex(of file: URL) throws(AviaryError) -> String {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw failure(errno, "open \(file.lastPathComponent)") }
        defer { close(fd) }
        // Do not fill the page cache with a disk that is read once.
        _ = fcntl(fd, F_NOCACHE, 1)
        let buffer = UnsafeMutableRawBufferPointer.allocate(
            byteCount: hashChunkBytes, alignment: 16)
        defer { buffer.deallocate() }
        var hasher = SHA256()
        while true {
            let count = read(fd, buffer.baseAddress, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw failure(errno, "read \(file.lastPathComponent)")
            }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Seal

    /// Seals an image folder: every file in it gets mode 0444 and
    /// `chflags uchg`, then the folder gets mode 0555 and `uchg`. Compute the digest and write the
    /// manifest before this call.
    ///
    /// The folder may hold regular files only. Anything else is refused before any change.
    public static func seal(folder: URL) throws(AviaryError) {
        let files = try regularFiles(in: folder, forSealing: true)
        for file in files {
            try setMode(file.path, 0o444)
            try setImmutable(file.path)
        }
        try setMode(folder.path, 0o555)
        try setImmutable(folder.path)
    }

    /// Reverses `seal`: clears `uchg` and restores owner write access on the folder and its files.
    /// Call it before deleting a sealed folder. A folder that is not sealed is also accepted.
    public static func unseal(folder: URL) throws(AviaryError) {
        try clearImmutable(folder.path)
        try setMode(folder.path, 0o700)
        for file in try entries(in: folder) {
            var info = stat()
            guard lstat(file.path, &info) == 0 else {
                throw failure(errno, "look at \(file.lastPathComponent)")
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            try clearImmutable(file.path)
            try setMode(file.path, 0o600)
        }
    }

    // MARK: Delete

    /// Deletes a VM or image folder, sealed or not (VM disks, retention). It unseals
    /// first. A folder that does not exist is not an error. A symlink is refused, so a link never
    /// leads a delete outside the data folder.
    /// Deletes a run or VM folder, as `deleteFolder(at:)` does, only when it lies strictly
    /// inside `dataRoot`. The folder's parent is resolved and its
    /// last component is not followed; the data root is resolved. A folder equal to the data
    /// root, outside it, or reached through `..` out of it is refused, whatever runs are live,
    /// so no delete of a run or VM folder can reach a project.
    public static func deleteFolder(at folder: URL, inside dataRoot: URL) throws(AviaryError) {
        guard let root = canonicalRoot(dataRoot), let target = canonicalEntry(folder),
            isStrictlyInside(target, root)
        else {
            throw AviaryError(
                .shareRefused,
                message: "Aviary refused to delete \(folder.path): it is not inside the data "
                    + "folder \(dataRoot.path).")
        }
        try deleteFolder(at: URL(fileURLWithPath: target, isDirectory: true))
    }

    /// `realpath` of the data root, or nil when it can't be resolved.
    static func canonicalRoot(_ url: URL) -> String? {
        guard let raw = realpath(url.path, nil) else { return nil }
        defer { free(raw) }
        return String(cString: raw)
    }

    /// The path with its parent resolved and its last component kept as written, so a final
    /// link is not followed. Nil for no last component, `.` or `..`, or a parent that does not
    /// resolve.
    static func canonicalEntry(_ url: URL) -> String? {
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard path.hasPrefix("/"), let slash = path.lastIndex(of: "/") else { return nil }
        let last = String(path[path.index(after: slash)...])
        guard !last.isEmpty, last != ".", last != ".." else { return nil }
        let parentText = String(path[..<slash])
        guard let raw = realpath(parentText.isEmpty ? "/" : parentText, nil) else { return nil }
        defer { free(raw) }
        let parent = String(cString: raw)
        return (parent == "/" ? "" : parent) + "/" + last
    }

    /// True when `path` lies below `root` by whole components and is not `root` itself.
    static func isStrictlyInside(_ path: String, _ root: String) -> Bool {
        let p = path.split(separator: "/")
        let r = root.split(separator: "/")
        return p.count > r.count && Array(p.prefix(r.count)) == r
    }

    public static func deleteFolder(at folder: URL) throws(AviaryError) {
        var info = stat()
        guard lstat(folder.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw failure(errno, "look at \(folder.lastPathComponent)")
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw AviaryError(
                .invalidState, message: "\(folder.lastPathComponent) is not a folder.")
        }
        try ProtectedRoots.shared.refuseDelete(folder)
        try unseal(folder: folder)
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            throw AviaryError(
                .internal,
                message:
                    "Could not delete \(folder.lastPathComponent): \(error.localizedDescription)"
            )
        }
    }

    // MARK: Helpers

    private static func entries(in folder: URL) throws(AviaryError) -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [])
        } catch {
            throw AviaryError(
                .internal,
                message: "Could not list \(folder.lastPathComponent): \(error.localizedDescription)"
            )
        }
    }

    private static func regularFiles(in folder: URL, forSealing: Bool) throws(AviaryError) -> [URL]
    {
        var result: [URL] = []
        for entry in try entries(in: folder) {
            var info = stat()
            guard lstat(entry.path, &info) == 0 else {
                throw failure(errno, "look at \(entry.lastPathComponent)")
            }
            guard (info.st_mode & S_IFMT) == S_IFREG else {
                throw AviaryError(
                    .invalidState,
                    message: "\(entry.lastPathComponent) is not a plain file, so the folder "
                        + "cannot be sealed.")
            }
            result.append(entry)
        }
        return result
    }

    private static func setMode(_ path: String, _ mode: mode_t) throws(AviaryError) {
        guard chmod(path, mode) == 0 else {
            throw failure(errno, "set the mode of \((path as NSString).lastPathComponent)")
        }
    }

    private static func setImmutable(_ path: String) throws(AviaryError) {
        let flags = try currentFlags(path)
        guard chflags(path, flags | UInt32(UF_IMMUTABLE)) == 0 else {
            throw failure(errno, "lock \((path as NSString).lastPathComponent)")
        }
    }

    private static func clearImmutable(_ path: String) throws(AviaryError) {
        let flags = try currentFlags(path)
        if flags & UInt32(UF_IMMUTABLE) == 0 { return }
        guard chflags(path, flags & ~UInt32(UF_IMMUTABLE)) == 0 else {
            throw failure(errno, "unlock \((path as NSString).lastPathComponent)")
        }
    }

    private static func currentFlags(_ path: String) throws(AviaryError) -> UInt32 {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw failure(errno, "look at \((path as NSString).lastPathComponent)")
        }
        return info.st_flags
    }

    private static func failure(_ code: Int32, _ action: String) -> AviaryError {
        let reason = String(cString: strerror(code))
        let kind: AviaryError.Code
        switch code {
        case ENOENT: kind = .notFound
        case EEXIST: kind = .conflict
        case ENOSPC, EDQUOT: kind = .capacity
        default: kind = .internal
        }
        return AviaryError(kind, message: "Could not \(action): \(reason).")
    }
}
