import Darwin
import Foundation

/// Reads of the project for the apply engine. Every read walks from the root descriptor
/// without following a link (H20), through the SafeFS internals.
extension ProjectRoot {
    /// The open descriptor of `folder` ("" is the root), or nil when it is absent, is not a
    /// folder, is a link, or is stored under other bytes.
    func openFolder(_ folder: String) -> Descriptor? {
        if folder.isEmpty { return root }
        guard let inner = try? RelativePath(folder + "/x") else { return nil }
        return try? openParent(inner)
    }

    /// Y at `path` for the planner (H17). A hard-linked or unreadable file is `.other`, so it
    /// is never replaced, deleted or given a new mode (H33). A name stored under other bytes
    /// (another case or form) is `.absent`; the folder listing shows the other name (AI-6).
    func planState(_ path: RelativePath) throws -> PlanPathState {
        switch try presentState(path) {
        case .absent: return .absent
        case .directory: return .directory
        case .file(let hash, let mode): return .file(hash: hash, mode: mode)
        case .other(let link): return link ? .symlink : .other
        }
    }

    enum Present: Equatable {
        case absent
        case directory
        /// Mode masked to the read, write and execute bits (H17).
        case file(hash: String, mode: UInt16)
        /// A link (true), or a special file, a hard-linked file or an unreadable one.
        case other(link: Bool)
    }

    func presentState(_ path: RelativePath) throws -> Present {
        let parent: Descriptor
        do {
            parent = try openParent(path)
        } catch SafeFSError.missing, SafeFSError.symlink, SafeFSError.notAFolder,
            SafeFSError.collision, SafeFSError.crossesMount, SafeFSError.forbidden
        {
            // A folder on the path is not a usable folder: it is observed on its own.
            return .absent
        }
        var st = stat()
        guard fstatat(parent.fd, path.name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT { return .absent }
            throw SafeFSError.system(call: "fstatat", path: path.description, errno: code)
        }
        if let stored = Self.storedName(parent.fd, path.name), stored != Array(path.name.utf8) {
            return .absent
        }
        switch st.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFLNK: return .other(link: true)
        case S_IFREG: break
        default: return .other(link: false)
        }
        guard st.st_nlink == 1 else { return .other(link: false) }
        do {
            let file = try Self.openRegular(in: parent.fd, path: path, flags: Self.fileFlags)
            var now = stat()
            guard fstat(file.descriptor.fd, &now) == 0, now.st_nlink == 1 else {
                return .other(link: false)
            }
            return .file(hash: try file.sha256(), mode: UInt16(file.mode & 0o777))
        } catch SafeFSError.unreadable, SafeFSError.symlink, SafeFSError.notRegular {
            return .other(link: false)
        } catch SafeFSError.missing {
            return .absent
        }
    }

    /// The names in `folder`, or nil when it is not a folder that can be opened.
    func listNames(_ folder: String) throws -> [String]? {
        guard let descriptor = openFolder(folder) else { return nil }
        let listFd = openat(descriptor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard listFd >= 0 else {
            throw SafeFSError.system(call: "openat", path: folder, errno: errno)
        }
        guard let dir = fdopendir(listFd) else {
            let code = errno
            Darwin.close(listFd)
            throw SafeFSError.system(call: "fdopendir", path: folder, errno: code)
        }
        defer { closedir(dir) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 {
                    throw SafeFSError.system(call: "readdir", path: folder, errno: errno)
                }
                return names
            }
            let length = Int(entry.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: &entry.pointee.d_name) { Array($0.prefix(length)) }
            if bytes == [0x2E] || bytes == [0x2E, 0x2E] { continue }
            names.append(String(decoding: bytes, as: UTF8.self))
        }
    }

    /// True when the root's volume supports `RENAME_SWAP` and `RENAME_EXCL` (review A2-7).
    func supportsRenameFlags() -> Bool {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var buffer = [UInt32](repeating: 0, count: 16)
        let result = buffer.withUnsafeMutableBytes {
            fgetattrlist(root.fd, &list, $0.baseAddress!, $0.count, 0)
        }
        guard result == 0 else { return false }
        // Layout: u_int32 length, then vol_capabilities_attr_t: capabilities[4], valid[4].
        let index = Int(VOL_CAPABILITIES_INTERFACES)
        let capabilities = buffer[1 + index]
        let valid = buffer[5 + index]
        let needed = UInt32(VOL_CAP_INT_RENAME_SWAP) | UInt32(VOL_CAP_INT_RENAME_EXCL)
        return valid & needed == needed && capabilities & needed == needed
    }

    /// Free bytes for this user on the root's volume.
    func freeBytes() -> Int64? {
        var info = statfs()
        guard fstatfs(root.fd, &info) == 0 else { return nil }
        return Int64(info.f_bavail) &* Int64(info.f_bsize)
    }

    /// The mode change of H19, guarded: the file must hold `hash` with the bits `from`
    /// before its mode becomes `to`. `quarantine` sets the attribute first (AI-7). The volume
    /// refuses the attribute on a file without the owner write bit, so such a file gets that
    /// bit for the moment, and gets `from` back when the attribute fails (review B-6).
    func guardedSetMode(
        _ path: RelativePath, hash: String, from: UInt16, to: UInt16, quarantine: Bool,
        names: FolderNames, fault: FaultPoint
    ) throws {
        try Self.refuseGit(path)
        let parent = try openParent(path)
        try checkCollision(
            in: parent.fd, name: path.name, folder: path.prefix(path.parts.count - 1),
            names: names)
        let file = try Self.openRegular(in: parent.fd, path: path, flags: Self.fileFlags)
        guard try file.sha256() == hash, UInt16(file.mode & 0o777) == from else {
            throw SafeFSError.changed(path: path.description)
        }
        let widened = quarantine && from & 0o200 == 0
        if widened { try file.setMode(mode_t(from | 0o200), fault: fault) }
        do {
            if quarantine { try file.setQuarantine(fault: fault) }
            try file.setMode(mode_t(to), fault: fault)
        } catch {
            // The file must read as `before` again, so the rollback finds it as it was.
            if widened { try? file.setMode(mode_t(from)) }
            throw error
        }
    }
}

/// Files the engine keeps outside the project: the `pre/` copies.
enum PreFolder {
    static func name(_ seq: Int) -> String { String(seq) }

    /// Opens the copy of operation `seq` and checks it holds `hash`. Nil when it is missing or
    /// does not match.
    static func open(_ folder: URL, seq: Int, hash: String) -> Int32? {
        let fd = Darwin.open(
            folder.appendingPathComponent(name(seq)).path,
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
            (try? SafeIO.sha256(fd, shown: name(seq))) == hash
        else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    /// Removes a copy left by an earlier attempt of the same operation (recovery's Finish).
    static func removeStale(_ folder: URL, seq: Int) {
        unlink(folder.appendingPathComponent(name(seq)).path)
    }

    /// Free bytes on the volume of `folder`.
    static func freeBytes(_ folder: String) -> Int64? {
        var info = statfs()
        guard statfs(folder, &info) == 0 else { return nil }
        return Int64(info.f_bavail) &* Int64(info.f_bsize)
    }

    static func device(_ folder: String) -> UInt64? {
        var st = stat()
        guard stat(folder, &st) == 0 else { return nil }
        return UInt64(bitPattern: Int64(st.st_dev))
    }
}
