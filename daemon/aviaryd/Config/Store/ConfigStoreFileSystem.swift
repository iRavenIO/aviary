import AviaryKit
import Foundation

/// What is at a path, without following a symbolic link at the path itself.
public enum StoreItemKind: Sendable, Equatable {
    /// Nothing is there.
    case missing
    /// A regular file.
    case file
    /// A folder.
    case directory
    /// A symbolic link. The store never follows one.
    case symbolicLink
    /// Anything else: a device, a socket, a pipe, or something that cannot be examined.
    case other
}

/// The steps of an atomic save, in order. A test can make the file system fail at any of them.
public enum AtomicSaveStep: String, Sendable, CaseIterable {
    /// Create the temporary file in the folder of the configuration file, mode 0600.
    case createTemporary
    /// Write the whole text to the temporary file.
    case write
    /// Flush the temporary file to the disk.
    case synchronizeFile
    /// Rename the temporary file over the configuration file.
    case rename
    /// Flush the folder, so the rename itself is on the disk.
    case synchronizeFolder
}

/// The file system as the configuration store sees it: the loader's `ConfigFileSystem` and the
/// operations of an atomic save, none of which follows a symbolic link at the path it is given.
///
/// `ConfigFileSystem` (task 27) has no write, rename or sync operation, so the store adds them
/// here. The store uses the loader's operations only through the loader, which validates the
/// text and finds the other projects.
public protocol ConfigStoreFileSystem: ConfigFileSystem {
    /// What is at `path`; a symbolic link at `path` is reported, not followed.
    func linkKind(atPath path: String) -> StoreItemKind
    /// The bytes of the regular file at `path`. A symbolic link at `path` is not followed: it
    /// is `.unreadable`.
    func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead
    /// Creates one folder at `path` with POSIX `permissions`. Its parent must exist. Fails when
    /// anything, a link included, is already at `path`.
    func makeDirectory(atPath path: String, permissions: Int) throws(AviaryError)
    /// Sets the POSIX permission bits of `path` without following a link at `path`.
    func setPermissionsWithoutFollowingLinks(_ permissions: Int, atPath path: String)
        throws(AviaryError)
    /// Creates an empty file at `path` with POSIX `permissions`. Fails when anything, a link
    /// included, is already at `path`.
    func createExclusiveFile(atPath path: String, permissions: Int) throws(AviaryError)
    /// Writes `data` as the whole content of the existing regular file at `path`.
    func write(_ data: Data, toFileAtPath path: String) throws(AviaryError)
    /// Flushes the file at `path` to the disk.
    func synchronizeFile(atPath path: String) throws(AviaryError)
    /// Renames `source` to `destination` in the same folder, replacing what is at
    /// `destination` (a link there is replaced, not followed).
    func rename(_ source: String, to destination: String) throws(AviaryError)
    /// Flushes the folder at `path` to the disk.
    func synchronizeDirectory(atPath path: String) throws(AviaryError)
    /// Removes the file or link at `path` (not what a link points to). Nothing there is fine.
    func removeFile(atPath path: String) throws(AviaryError)
}

/// The real file system through POSIX calls. Only the daemon and the command use it; tests use
/// a fake or a fresh temporary folder.
public struct LocalConfigStoreFileSystem: ConfigStoreFileSystem {
    private let base = LocalConfigFileSystem()

    /// The real file system.
    public init() {}

    // MARK: ConfigFileSystem

    public func itemKind(atPath path: String) -> FileItemKind { base.itemKind(atPath: path) }

    public func readFile(atPath path: String) -> ConfigFileRead { base.readFile(atPath: path) }

    public func directoryEntries(atPath path: String) -> [String]? {
        base.directoryEntries(atPath: path)
    }

    public func createDirectory(atPath path: String, permissions: Int) throws(AviaryError) {
        try base.createDirectory(atPath: path, permissions: permissions)
    }

    public func permissions(atPath path: String) -> Int? { base.permissions(atPath: path) }

    public func setPermissions(_ permissions: Int, atPath path: String) throws(AviaryError) {
        try base.setPermissions(permissions, atPath: path)
    }

    // MARK: Store operations

    public func linkKind(atPath path: String) -> StoreItemKind {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return errno == ENOENT ? .missing : .other
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        case S_IFLNK: return .symbolicLink
        default: return .other
        }
    }

    public func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead {
        // O_NONBLOCK keeps a pipe at the path from blocking the open; it is refused below.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return .missing }
            if code == ELOOP { return .unreadable(reason: "it is a symbolic link") }
            return .unreadable(reason: Self.describe(code))
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            return .unreadable(reason: Self.describe(errno))
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return .unreadable(reason: "it is not a regular file")
        }
        do {
            return .contents(try handle.readToEnd() ?? Data())
        } catch {
            return .unreadable(reason: (error as NSError).localizedDescription)
        }
    }

    public func makeDirectory(atPath path: String, permissions: Int) throws(AviaryError) {
        guard mkdir(path, mode_t(permissions)) == 0 else {
            throw Self.failure("create the folder", path, errno)
        }
        // mkdir applies the umask; the mode is set again so it is exactly `permissions`.
        try setPermissionsWithoutFollowingLinks(permissions, atPath: path)
    }

    public func setPermissionsWithoutFollowingLinks(_ permissions: Int, atPath path: String)
        throws(AviaryError)
    {
        guard fchmodat(AT_FDCWD, path, mode_t(permissions), AT_SYMLINK_NOFOLLOW) == 0 else {
            throw Self.failure("set the permissions of", path, errno)
        }
    }

    public func createExclusiveFile(atPath path: String, permissions: Int) throws(AviaryError) {
        let descriptor = open(
            path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(permissions))
        guard descriptor >= 0 else { throw Self.failure("create", path, errno) }
        defer { close(descriptor) }
        // open applies the umask; the mode is set again so it is exactly `permissions`.
        guard fchmod(descriptor, mode_t(permissions)) == 0 else {
            throw Self.failure("set the permissions of", path, errno)
        }
    }

    public func write(_ data: Data, toFileAtPath path: String) throws(AviaryError) {
        let descriptor = open(path, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.failure("open", path, errno) }
        defer { close(descriptor) }
        let failure: Int32? = data.withUnsafeBytes { buffer -> Int32? in
            guard let start = buffer.baseAddress else { return nil }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, start + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                offset += written
            }
            return nil
        }
        if let failure { throw Self.failure("write", path, failure) }
    }

    public func synchronizeFile(atPath path: String) throws(AviaryError) {
        try Self.flush(path, flags: O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    }

    public func rename(_ source: String, to destination: String) throws(AviaryError) {
        guard Darwin.rename(source, destination) == 0 else {
            throw Self.failure("rename", source, errno)
        }
    }

    public func synchronizeDirectory(atPath path: String) throws(AviaryError) {
        try Self.flush(path, flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    public func removeFile(atPath path: String) throws(AviaryError) {
        guard unlink(path) == 0 || errno == ENOENT else {
            throw Self.failure("remove", path, errno)
        }
    }

    // MARK: Helpers

    /// Opens `path` with `flags` and flushes it to the disk. `F_FULLFSYNC` asks the drive to
    /// write its cache too; where the file system does not support it, `fsync` is used.
    private static func flush(_ path: String, flags: Int32) throws(AviaryError) {
        let descriptor = open(path, flags)
        guard descriptor >= 0 else { throw failure("open", path, errno) }
        defer { close(descriptor) }
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        guard fsync(descriptor) == 0 else { throw failure("flush", path, errno) }
    }

    private static func describe(_ code: Int32) -> String {
        String(cString: strerror(code))
    }

    private static func failure(_ action: String, _ path: String, _ code: Int32) -> AviaryError {
        AviaryError(.internal, message: "Could not \(action) \(path): \(describe(code)).")
    }
}
