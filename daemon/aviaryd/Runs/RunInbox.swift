import AviaryKit
import AviaryVM
import Darwin
import Foundation
import Synchronization

/// The inbox of a Running run (ruling I2, amendment C34): files the person hands to the agent,
/// copied into `vms/<vm-id>/share/inbox/`, which the guest sees as `/mnt/share/inbox/`.
///
/// The guest can write anywhere in the share, so nothing in it is trusted. The share folder is
/// opened without following a link, `inbox` is opened from it the same way and every file is
/// created from that folder's descriptor, exclusively and without following a link. So nothing
/// outside `share/inbox` is ever written, even when the guest replaces `inbox` by a link.
///
/// The files come as open handles, never as paths. Only a regular file is taken; it is read
/// from its handle in a bounded loop, so a file that grows while it is copied stops at the
/// limit, and its part is removed. A call that fails removes every file it made.
///
/// The inbox goes with the VM's folder, which the run's end deletes (`RunWorkspaces
/// .discardVMFolder`), and the restart sweep for a folder that was left.
public struct RunFileInbox: Sendable {
    /// The folder's name inside the share.
    public static let folderName = "inbox"

    /// The limits of ruling I2. Tests make them smaller.
    public struct Limits: Sendable {
        public var maxFiles = FileImportLimits.maxFiles
        public var maxFileBytes = FileImportLimits.maxFileBytes
        public var maxInboxBytes = FileImportLimits.maxInboxBytes
        /// Spec is silent: which threshold of ADR 0007 an import keeps. The copy may not bring
        /// the free space below the one that pauses running VMs (2 GB).
        public var minFreeBytes: UInt64 = FreeSpace.pauseBelowBytes
        /// Spec is silent: the most entries the inbox may hold before it is read for its size.
        public var maxEntries = 4096
        /// The size of one read of the copy loop.
        public var chunkBytes = 1 << 20

        public init() {}
    }

    /// One file to copy: the name the person gave and the open handle.
    public struct File: @unchecked Sendable {
        public var name: String
        public var handle: FileHandle

        public init(name: String, handle: FileHandle) {
            self.name = name
            self.handle = handle
        }
    }

    /// `vms/<vm-id>/share/`.
    public let share: URL
    public let limits: Limits
    /// The free bytes of the data folder's volume (ADR 0007).
    public let freeBytes: @Sendable () throws(AviaryError) -> UInt64

    public init(
        share: URL, limits: Limits = Limits(),
        freeBytes: @escaping @Sendable () throws(AviaryError) -> UInt64
    ) {
        self.share = share
        self.limits = limits
        self.freeBytes = freeBytes
    }

    // MARK: Names

    /// The name kept for `given`: its last part, reduced to ASCII letters, digits, `.`, `-` and
    /// `_` (every other character becomes `_`), with no leading `.` or `-`, at most 100
    /// characters. `file` when nothing is left. A counter is put in front when it is stored.
    public static func cleanName(_ given: String) -> String {
        let last =
            given.split(separator: "/", omittingEmptySubsequences: true).last
            .map(String.init) ?? ""
        var kept = ""
        for scalar in last.unicodeScalars {
            let ok =
                (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9") || scalar == "." || scalar == "-"
                || scalar == "_"
            kept.unicodeScalars.append(ok ? scalar : "_")
        }
        while let first = kept.first, first == "." || first == "-" { kept.removeFirst() }
        kept = String(kept.prefix(FileImportLimits.maxNameCharacters))
        return kept.isEmpty ? "file" : kept
    }

    // MARK: Import

    /// Copies `files` into the inbox and returns their guest paths, in order. Blocking: call it
    /// off an actor. Nothing is left behind when it throws.
    public func importFiles(_ files: [File]) throws(AviaryError) -> [String] {
        guard !files.isEmpty else {
            throw AviaryError(.invalidState, message: "No file was given.")
        }
        guard files.count <= limits.maxFiles else {
            throw AviaryError(
                .capacity, message: "At most \(limits.maxFiles) files can be given at once.")
        }
        var sizes: [Int64] = []
        for file in files {
            sizes.append(try Self.checkSource(file, maxBytes: limits.maxFileBytes))
        }
        let shareFD = try Self.openShare(share)
        defer { close(shareFD) }
        let inboxFD = try Self.openInbox(in: shareFD)
        defer { close(inboxFD) }
        // `measure` refuses an inbox past its total, so `used` is at most the limit and the
        // sums below cannot overflow (review finding 1).
        let (entries, used) = try Self.measure(
            inboxFD, maxEntries: limits.maxEntries, maxBytes: limits.maxInboxBytes)
        let total = sizes.reduce(0, +)
        guard total <= limits.maxInboxBytes - used else {
            throw AviaryError(
                .capacity,
                message: "The run's inbox would hold more than "
                    + "\(Self.megabytes(limits.maxInboxBytes)) MB.")
        }
        let free = try freeBytes()
        guard free >= UInt64(total), free - UInt64(total) >= limits.minFreeBytes else {
            throw AviaryError(
                .capacity,
                message: "The Mac has too little free disk space for these files. "
                    + FreeSpace.whatToDelete)
        }

        var made: [String] = []
        var counter = entries + 1
        var budget = limits.maxInboxBytes - used
        do throws(AviaryError) {
            for (file, size) in zip(files, sizes) {
                let (name, out) = try Self.create(
                    in: inboxFD, name: Self.cleanName(file.name), counter: &counter)
                made.append(name)
                // Review finding 4: no more than the size the checks saw, so the free-disk
                // floor holds too.
                let limit = min(size, limits.maxFileBytes, budget)
                let copied = try Self.copy(
                    from: file.handle.fileDescriptor, to: out, limit: limit,
                    chunk: limits.chunkBytes, name: file.name)
                budget -= copied
            }
        } catch {
            for name in made { unlinkat(inboxFD, name, 0) }
            throw error
        }
        return made.map { FileImportLimits.guestFolder + "/" + $0 }
    }

    /// One import at a time in the daemon (review finding 2): the measure, the checks and the
    /// copy of one call are one step, so parallel calls cannot pass the inbox total or the
    /// free-disk floor together.
    static let gate = ImportGate()

    /// `importFiles` on a detached task, so a long copy holds no actor, one call at a time.
    /// `stillRunning` is asked after the copy, inside the same step; when it throws, the files
    /// of this call are removed and its error is thrown (review finding 5).
    public func importFilesDetached(
        _ files: [File],
        stillRunning: @escaping @Sendable () async throws(AviaryError) -> Void = {}
    ) async throws(AviaryError) -> [String] {
        await Self.gate.acquire()
        defer { Self.gate.release() }
        let inbox = self
        let result = await Task.detached { () -> Result<[String], AviaryError> in
            do throws(AviaryError) {
                return .success(try inbox.importFiles(files))
            } catch {
                return .failure(error)
            }
        }.value
        let paths = try result.get()
        do {
            try await stillRunning()
        } catch {
            removeMade(paths)
            throw error
        }
        return paths
    }

    /// Unlinks the files of one call, by their guest paths, through the inbox folder opened
    /// without following a link. A share or inbox that is gone has nothing to remove.
    func removeMade(_ paths: [String]) {
        guard let shareFD = try? Self.openShare(share) else { return }
        defer { close(shareFD) }
        let inboxFD = openat(
            shareFD, Self.folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard inboxFD >= 0 else { return }
        defer { close(inboxFD) }
        let prefix = FileImportLimits.guestFolder + "/"
        for path in paths where path.hasPrefix(prefix) {
            let name = String(path.dropFirst(prefix.count))
            guard !name.isEmpty, !name.contains("/") else { continue }
            unlinkat(inboxFD, name, 0)
        }
    }

    /// The size of a source that is a regular file no larger than `maxBytes`.
    static func checkSource(_ file: File, maxBytes: Int64) throws(AviaryError) -> Int64 {
        var info = stat()
        guard fstat(file.handle.fileDescriptor, &info) == 0 else {
            throw AviaryError(.invalidState, message: "A given file could not be read.")
        }
        let label = cleanName(file.name)
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw AviaryError(
                .invalidState,
                message: "\(label) is not a regular file. A folder, a link or a device cannot "
                    + "be given to a run.")
        }
        guard info.st_size <= maxBytes else {
            throw AviaryError(
                .capacity,
                message: "\(label) is larger than \(megabytes(maxBytes)) MB.")
        }
        return Int64(info.st_size)
    }

    /// Opens `share` as a folder, refusing a link at its last part.
    static func openShare(_ share: URL) throws(AviaryError) -> Int32 {
        let fd = open(share.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw AviaryError(.invalidState, message: "The run's share is not there.")
        }
        return fd
    }

    /// Opens `inbox` below the share's descriptor, making it first when it is not there. A
    /// link, a file or anything but a folder in its place is refused.
    static func openInbox(in shareFD: Int32) throws(AviaryError) -> Int32 {
        if mkdirat(shareFD, folderName, 0o755) == 0 {
            // The mode without the daemon's umask.
            let made = openat(shareFD, folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if made >= 0 { fchmod(made, 0o755) }
            if made >= 0 { return try checkedFolder(made) }
        } else if errno != EEXIST {
            throw AviaryError(
                .internal, message: "The run's inbox could not be made: \(errorText()).")
        }
        let fd = openat(shareFD, folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw AviaryError(
                .invalidState,
                message: "The run's inbox is not a folder. It may have been replaced by a link.")
        }
        return try checkedFolder(fd)
    }

    private static func checkedFolder(_ fd: Int32) throws(AviaryError) -> Int32 {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            close(fd)
            throw AviaryError(.invalidState, message: "The run's inbox is not a folder.")
        }
        return fd
    }

    /// The number of entries in the inbox and the bytes of its regular files. Links are not
    /// followed.
    /// The guest makes these files, so their sizes are not trusted: the sum stops as soon as it
    /// passes `maxBytes` and never overflows (review finding 1), and at most `maxEntries`
    /// entries are read.
    static func measure(
        _ inboxFD: Int32, maxEntries: Int, maxBytes: Int64
    ) throws(AviaryError) -> (Int, Int64) {
        let copy = dup(inboxFD)
        guard copy >= 0, let dir = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            throw AviaryError(.internal, message: "The run's inbox could not be read.")
        }
        defer { closedir(dir) }
        var count = 0
        var bytes: Int64 = 0
        while let entry = readdir(dir) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            count += 1
            guard count <= maxEntries else {
                throw AviaryError(
                    .capacity, message: "The run's inbox holds too many files.")
            }
            var info = stat()
            if fstatat(inboxFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                (info.st_mode & S_IFMT) == S_IFREG
            {
                let size = max(0, Int64(info.st_size))
                guard size <= maxBytes - bytes else {
                    throw AviaryError(
                        .capacity,
                        message: "The run's inbox would hold more than "
                            + "\(megabytes(maxBytes)) MB.")
                }
                bytes += size
            }
        }
        return (count, bytes)
    }

    /// Creates `<counter>-<name>` in the inbox, exclusively and without following a link, mode
    /// 0644. A taken name moves the counter on.
    static func create(
        in inboxFD: Int32, name: String, counter: inout Int
    ) throws(AviaryError) -> (String, Int32) {
        for _ in 0..<10_000 {
            let candidate = "\(counter)-\(name)"
            counter += 1
            let fd = openat(
                inboxFD, candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            if fd >= 0 {
                fchmod(fd, 0o644)
                return (candidate, fd)
            }
            guard errno == EEXIST else {
                throw AviaryError(
                    .internal, message: "A file could not be made in the inbox: \(errorText()).")
            }
        }
        throw AviaryError(.capacity, message: "The run's inbox has no free name left.")
    }

    /// Copies from `source` into `out` (and closes `out`), from the start of the file. Reads at
    /// most `limit + 1` bytes: more than `limit` refuses the file.
    static func copy(
        from source: Int32, to out: Int32, limit: Int64, chunk: Int, name: String
    ) throws(AviaryError) -> Int64 {
        defer { close(out) }
        var buffer = [UInt8](repeating: 0, count: max(1, chunk))
        var offset: Int64 = 0
        while true {
            let want = Int(min(Int64(buffer.count), limit + 1 - offset))
            let got = buffer.withUnsafeMutableBytes { pread(source, $0.baseAddress, want, offset) }
            if got < 0 {
                if errno == EINTR { continue }
                throw AviaryError(
                    .invalidState, message: "\(cleanName(name)) could not be read: \(errorText()).")
            }
            if got == 0 { return offset }
            offset += Int64(got)
            guard offset <= limit else {
                throw AviaryError(
                    .capacity,
                    message: "\(cleanName(name)) grew past the limit while it was copied.")
            }
            var written = 0
            while written < got {
                let n = buffer.withUnsafeBytes {
                    write(out, $0.baseAddress! + written, got - written)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw AviaryError(
                        errno == ENOSPC ? .capacity : .internal,
                        message: "\(cleanName(name)) could not be written: \(errorText()).")
                }
                written += n
            }
        }
    }

    private static func megabytes(_ bytes: Int64) -> Int64 { bytes / 1_000_000 }

    private static func errorText() -> String { String(cString: strerror(errno)) }
}

/// A first-come lock that waits without holding a thread (review finding 2).
final class ImportGate: Sendable {
    private struct State {
        var held = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wait = state.withLock { state -> Bool in
                if state.held {
                    state.waiters.append(continuation)
                    return true
                }
                state.held = true
                return false
            }
            if !wait { continuation.resume() }
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if state.waiters.isEmpty {
                state.held = false
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}
