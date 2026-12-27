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
/// `ConfigFileSystem` has no write, rename or sync operation, so the store adds them
/// here. The store reads a file through the loader's `linkKind` and
/// `readFileWithoutFollowingLinks`, the calls the loader itself reads with.
public protocol ConfigStoreFileSystem: ConfigFileSystem {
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

    public func linkKind(atPath path: String) -> StoreItemKind { base.linkKind(atPath: path) }

    public func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead {
        base.readFileWithoutFollowingLinks(atPath: path)
    }

    public func namesIgnoreCase(atPath path: String) -> Bool { base.namesIgnoreCase(atPath: path) }

    // The policy file's checks. Without these the protocol's defaults report
    // nothing, and the daemon's store would never trust the administrator's policy.
    public func ownership(atPath path: String) -> FileOwnership? { base.ownership(atPath: path) }

    public func accessList(atPath path: String) -> AccessListState {
        base.accessList(atPath: path)
    }

    public func readFileWithOwnership(atPath path: String) -> OwnedFileRead {
        base.readFileWithOwnership(atPath: path)
    }

    // MARK: Store operations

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
