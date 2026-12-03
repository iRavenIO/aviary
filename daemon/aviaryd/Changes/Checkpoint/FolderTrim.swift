import AviaryKit
import AviaryStorage
import Darwin
import Foundation

/// The file work of a run's clean-up (ruling E90): the working copy goes, `staging` goes, and
/// the checkpoint and the baseline are trimmed in place to listed paths. `history-tmp` stays
/// (review L1): a history diff may be using it, and the diff and the start sweep remove it.
///
/// Everything is done relative to descriptors opened without following a link, from the data
/// folder's own `runs/<id>/` down. A link is unlinked, never entered. A folder on another device
/// is not entered. A listed path with `..`, `.`, an empty part, a NUL or a leading `/` is
/// refused before any file goes. Every step is safe to repeat.
enum FolderTrim {
    /// The name the working copy gets before it is removed, so a clean-up cut short is seen and
    /// finished at the next start.
    static let leftoverName = ".cleanup-workspace"

    /// A tree of the names to keep. A node marked `whole` is kept with everything below it; the
    /// other nodes are the folders above a kept path.
    struct KeepTree: Sendable, Equatable {
        var whole = false
        var children: [[UInt8]: KeepTree] = [:]

        mutating func insert(_ parts: ArraySlice<[UInt8]>) {
            guard let first = parts.first else {
                whole = true
                return
            }
            children[FolderTrim.key(first), default: KeepTree()].insert(parts.dropFirst())
        }
    }

    /// The tree of `stored` paths: the `path` text of a change row or a file version, in the
    /// stored form (`/base64:` for a name that is not UTF-8). Throws `invalidState` for a path
    /// that could leave the folder.
    static func keepTree(_ stored: [String]) throws(AviaryError) -> KeepTree {
        var tree = KeepTree()
        for text in stored {
            tree.insert(try components(text)[...])
        }
        return tree
    }

    /// The parts of one stored path, each checked.
    static func components(_ text: String) throws(AviaryError) -> [[UInt8]] {
        let bytes: [UInt8]
        if text.hasPrefix(DiffPath.storedPrefix) {
            guard
                let data = Data(base64Encoded: String(text.dropFirst(DiffPath.storedPrefix.count)))
            else { throw refused(text) }
            bytes = Array(data)
        } else {
            bytes = Array(text.utf8)
        }
        let slash = UInt8(ascii: "/")
        guard !bytes.isEmpty, bytes.count <= RelativePath.maxBytes, !bytes.contains(0),
            bytes.first != slash
        else { throw refused(text) }
        let parts = bytes.split(separator: slash, omittingEmptySubsequences: false).map(Array.init)
        for part in parts {
            guard !part.isEmpty, part.count <= RelativePath.maxPartBytes,
                part != [UInt8(ascii: ".")], part != [UInt8(ascii: "."), UInt8(ascii: ".")]
            else { throw refused(text) }
        }
        return parts
    }

    /// The key a name is compared by. APFS compares names without regard to Unicode form, and
    /// often without regard to case; the key folds both (NFC, then full case folding, review
    /// L7), so a kept name is never removed because it is spelled another way. Folding can only
    /// keep more.
    static func key(_ name: [UInt8]) -> [UInt8] {
        guard let text = String(bytes: name, encoding: .utf8) else { return name }
        let folded = text.precomposedStringWithCanonicalMapping.folding(
            options: [.caseInsensitive], locale: nil)
        return Array(folded.precomposedStringWithCanonicalMapping.utf8)
    }

    private static func refused(_ text: String) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "A change of this run has a path that is not inside the project "
                + "(\(ChangePathDisplay.display(text))). Nothing was cleaned up.")
    }

    // MARK: The run folder

    /// Does the file work of a clean-up in `runs/<run>/`. A missing run folder, workspace,
    /// checkpoint or baseline is fine.
    static func cleanRunFolder(
        data: DataFolder, run: RunID, checkpointKeep: KeepTree, baselineKeep: KeepTree
    ) throws {
        guard let (runFD, device) = try openRunFolder(data: data, run: run) else { return }
        defer { close(runFD) }
        // A clean-up cut short may have left the renamed working copy.
        try RunDelete.removeTree(parent: runFD, name: leftoverName, device: device, depth: 1)
        if renameatx_np(runFD, "workspace", runFD, leftoverName, UInt32(RENAME_EXCL)) != 0,
            errno != ENOENT
        {
            throw failure("workspace", errno)
        }
        try RunDelete.removeTree(parent: runFD, name: leftoverName, device: device, depth: 1)
        try RunDelete.removeTree(parent: runFD, name: "staging", device: device, depth: 1)
        let checkpointsFD = openat(
            runFD, CheckpointFolders.checkpointsName,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if checkpointsFD >= 0 {
            defer { close(checkpointsFD) }
            try trim(parent: checkpointsFD, name: CheckpointFolders.name, keep: checkpointKeep)
        } else if errno != ENOENT {
            throw failure(CheckpointFolders.checkpointsName, errno)
        }
        try trim(parent: runFD, name: "baseline", keep: baselineKeep)
    }

    /// Removes the renamed working copy a clean-up cut short left in `runs/<run>/`, and nothing
    /// else. Returns true when one was there.
    @discardableResult
    static func removeLeftover(data: DataFolder, run: RunID) throws -> Bool {
        guard let (runFD, device) = try openRunFolder(data: data, run: run) else { return false }
        defer { close(runFD) }
        var info = stat()
        guard fstatat(runFD, leftoverName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw failure(leftoverName, errno)
        }
        try RunDelete.removeTree(parent: runFD, name: leftoverName, device: device, depth: 1)
        return true
    }

    /// `runs/<run>/` opened from the data folder without following a link at `runs` or at the
    /// run's folder, with its device; nil when either is missing.
    static func openRunFolder(data: DataFolder, run: RunID) throws -> (Int32, dev_t)? {
        guard run.rawValue == RunIDPrefix.prefix + run.ulid.string else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        guard let (rootFD, runsFD) = try RunDelete.openRuns(data: data) else { return nil }
        defer {
            close(runsFD)
            close(rootFD)
        }
        let runFD = openat(runsFD, run.rawValue, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard runFD >= 0 else {
            if errno == ENOENT { return nil }
            throw failure("the run folder", errno)
        }
        var info = stat()
        guard fstat(runFD, &info) == 0 else {
            let code = errno
            close(runFD)
            throw failure("the run folder", code)
        }
        return (runFD, info.st_dev)
    }

    // MARK: Failed attempts (review L10)

    /// The file in `runs/<run>/` that counts the run's failed clean-ups, so the start gives up
    /// on a run whose clean-up keeps failing.
    static let failuresName = ".cleanup-failures"

    /// The failed clean-ups counted for the run; 0 when there is no count, or when the name is
    /// not a plain file (a link is never followed).
    static func failedAttempts(data: DataFolder, run: RunID) -> Int {
        guard let (runFD, _) = try? openRunFolder(data: data, run: run) else { return 0 }
        defer { close(runFD) }
        let fd = openat(runFD, failuresName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return 0 }
        var buffer = [UInt8](repeating: 0, count: 16)
        let count = read(fd, &buffer, buffer.count)
        guard count > 0 else { return 0 }
        let text = String(decoding: buffer[..<count], as: UTF8.self)
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// Adds one failed clean-up to the run's count and returns the new count. The count is
    /// written only to a plain file with one link, opened without following a link, so it never
    /// writes through to another file. A count that cannot be written is left as it was.
    @discardableResult
    static func recordFailure(data: DataFolder, run: RunID) -> Int {
        let next = failedAttempts(data: data, run: run) + 1
        guard let (runFD, _) = try? openRunFolder(data: data, run: run) else { return next }
        defer { close(runFD) }
        let fd = openat(
            runFD, failuresName, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return next }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            ftruncate(fd, 0) == 0
        else { return next }
        let bytes = Array("\(next)\n".utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        return next
    }

    // MARK: The trim

    /// Trims the folder `name` below `parent` to `keep`: every entry that is not a kept path or
    /// a folder above one is removed with `RunDelete.removeTree`. A missing folder is fine; a
    /// link or a file at `name` is refused. `afterListing` is for tests: it hears each folder's
    /// path relative to `name` after its entries were listed and before any is handled.
    static func trim(
        parent: Int32, name: String, keep: KeepTree, afterListing: ((String) -> Void)? = nil
    ) throws {
        var parentInfo = stat()
        guard fstat(parent, &parentInfo) == 0 else { throw failure(name, errno) }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw failure(name, errno)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw failure(name, ENOTDIR) }
        guard info.st_dev == parentInfo.st_dev else { throw failure(name, EXDEV) }
        if keep.whole { return }
        let fd = try openFolder(parent, name, expected: info)
        defer { close(fd) }
        try trimInside(
            fd, folder: "", node: keep, device: info.st_dev, depth: 1, afterListing: afterListing)
    }

    private static func trimInside(
        _ fd: Int32, folder: String, node: KeepTree, device: dev_t, depth: Int,
        afterListing: ((String) -> Void)?
    ) throws {
        guard depth <= RunDelete.maxDepth else { throw failure(folder, ELOOP) }
        let names = try list(fd, folder)
        afterListing?(folder)
        // A kept folder the agent made read-only must still lose its other entries; its mode
        // comes back afterwards, so an apply reads the folder as the agent left it. A folder
        // the owner can already write and search is not changed at all (review L5), so a stop
        // or a crash cannot leave it with another mode.
        var own = stat()
        guard fstat(fd, &own) == 0 else { throw failure(folder, errno) }
        let mode = own.st_mode & 0o7777
        let opened = mode & 0o300 != 0o300 && fchmod(fd, mode | 0o700) == 0
        defer { if opened { _ = fchmod(fd, mode) } }
        for entry in names {
            let path = folder.isEmpty ? entry : folder + "/" + entry
            if let child = node.children[key(Array(entry.utf8))] {
                if child.whole { continue }
                var info = stat()
                guard fstatat(fd, entry, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue }
                    throw failure(path, errno)
                }
                if info.st_mode & S_IFMT == S_IFDIR {
                    guard info.st_dev == device else { throw failure(path, EXDEV) }
                    let sub = try openFolder(fd, entry, expected: info)
                    defer { close(sub) }
                    try trimInside(
                        sub, folder: path, node: child, device: device, depth: depth + 1,
                        afterListing: afterListing)
                    continue
                }
                // A file or a link where a kept folder would be holds no kept path.
            }
            try RunDelete.removeTree(parent: fd, name: entry, device: device, depth: depth + 1)
        }
    }

    /// Opens the folder `name` below `parent` without following a link, and checks it is the
    /// folder `expected` describes, so a folder swapped in after the look is not entered.
    private static func openFolder(_ parent: Int32, _ name: String, expected: stat) throws
        -> Int32
    {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure(name, errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == expected.st_dev,
            info.st_ino == expected.st_ino
        else {
            close(fd)
            throw failure(name, EAGAIN)
        }
        return fd
    }

    private static func list(_ fd: Int32, _ folder: String) throws -> [String] {
        let listFD = dup(fd)
        guard listFD >= 0, let dir = fdopendir(listFD) else {
            let code = errno
            if listFD >= 0 { close(listFD) }
            throw failure(folder, code)
        }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    private static func failure(_ what: String, _ code: Int32) -> AviaryError {
        AviaryError(
            .internal,
            message:
                "The run's saved files could not be cleaned up (\(what.isEmpty ? "." : what)): "
                + String(cString: strerror(code)))
    }
}
