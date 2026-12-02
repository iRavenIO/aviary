import Darwin
import Foundation

/// Where the bytes of an atomic write come from.
public enum WriteSource {
    /// The content itself.
    case bytes([UInt8])
    /// An open regular file, read from its start; cloned when the volume allows it, otherwise
    /// copied. The caller keeps and closes the descriptor.
    case descriptor(Int32)
}

/// What an atomic write did.
public struct WriteOutcome: Equatable, Sendable {
    /// The content was cloned with `fclonefileat` rather than copied.
    public let cloned: Bool
}

extension ProjectRoot {
    /// Writes a file in one step (H19, 9.8 step 5): a temporary name in the same folder
    /// (`O_CREAT`, `O_EXCL`, `O_NOFOLLOW`), the content, `fchmod` to `mode & 0o777`, `fsync`,
    /// then a rename over the name. The parent folders must exist (see `makeParentFolders`).
    ///
    /// - `replacing`: when false the name must be absent and the rename refuses to replace
    ///   (`RENAME_EXCL`). When true an existing entry must be a regular file with one link.
    ///   Its steps keep the order of H19 (review A2-3): the old file is opened by name with
    ///   `O_NOFOLLOW` and hashed, and a hash other than `expected` throws `changed` before
    ///   anything is written (A2-5). `preserve` then gets it, to copy it to `pre/` with
    ///   `copyOut(_:toFolder:as:expected:fault:)` while it still has its name. Only then does
    ///   the new file take its place with `RENAME_SWAP`; the old file, now under the temporary
    ///   name, is checked on its descriptor (a regular file, one link, the same hash as before)
    ///   and unlinked. On a mismatch or a failure after the swap the two are swapped back, but
    ///   only while the name still holds the new file (A2-2); otherwise, or when the swap back
    ///   fails, the call throws `strandedAside`, which names where the old file is (A2-1).
    ///   When the name is gone at the swap, the write fails with `changed`.
    /// - `tempName`: the temporary name, so the caller can record it in its journal before
    ///   the call. It must have the form of `makeTemporaryName()`; one is made when nil.
    /// - `quarantine`: sets `com.apple.quarantine` on the temporary file by descriptor before
    ///   the rename (AI-7), so the file never shows under its name without it.
    /// - `names`: the folder name cache of the apply (review A-5).
    ///
    /// Any failure before the rename removes the temporary file and leaves the old file as it
    /// was. A name that collides with another one after case folding or normalisation throws
    /// `collision` (AI-6); a path with a `.git` part throws `gitFolder` (review A-4).
    @discardableResult
    public func atomicWrite(
        _ path: RelativePath, from source: WriteSource, mode: mode_t, replacing: Bool,
        expected: String? = nil, preserve: ((RegularFile) throws -> Void)? = nil,
        tempName: String? = nil, quarantine: Bool = false, names: FolderNames? = nil,
        fault: FaultPoint = .none
    ) throws -> WriteOutcome {
        try Self.refuseGit(path)
        let temporary = try Self.temporaryName(tempName)
        let shown = path.description
        let parent = try openParent(path)
        try checkCollision(
            in: parent.fd, name: path.name, folder: path.prefix(path.parts.count - 1),
            names: names)
        var st = stat()
        var reference: String?
        if fstatat(parent.fd, path.name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            guard replacing else { throw SafeFSError.exists(path: shown) }
            switch st.st_mode & S_IFMT {
            case S_IFREG: break
            case S_IFLNK: throw SafeFSError.symlink(part: shown)
            default: throw SafeFSError.notRegular(path: shown)
            }
            guard st.st_nlink == 1 else { throw SafeFSError.hardLinked(path: shown) }
            reference = try checkAndPreserve(
                parent.fd, path: path, expected: expected, preserve: preserve)
        } else if errno != ENOENT {
            throw SafeFSError.system(call: "fstatat", path: shown, errno: errno)
        } else if replacing, expected != nil {
            throw SafeFSError.changed(path: shown)
        }

        var made = false
        do {
            let (file, cloned) = try makeTemporary(
                in: parent.fd, name: temporary, source: source, shown: shown, fault: fault,
                made: &made)
            // The attribute goes on before the final mode, which may have no write bit.
            if quarantine {
                try SafeIO.setQuarantine(file.fd, shown: shown, fault: fault)
            }
            try fault.before(.fchmod, shown)
            guard fchmod(file.fd, mode & 0o777) == 0 else {
                throw SafeFSError.system(call: "fchmod", path: shown, errno: errno)
            }
            try fault.before(.fsync, shown)
            guard fsync(file.fd) == 0 else {
                throw SafeFSError.system(call: "fsync", path: shown, errno: errno)
            }
            try fault.before(.rename, shown)
            if let reference {
                guard
                    renameatx_np(
                        parent.fd, temporary, parent.fd, path.name, UInt32(RENAME_SWAP)) == 0
                else {
                    let code = errno
                    // The old file went away after it was checked and saved.
                    if code == ENOENT { throw SafeFSError.changed(path: shown) }
                    throw Self.renameError(code, shown)
                }
                // The temporary name now holds the old file, which must never be removed
                // unchecked.
                made = false
                try finishSwap(
                    parent.fd, temporary, path: path, ours: file.fd, reference: reference,
                    fault: fault)
            } else {
                try Self.renameNew(parent.fd, temporary, path.name, shown)
                made = false
            }
            names?.added(path.name, in: parent.fd)
            // The rename is done; a failed folder sync does not undo it.
            _ = fsync(parent.fd)
            return WriteOutcome(cloned: cloned)
        } catch {
            if made { unlinkat(parent.fd, temporary, 0) }
            throw error
        }
    }

    /// Opens the existing file at `path` by name with `O_NOFOLLOW`, hashes it, refuses a hash
    /// other than `expected`, and hands it to `preserve`. Returns the hash: the hash the file
    /// must still have once it is moved aside. Nothing has moved yet (H19, review A2-3).
    func checkAndPreserve(
        _ folder: Int32, path: RelativePath, expected: String?,
        preserve: ((RegularFile) throws -> Void)?
    ) throws -> String {
        let file = try Self.openRegular(in: folder, path: path, flags: Self.fileFlags)
        var st = stat()
        guard fstat(file.descriptor.fd, &st) == 0 else {
            throw SafeFSError.system(call: "fstat", path: path.description, errno: errno)
        }
        guard st.st_nlink == 1 else { throw SafeFSError.hardLinked(path: path.description) }
        let hash = try file.sha256()
        if let expected, expected != hash { throw SafeFSError.changed(path: path.description) }
        try preserve?(file)
        return hash
    }

    /// `renameatx_np` with `RENAME_EXCL`: moves the new file to a name that must be absent.
    private static func renameNew(_ folder: Int32, _ from: String, _ to: String, _ shown: String)
        throws
    {
        guard renameatx_np(folder, from, folder, to, UInt32(RENAME_EXCL)) == 0 else {
            throw renameError(errno, shown)
        }
    }

    private static func renameError(_ code: Int32, _ shown: String) -> SafeFSError {
        if code == EEXIST { return .exists(path: shown) }
        if code == EISDIR || code == ENOTDIR { return .notRegular(path: shown) }
        return .system(call: "renameat", path: shown, errno: code)
    }

    /// After the swap: checks the old file now under `aside` against `reference` and unlinks
    /// it. On any failure swaps back and removes the new file, then throws.
    private func finishSwap(
        _ folder: Int32, _ aside: String, path: RelativePath, ours: Int32, reference: String,
        fault: FaultPoint
    ) throws {
        let shown = path.description
        do {
            let old = try Self.openAside(folder, aside, path: path)
            guard try old.sha256() == reference else { throw SafeFSError.changed(path: shown) }
            try fault.before(.unlink, shown)
            guard unlinkat(folder, aside, 0) == 0 else {
                throw SafeFSError.system(call: "unlinkat", path: shown, errno: errno)
            }
        } catch {
            try Self.swapBack(folder, aside, path: path, ours: ours, cause: error)
            throw error
        }
    }

    /// Puts the old file back under its name after a failed replace, then removes the new
    /// file. Swaps only while the name holds the new file this write made (same device and
    /// inode as `ours`, review A2-2); a save by another program stays under the name. Throws
    /// `strandedAside` whenever the old file is left under `aside` (review A2-1).
    private static func swapBack(
        _ folder: Int32, _ aside: String, path: RelativePath, ours: Int32, cause: Error
    ) throws {
        let stranded = SafeFSError.strandedAside(
            path: path.description, aside: aside, cause: SafeFSError.text(cause))
        var mine = stat()
        guard fstat(ours, &mine) == 0 else { throw stranded }
        func holdsOurs(_ name: String) -> Bool {
            var found = stat()
            return fstatat(folder, name, &found, AT_SYMLINK_NOFOLLOW) == 0
                && found.st_dev == mine.st_dev && found.st_ino == mine.st_ino
        }
        guard holdsOurs(path.name) else { throw stranded }
        guard renameatx_np(folder, aside, folder, path.name, UInt32(RENAME_SWAP)) == 0 else {
            throw stranded
        }
        guard holdsOurs(aside) else {
            // Another program changed the name between the check and the swap: undo the swap
            // so its file keeps the name.
            _ = renameatx_np(folder, aside, folder, path.name, UInt32(RENAME_SWAP))
            throw stranded
        }
        unlinkat(folder, aside, 0)
    }

    /// Spec is silent on the temporary name. It is hidden, does not depend on the target name
    /// (so it always fits in 255 bytes) and carries 64 random bits: `.aviary-tmp-` and 16
    /// lowercase hex digits. The executor makes one with this function and records it in its
    /// journal before it passes it to `atomicWrite` or `unlinkFile` (review A2-3).
    public static func makeTemporaryName() -> String {
        String(format: ".aviary-tmp-%016llx", UInt64.random(in: .min ... .max))
    }

    /// True when `name` has the form of `makeTemporaryName()`.
    public static func isTemporaryName(_ name: String) -> Bool {
        let prefix = Array(".aviary-tmp-".utf8)
        let bytes = Array(name.utf8)
        guard bytes.count == prefix.count + 16, bytes.starts(with: prefix) else { return false }
        return bytes.dropFirst(prefix.count).allSatisfy {
            ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
                || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "f"))
        }
    }

    /// `name` when given and well formed, a new name when nil.
    static func temporaryName(_ name: String?) throws -> String {
        guard let name else { return makeTemporaryName() }
        guard isTemporaryName(name) else {
            throw SafeFSError.invalidPath(
                reason: "the temporary name is not .aviary-tmp- and 16 lowercase hex digits")
        }
        return name
    }

    /// Creates the temporary file: a clone of a descriptor source when possible, otherwise a
    /// new file filled by `write`. Returns it opened, checked to be a regular file with one
    /// link. A source with bits outside 0777 (setuid, setgid, sticky) is never cloned, so no
    /// file with those bits shows in the project even for a moment (review A-10).
    private func makeTemporary(
        in folder: Int32, name: String, source: WriteSource, shown: String, fault: FaultPoint,
        made: inout Bool
    ) throws -> (Descriptor, Bool) {
        if case .descriptor(let from) = source {
            var st = stat()
            guard fstat(from, &st) == 0 else {
                throw SafeFSError.system(call: "fstat", path: shown, errno: errno)
            }
            guard st.st_mode & S_IFMT == S_IFREG else {
                throw SafeFSError.notRegular(path: shown)
            }
            if st.st_mode & 0o7000 == 0,
                try Self.clone(from, into: folder, name: name, shown: shown, fault: fault)
            {
                made = true
                try fault.before(.reopen, shown)
                let file = try Self.openCreated(folder, name, shown: shown)
                // The clone was opened again by name; another program could have put its own
                // file there. Size and content must be the source's (review A-10).
                var copied = stat()
                guard fstat(file.fd, &copied) == 0 else {
                    throw SafeFSError.system(call: "fstat", path: shown, errno: errno)
                }
                guard copied.st_size == st.st_size,
                    try SafeIO.sha256(file.fd, shown: shown) == SafeIO.sha256(from, shown: shown)
                else { throw SafeFSError.changed(path: shown) }
                // The clone has the source's mode; the attribute calls need the owner's write
                // bit, which a read-only source lacks (review A-1).
                try fault.before(.fchmod, shown)
                guard fchmod(file.fd, 0o600) == 0 else {
                    throw SafeFSError.system(call: "fchmod", path: shown, errno: errno)
                }
                try SafeIO.removeAllAttributes(file.fd, shown: shown, fault: fault)
                return (file, true)
            }
        }
        try fault.before(.createTemporary, shown)
        let fd = openat(
            folder, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC,
            mode_t(0o600))
        guard fd >= 0 else {
            throw SafeFSError.system(call: "openat", path: shown, errno: errno)
        }
        made = true
        let file = Descriptor(fd)
        switch source {
        case .bytes(let bytes):
            try bytes.withUnsafeBytes {
                try SafeIO.writeAll(file.fd, $0, shown: shown, fault: fault)
            }
        case .descriptor(let from):
            try SafeIO.copy(from: from, to: file.fd, shown: shown, fault: fault)
        }
        return (file, false)
    }

    /// `fclonefileat` without following a link and without copying the owner. Returns false
    /// when the volume can't clone (`ENOTSUP`, `EXDEV`), so the caller copies instead.
    static func clone(
        _ source: Int32, into folder: Int32, name: String, shown: String, fault: FaultPoint
    ) throws -> Bool {
        do {
            try fault.before(.clone, shown)
            guard
                fclonefileat(source, folder, name, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY))
                    == 0
            else {
                throw SafeFSError.system(call: "fclonefileat", path: shown, errno: errno)
            }
            return true
        } catch SafeFSError.system(_, _, let code) where code == ENOTSUP || code == EXDEV {
            return false
        }
    }

    /// Opens a file this code just created by name, refusing anything that is not a regular
    /// file with exactly one link (a name swapped for a hard link to another file). Read only:
    /// a clone keeps its source's mode, which may have no write bit (review A-1); `fchmod`,
    /// the attribute calls and `fsync` work on a read-only descriptor of one's own file.
    static func openCreated(_ folder: Int32, _ name: String, shown: String) throws -> Descriptor {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw SafeFSError.system(call: "openat", path: shown, errno: errno)
        }
        let file = Descriptor(fd)
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw SafeFSError.system(call: "fstat", path: shown, errno: errno)
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else {
            throw SafeFSError.notRegular(path: shown)
        }
        return file
    }

    // MARK: Undo copy

    /// Copies the regular file at `path` into `folder`, a folder outside the root (the apply's
    /// `pre/` folder, H19), as `name`, then checks that the copy has the same SHA-256 as the
    /// source. Returns that hash. When `expected` is given, the source must have that hash.
    /// `name` must be one part and must not exist yet. On any failure the copy is removed.
    @discardableResult
    public func copyOut(
        _ path: RelativePath, toFolder folder: String, as name: String, expected: String? = nil,
        fault: FaultPoint = .none
    ) throws -> String {
        try Self.refuseGit(path)
        return try copyOut(
            try openRegular(path), toFolder: folder, as: name, expected: expected, fault: fault)
    }

    /// As `copyOut(_:toFolder:as:expected:fault:)`, from a file already open: the file that
    /// `unlinkFile` or `atomicWrite` hands to `preserve`.
    @discardableResult
    public func copyOut(
        _ source: RegularFile, toFolder folder: String, as name: String, expected: String? = nil,
        fault: FaultPoint = .none
    ) throws -> String {
        try Self.refuseGit(source.path)
        let target = try RelativePath(name)
        guard target.parts.count == 1 else {
            throw SafeFSError.invalidPath(reason: "the copy's name has more than one part")
        }
        let shown = source.path.description
        let sourceHash = try source.sha256()
        if let expected, expected != sourceHash { throw SafeFSError.hashMismatch(path: shown) }

        let destinationFd = Darwin.open(folder, Self.folderFlags)
        guard destinationFd >= 0 else {
            throw SafeFSError.system(call: "open", path: folder, errno: errno)
        }
        let destination = Descriptor(destinationFd)
        var made = false
        do {
            let copy: Descriptor
            if try Self.clone(
                source.descriptor.fd, into: destination.fd, name: name, shown: shown, fault: fault)
            {
                made = true
                copy = try Self.openCreated(destination.fd, name, shown: shown)
            } else {
                try fault.before(.createTemporary, shown)
                let fd = openat(
                    destination.fd, name,
                    O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
                guard fd >= 0 else {
                    throw SafeFSError.system(call: "openat", path: shown, errno: errno)
                }
                made = true
                copy = Descriptor(fd)
                try SafeIO.copy(from: source.descriptor.fd, to: copy.fd, shown: shown, fault: fault)
            }
            try fault.before(.fsync, shown)
            guard fsync(copy.fd) == 0 else {
                throw SafeFSError.system(call: "fsync", path: shown, errno: errno)
            }
            guard try SafeIO.sha256(copy.fd, shown: shown) == sourceHash else {
                throw SafeFSError.hashMismatch(path: shown)
            }
            return sourceHash
        } catch {
            if made { unlinkat(destination.fd, name, 0) }
            throw error
        }
    }
}
