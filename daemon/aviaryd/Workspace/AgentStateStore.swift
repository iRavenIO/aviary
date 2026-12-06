import AviaryKit
import CryptoKit
import Darwin
import Foundation

// The saved agent state of one project and one agent (plan ruling T15). It is one file,
// `<storage.root>/projects/<project-id>/agent-state/<agent-id>/state.bin`, mode 0600, written
// to a temporary name beside it and renamed. The Mac never unpacks it: no path a guest chose
// ever becomes a path here. Every open goes by descriptor with `O_NOFOLLOW`.
//
// Stored format, all integers little-endian:
//   magic "AVIARYST" (8 bytes), version u32 = 1
//   file record: tag u8 = 1, path length u32, path (UTF-8), mode u32, byte count u64, bytes
//   end record:  tag u8 = 2, file count u64, byte total u64, saved at i64 (microseconds since
//                1970), then the SHA-256 of every byte before it (32 bytes), then the end of
//                the file.
// Every read checks the magic, the version, every record with `AgentStateRecordChecker`, the
// end record and the SHA-256.

/// What a stored state holds, for the banner and the Info tab.
public struct AgentStateSummary: Sendable, Equatable {
    public let fileCount: Int
    public let totalBytes: UInt64
    public let savedAt: Date

    public init(fileCount: Int, totalBytes: UInt64, savedAt: Date) {
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.savedAt = savedAt
    }

    /// "Saved agent state restored: <size>, saved <time>."
    /// Spec is silent on the formats: the size as Finder writes file sizes, the time as
    /// `yyyy-MM-dd HH:mm` in the given time zone.
    public func bannerLine(timeZone: TimeZone = .current) -> String {
        let size = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: totalBytes), countStyle: .file)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return "Saved agent state restored: \(size), saved \(formatter.string(from: savedAt))."
    }
}

/// One piece of a stored state, in the order it is sent to the guest.
public enum AgentStateEvent: Sendable, Equatable {
    case file(AgentStateFileHeader)
    case bytes(Data)
    case end(count: UInt64, totalBytes: UInt64)
}

/// The result of looking for a stored state.
public enum AgentStateLoad {
    /// There is no stored state.
    case none
    /// The stored file failed its check. It was renamed `state.bad`; the run starts without
    /// state and shows the warning.
    case damaged(warning: String)
    /// A checked state, ready to send.
    case ready(AgentStateSnapshot)
}

/// The store of saved agent states below the data folder.
public struct AgentStateStore: Sendable {
    /// The data folder, `storage.root`. Tests pass a temporary folder.
    public let storageRoot: String
    public let limits: AgentStateLimits
    /// Runs in a set-aside between the check of `state.bin` and its rename. Tests use it to
    /// put a save's rename in that place.
    var beforeSetAsideRename: (@Sendable () -> Void)?

    static let fileName = "state.bin"
    static let badName = "state.bad"
    static let temporaryPrefix = "state.bin.tmp-"
    static let magic: [UInt8] = Array("AVIARYST".utf8)
    static let version: UInt32 = 1
    static let fileTag: UInt8 = 1
    static let endTag: UInt8 = 2

    public init(storageRoot: String, limits: AgentStateLimits = .standard) {
        self.storageRoot = storageRoot
        self.limits = limits
    }

    /// Looks for the stored state and checks all of it. A damaged file becomes `state.bad`.
    /// Throws when the folder cannot be opened safely, for example when a part of it is a link.
    public func load(projectID: String, agentID: String, persist: [String]) throws
        -> AgentStateLoad
    {
        guard let dir = try openFolder(projectID: projectID, agentID: agentID, create: false)
        else { return .none }
        defer { Darwin.close(dir) }
        Self.removeLeftovers(dir: dir)
        let fd = openat(dir, Self.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ENOENT { return .none }
            if code == ELOOP {
                return .damaged(warning: setAside(dir: dir, reason: "it is a link"))
            }
            throw Self.failure("cannot open the stored state", code)
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw Self.failure("cannot read the stored state", code)
        }
        do {
            guard info.st_mode & S_IFMT == S_IFREG else {
                throw Self.damage("it is not a regular file")
            }
            var checker = try AgentStateRecordChecker(persist: persist, limits: limits)
            let summary = try Self.parse(fd: fd, checker: &checker, chunkBytes: 1 << 20) { _ in }
            return .ready(
                AgentStateSnapshot(
                    fd: fd, summary: summary, persist: persist, limits: limits,
                    file: AgentStateFileID(device: info.st_dev, inode: info.st_ino)))
        } catch {
            Darwin.close(fd)
            let reason = (error as? AviaryError)?.message ?? "\(error)"
            return .damaged(warning: setAside(dir: dir, reason: reason, checked: info))
        }
    }

    /// True when a saved state file exists for the project and agent (review L1). It is not
    /// checked here; `load` does that. Never follows a link and never throws.
    public func hasState(projectID: String, agentID: String) -> Bool {
        guard let dir = try? openFolder(projectID: projectID, agentID: agentID, create: false)
        else { return false }
        defer { Darwin.close(dir) }
        var info = stat()
        guard fstatat(dir, Self.fileName, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFREG
    }

    /// Sets the stored state aside as `state.bad` after the guest answered that it could not
    /// restore it (plan ruling T17, D-1), so later runs start without it and save again.
    /// `file` names the file the run loaded: a newer state that another run saved meanwhile is
    /// left alone. Returns the note for the run. Never throws.
    public func setAsideAfterFailedRestore(
        projectID: String, agentID: String, file: AgentStateFileID, reason: String
    ) -> String {
        let base =
            "The saved agent state was not restored (\(reason)), so the run starts without it."
        let dir: Int32
        do {
            guard let opened = try openFolder(projectID: projectID, agentID: agentID, create: false)
            else { return base + " The stored state is gone." }
            dir = opened
        } catch {
            return base + " The stored state was kept: its folder could not be opened."
        }
        defer { Darwin.close(dir) }
        // Ruling T18, E-2: the check and the rename are one step for a save's rename.
        let failure: String? = Self.exclusively(dir) {
            var now = stat()
            guard fstatat(dir, Self.fileName, &now, AT_SYMLINK_NOFOLLOW) == 0,
                now.st_dev == file.device, now.st_ino == file.inode
            else { return " A newer saved state took its place and is kept." }
            beforeSetAsideRename?()
            if renameat(dir, Self.fileName, dir, Self.badName) != 0 {
                return " It could not be set aside as state.bad: "
                    + "\(String(cString: strerror(errno))). The next run tries it again."
            }
            return nil
        }
        if let failure { return base + failure }
        _ = fsync(dir)
        return base
            + " It was set aside as state.bad. The next run starts without a saved state and "
            + "saves a new one."
    }

    /// Starts a save. The earlier state stays until `finish` renames the new file over it.
    public func beginSave(
        projectID: String, agentID: String, persist: [String], now: Date = Date()
    ) throws -> AgentStateSave {
        let checker = try AgentStateRecordChecker(persist: persist, limits: limits)
        guard let dir = try openFolder(projectID: projectID, agentID: agentID, create: true) else {
            throw AviaryError(.internal, message: "The agent state folder could not be made.")
        }
        Self.removeLeftovers(dir: dir)
        // The save owns `dir` from here and closes it on every path, a failed init included.
        return try AgentStateSave(dir: dir, checker: checker, savedAt: now)
    }

    /// How old a temporary file must be before it counts as left by a crash. A younger one may
    /// belong to a save of another run of the same project that is still going on.
    /// Spec is silent: the age. A save takes at most 60 seconds (plan ruling T15).
    static let leftoverAge: TimeInterval = 600

    /// Deletes the temporary files a crash left in the folder: regular files named
    /// `state.bin.tmp-...` older than `leftoverAge`. Links and folders are left alone. Errors
    /// are ignored; the next open tries again.
    static func removeLeftovers(dir: Int32, now: Date = Date()) {
        let copy = dup(dir)
        guard copy >= 0 else { return }
        guard let stream = fdopendir(copy) else {
            Darwin.close(copy)
            return
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name.hasPrefix(temporaryPrefix) { names.append(name) }
        }
        let limit = now.timeIntervalSince1970 - leftoverAge
        for name in names {
            var info = stat()
            guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                info.st_mode & S_IFMT == S_IFREG, Double(info.st_mtimespec.tv_sec) < limit
            else { continue }
            _ = unlinkat(dir, name, 0)
        }
    }

    /// Removes the temporary files a crash left in every `projects/*/agent-state/*` folder below
    /// `dataRoot`, as `removeLeftovers` does for one folder (plan ruling T16, review C-12).
    /// `serve` calls it once at start. Every open goes by descriptor with `O_NOFOLLOW`, so no
    /// link is followed; a part that is a link or not a folder is skipped. Never throws.
    public static func sweepLeftovers(dataRoot: URL) {
        sweepLeftovers(dataRoot: dataRoot, now: Date())
    }

    static func sweepLeftovers(dataRoot: URL, now: Date) {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let root = dataRoot.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, flags) } ?? -1
        }
        guard root >= 0 else { return }
        defer { Darwin.close(root) }
        let projects = openat(root, "projects", flags)
        guard projects >= 0 else { return }
        defer { Darwin.close(projects) }
        for project in folderNames(projects) {
            let projectDir = openat(projects, project, flags)
            guard projectDir >= 0 else { continue }
            let states = openat(projectDir, "agent-state", flags)
            Darwin.close(projectDir)
            guard states >= 0 else { continue }
            for agent in folderNames(states) {
                let agentDir = openat(states, agent, flags)
                guard agentDir >= 0 else { continue }
                removeLeftovers(dir: agentDir, now: now)
                Darwin.close(agentDir)
            }
            Darwin.close(states)
        }
    }

    /// The names in the folder `dir`, without `.` and `..`. Empty when it cannot be read.
    private static func folderNames(_ dir: Int32) -> [String] {
        let copy = dup(dir)
        guard copy >= 0 else { return [] }
        guard let stream = fdopendir(copy) else {
            Darwin.close(copy)
            return []
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let raw = withUnsafeBytes(of: entry.pointee.d_name) {
                Array($0.prefix(Int(entry.pointee.d_namlen)))
            }
            // A name that is not valid UTF-8 cannot be opened again by a Swift string: skipped.
            guard let name = String(validating: raw, as: UTF8.self), name != ".", name != ".."
            else { continue }
            names.append(name)
        }
        return names
    }

    /// Renames `state.bin` to `state.bad`, replacing an older `state.bad`, and returns the
    /// warning for the run.
    /// When `checked` is given, the file is renamed only while `state.bin` is still that file,
    /// so a good state that another run saved in the meantime is not set aside.
    private func setAside(dir: Int32, reason: String, checked: stat? = nil) -> String {
        let base =
            "The saved agent state could not be used (\(reason)), so the run starts without it."
        // Ruling T18, E-2: the check and the rename are one step for a save's rename.
        let failure: String? = Self.exclusively(dir) {
            if let checked {
                var now = stat()
                guard fstatat(dir, Self.fileName, &now, AT_SYMLINK_NOFOLLOW) == 0,
                    now.st_dev == checked.st_dev, now.st_ino == checked.st_ino
                else { return " A newer saved state took its place." }
            }
            beforeSetAsideRename?()
            if renameat(dir, Self.fileName, dir, Self.badName) != 0 {
                return " It could not be renamed state.bad: \(String(cString: strerror(errno)))."
            }
            return nil
        }
        if let failure { return base + failure }
        _ = fsync(dir)
        return base + " The file was kept as state.bad."
    }

    /// Runs `body` while this process holds an exclusive `flock` on the folder `dir` (plan
    /// ruling T18, E-2). The last rename of a save and the check with rename of a set-aside take
    /// it, so they run one at a time for one project and agent. Each holds only this one lock
    /// and takes no other inside it, so a save and a set-aside cannot wait on each other.
    /// Spec is silent: a folder whose file system refuses `flock` goes on without the lock,
    /// as before, rather than stopping every save.
    static func exclusively<T>(_ dir: Int32, _ body: () -> T) -> T {
        var locked = flock(dir, LOCK_EX) == 0
        while !locked, errno == EINTR { locked = flock(dir, LOCK_EX) == 0 }
        defer { if locked { _ = flock(dir, LOCK_UN) } }
        return body()
    }

    /// Opens `projects/<project-id>/agent-state/<agent-id>` below the data folder, one part at
    /// a time with `O_NOFOLLOW`. Returns nil when a part is missing and `create` is false.
    func openFolder(projectID: String, agentID: String, create: Bool) throws -> Int32? {
        for (label, value) in [("project id", projectID), ("agent id", agentID)] {
            guard Self.isPlainName(value) else {
                throw AviaryError(
                    .internal, message: "The \(label) is not a plain name, so no state is kept.")
            }
        }
        var fd = Darwin.open(storageRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { throw Self.failure("cannot open the data folder", errno) }
        for part in ["projects", projectID, "agent-state", agentID] {
            var next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT {
                if !create {
                    Darwin.close(fd)
                    return nil
                }
                if mkdirat(fd, part, 0o700) != 0, errno != EEXIST {
                    let code = errno
                    Darwin.close(fd)
                    throw Self.failure("cannot make the folder \(part)", code)
                }
                next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            let code = errno
            Darwin.close(fd)
            if next < 0 {
                if code == ELOOP || code == ENOTDIR {
                    throw AviaryError(
                        .invalidState,
                        message:
                            "The agent state folder part \(part) is a link or not a folder, so it is not used."
                    )
                }
                throw Self.failure("cannot open the folder \(part)", code)
            }
            fd = next
        }
        return fd
    }

    /// A single path part of letters, digits, `.`, `_` and `-`, not `.` or `..`.
    static func isPlainName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, name != ".", name != ".." else { return false }
        return name.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-")
        }
    }

    /// Reads a whole stored file from the start, checks it, and sends each piece to `emit`.
    static func parse(
        fd: Int32, checker: inout AgentStateRecordChecker, chunkBytes: Int,
        emit: (AgentStateEvent) throws -> Void
    ) throws -> AgentStateSummary {
        var reader = StoredReader(fd: fd)
        guard try reader.take(magic.count) == magic else { throw damage("the header is wrong") }
        guard try reader.u32() == version else { throw damage("the format version is not known") }
        while true {
            let tag = try reader.take(1)[0]
            if tag == fileTag {
                let pathLength = Int(try reader.u32())
                guard pathLength <= checker.limits.maxPathBytes else {
                    throw damage("a path is too long")
                }
                guard let path = String(validating: try reader.take(pathLength), as: UTF8.self)
                else { throw damage("a path is not UTF-8") }
                let header = AgentStateFileHeader(
                    path: path, mode: try reader.u32(), byteCount: try reader.u64())
                try checker.file(header)
                try emit(.file(header))
                var left = header.byteCount
                while left > 0 {
                    let count = Int(min(left, UInt64(chunkBytes)))
                    let bytes = try reader.take(count)
                    try checker.bytes(count)
                    try emit(.bytes(Data(bytes)))
                    left -= UInt64(count)
                }
            } else if tag == endTag {
                let count = try reader.u64()
                let total = try reader.u64()
                let savedAt = Int64(bitPattern: try reader.u64())
                try checker.end(count: count, totalBytes: total)
                let digest = Array(reader.hasher.finalize())
                guard try reader.takeUnhashed(32) == digest else {
                    throw damage("its checksum does not match")
                }
                guard try reader.atEnd() else { throw damage("bytes follow the end record") }
                try emit(.end(count: count, totalBytes: total))
                return AgentStateSummary(
                    fileCount: Int(count), totalBytes: total,
                    savedAt: Date(timeIntervalSince1970: Double(savedAt) / 1_000_000))
            } else {
                throw damage("a record has an unknown kind")
            }
        }
    }

    static func damage(_ reason: String) -> AviaryError {
        AviaryError(.invalidState, message: "the stored file is damaged: \(reason)")
    }

    static func failure(_ what: String, _ code: Int32) -> AviaryError {
        AviaryError(
            .internal, message: "Saved agent state: \(what): \(String(cString: strerror(code))).")
    }
}

/// Reads a stored file by `pread` from offset 0 and hashes what it reads.
struct StoredReader {
    let fd: Int32
    var offset: off_t = 0
    var hasher = SHA256()

    init(fd: Int32) { self.fd = fd }

    /// Exactly `count` bytes, hashed. A short file is damage.
    mutating func take(_ count: Int) throws -> [UInt8] {
        let bytes = try takeUnhashed(count)
        hasher.update(data: bytes)
        return bytes
    }

    mutating func takeUnhashed(_ count: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let got = out.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress! + done, count - done, offset + off_t(done))
            }
            if got < 0 {
                if errno == EINTR { continue }
                throw AgentStateStore.damage("it cannot be read")
            }
            if got == 0 { throw AgentStateStore.damage("it ends too early") }
            done += got
        }
        offset += off_t(count)
        return out
    }

    mutating func atEnd() throws -> Bool {
        var one: UInt8 = 0
        return pread(fd, &one, 1, offset) == 0
    }

    mutating func u32() throws -> UInt32 {
        try take(4).reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func u64() throws -> UInt64 {
        try take(8).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// Which file a snapshot was read from: its device and inode.
public struct AgentStateFileID: Sendable, Equatable {
    public let device: dev_t
    public let inode: ino_t

    public init(device: dev_t, inode: ino_t) {
        self.device = device
        self.inode = inode
    }
}

/// A checked stored state, held open by descriptor so a later save that renames a new file in
/// does not change what is sent.
public final class AgentStateSnapshot {
    public let summary: AgentStateSummary
    /// The file the state was read from.
    public let file: AgentStateFileID
    private var fd: Int32
    private let persist: [String]
    private let limits: AgentStateLimits

    init(
        fd: Int32, summary: AgentStateSummary, persist: [String], limits: AgentStateLimits,
        file: AgentStateFileID
    ) {
        self.fd = fd
        self.file = file
        self.summary = summary
        self.persist = persist
        self.limits = limits
    }

    deinit { close() }

    /// Sends the state again from the start, checked again on the way: each file head, its
    /// bytes in pieces of at most `chunkBytes`, and the end record.
    public func send(chunkBytes: Int = 256 << 10, _ body: (AgentStateEvent) throws -> Void)
        throws
    {
        guard fd >= 0 else {
            throw AviaryError(.invalidState, message: "The saved agent state is closed.")
        }
        var checker = try AgentStateRecordChecker(persist: persist, limits: limits)
        _ = try AgentStateStore.parse(
            fd: fd, checker: &checker, chunkBytes: max(1, chunkBytes), emit: body)
    }

    public func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }
}

/// A save in progress. Records are checked and written to a temporary file beside
/// `state.bin`; `finish` renames it over `state.bin`. Any failure removes the temporary file
/// and leaves the earlier state as it was. Two saves at once: the one that finishes last wins.
public final class AgentStateSave {
    private var dir: Int32
    private var fd: Int32
    private let temporaryName: String
    private var checker: AgentStateRecordChecker
    private var hasher = SHA256()
    private var buffer: [UInt8] = []
    private let savedAt: Date
    private var state = State.open

    private enum State { case open, failed, finished }

    init(dir: Int32, checker: AgentStateRecordChecker, savedAt: Date) throws {
        self.dir = dir
        self.checker = checker
        self.savedAt = savedAt
        temporaryName = AgentStateStore.temporaryPrefix + UUID().uuidString
        fd = openat(
            dir, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd < 0 {
            throw AgentStateStore.failure("cannot make the temporary file", errno)
        }
        do {
            guard fchmod(fd, 0o600) == 0 else {
                throw AgentStateStore.failure("cannot set the mode", errno)
            }
            put(AgentStateStore.magic)
            put32(AgentStateStore.version)
        } catch {
            abandon()
            throw error
        }
    }

    deinit { abandon() }

    /// The head of the next file.
    public func file(_ header: AgentStateFileHeader) throws {
        try step {
            try checker.file(header)
            put([AgentStateStore.fileTag])
            let path = Array(header.path.utf8)
            put32(UInt32(path.count))
            put(path)
            put32(header.mode)
            put64(header.byteCount)
        }
    }

    /// Bytes of the current file.
    public func bytes(_ data: Data) throws {
        try step {
            try checker.bytes(data.count)
            put(Array(data))
        }
    }

    /// The end record. On success the new state replaces the earlier one.
    @discardableResult
    public func finish(count: UInt64, totalBytes: UInt64) throws -> AgentStateSummary {
        try step {
            try checker.end(count: count, totalBytes: totalBytes)
            put([AgentStateStore.endTag])
            put64(count)
            put64(totalBytes)
            put64(UInt64(bitPattern: Int64(savedAt.timeIntervalSince1970 * 1_000_000)))
            let digest = Array(hasher.finalize())
            buffer.append(contentsOf: digest)
            try flush()
            guard fsync(fd) == 0 else { throw AgentStateStore.failure("cannot sync", errno) }
            Darwin.close(fd)
            fd = -1
            // Ruling T18, E-2: never between the check and the rename of a set-aside.
            let code: Int32 = AgentStateStore.exclusively(dir) {
                renameat(dir, temporaryName, dir, AgentStateStore.fileName) == 0 ? 0 : errno
            }
            guard code == 0 else {
                throw AgentStateStore.failure("cannot rename the new state", code)
            }
            _ = fsync(dir)
        }
        state = .finished
        Darwin.close(dir)
        dir = -1
        return AgentStateSummary(
            fileCount: checker.fileCount, totalBytes: checker.totalBytes, savedAt: savedAt)
    }

    /// Drops the save; the earlier state stays.
    public func abandon() {
        if state == .finished { return }
        state = .failed
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        if dir >= 0 {
            _ = unlinkat(dir, temporaryName, 0)
            Darwin.close(dir)
            dir = -1
        }
    }

    private func step(_ body: () throws -> Void) throws {
        guard state == .open else {
            throw AviaryError(.invalidState, message: "The save of the agent state has stopped.")
        }
        do {
            try body()
            if buffer.count >= 1 << 20 { try flush() }
        } catch {
            abandon()
            throw error
        }
    }

    private func put(_ bytes: [UInt8]) {
        hasher.update(data: bytes)
        buffer.append(contentsOf: bytes)
    }

    private func put32(_ value: UInt32) {
        put((0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
    }

    private func put64(_ value: UInt64) {
        put((0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
    }

    private func flush() throws {
        var done = 0
        while done < buffer.count {
            let wrote = buffer.withUnsafeBytes {
                write(fd, $0.baseAddress! + done, buffer.count - done)
            }
            if wrote < 0 {
                if errno == EINTR { continue }
                throw AgentStateStore.failure("cannot write", errno)
            }
            done += wrote
        }
        buffer.removeAll(keepingCapacity: true)
    }
}

/// Finds the agent's session id in the files of a collected state (ruling E81). The names come
/// from the guest, so each is checked: only a path in the agent's layout counts (`Layout`),
/// and only a canonical lowercase UUID is kept. The finder reads no file on disk: it sees
/// only the names and bytes of the collected stream, so a link in the guest cannot lead it
/// anywhere.
///
/// Spec is silent: the stream carries no modification time. A file is "changed" when it is new
/// or its size differs from the state restored at the start of the run. Of several changed
/// files the newest is the one whose last line has the latest `timestamp` (review M2); the
/// agent writes one into every line. When only one file changed it is taken; when several
/// changed and their times can't be told apart, none is taken rather than a guess.
public final class AgentSessionFinder: @unchecked Sendable {
    /// The bytes kept from the end of each changed file: enough for its last lines.
    static let tailBytes = 64 << 10

    private let lock = NSLock()
    private var baseline: [String: UInt64] = [:]
    /// The changed files seen so far: their id and the time of their last line, if any.
    private var changed: [(id: String, time: Date?)] = []
    /// The changed file whose bytes are coming now, and the end of its bytes.
    private var current: String?
    private var tail = Data()
    /// Where the agent keeps its session files.
    public let layout: Layout

    /// Where an agent keeps its session files: the values of a definition's
    /// `launch.sessionLayout` (amendment C59). The raw values are the definition's spelling.
    public enum Layout: String, Sendable, Equatable, CaseIterable {
        /// `.claude/projects/<folder>/<uuid>.jsonl`.
        case claudeProjects = "claude-projects"
        /// `.codex/sessions/<yyyy>/<mm>/<dd>/rollout-<stamp>-<uuid>.jsonl`.
        case codexRollouts = "codex-rollouts"
    }

    public init(layout: Layout = .claudeProjects) {
        self.layout = layout
    }

    /// The longest path a session file may have.
    static let maxPathBytes = 4096

    /// The session id a path names in the Claude Code layout, or nil.
    public static func sessionId(inPath path: String) -> String? {
        sessionId(inPath: path, layout: .claudeProjects)
    }

    /// The session id a path names in `layout`, or nil. The path comes from the guest: a long
    /// path, `..`, an absolute path, a part count other than the layout's and any other id
    /// spelling than a canonical lowercase UUID give nil.
    public static func sessionId(inPath path: String, layout: Layout) -> String? {
        guard path.utf8.count <= maxPathBytes else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        switch layout {
        case .claudeProjects:
            guard parts.count == 4, parts[0] == ".claude", parts[1] == "projects",
                !parts[2].isEmpty, parts[2] != ".", parts[2] != "..",
                parts[3].hasSuffix(".jsonl")
            else { return nil }
            let name = String(parts[3].dropLast(".jsonl".count))
            return AgentSessionId.isValid(name) ? name : nil
        case .codexRollouts:
            guard parts.count == 6, parts[0] == ".codex", parts[1] == "sessions",
                digits(parts[2], count: 4), digits(parts[3], count: 2),
                digits(parts[4], count: 2)
            else { return nil }
            return rolloutId(String(parts[5]))
        }
    }

    /// True when `part` is exactly `count` ASCII digits.
    private static func digits(_ part: Substring, count: Int) -> Bool {
        part.utf8.count == count && part.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    /// The UUID of `rollout-<stamp>-<uuid>.jsonl`, or nil. The stamp is not empty and holds
    /// only `[0-9T:.-]`; the trailing 36 characters are a canonical lowercase UUID.
    private static func rolloutId(_ name: String) -> String? {
        let prefix = "rollout-"
        let suffix = ".jsonl"
        let bytes = Array(name.utf8)
        let fixed = prefix.utf8.count + 1 + AgentSessionId.length + suffix.utf8.count
        guard bytes.count > fixed, name.hasPrefix(prefix), name.hasSuffix(suffix) else {
            return nil
        }
        let body = bytes[prefix.utf8.count..<(bytes.count - suffix.utf8.count)]
        let idStart = body.endIndex - AgentSessionId.length
        guard body[idStart - 1] == UInt8(ascii: "-") else { return nil }
        let stamp = body[body.startIndex..<(idStart - 1)]
        let allowed = Set("0123456789T:.-".utf8)
        guard !stamp.isEmpty, stamp.allSatisfy({ allowed.contains($0) }) else { return nil }
        guard let id = String(bytes: body[idStart...], encoding: .utf8),
            AgentSessionId.isValid(id)
        else { return nil }
        return id
    }

    /// A file of the state that was restored into the guest.
    public func restored(_ header: AgentStateFileHeader) {
        guard Self.sessionId(inPath: header.path, layout: layout) != nil else { return }
        lock.withLock { baseline[header.path] = header.byteCount }
    }

    /// A file of the state collected from the guest.
    public func collected(_ header: AgentStateFileHeader) {
        lock.withLock {
            closeCurrent()
            guard let id = Self.sessionId(inPath: header.path, layout: layout),
                baseline[header.path] != header.byteCount
            else { return }
            current = id
        }
    }

    /// Bytes of the file last given to `collected`. Only the end of a changed session file is
    /// kept.
    public func collectedBytes(_ data: Data) {
        lock.withLock {
            guard current != nil else { return }
            tail.append(data)
            if tail.count > Self.tailBytes { tail = Data(tail.suffix(Self.tailBytes)) }
        }
    }

    /// The session id of the newest changed file, or nil.
    public var sessionId: String? {
        lock.withLock {
            closeCurrent()
            if changed.count == 1 { return changed[0].id }
            let timed = changed.compactMap { item in item.time.map { (item.id, $0) } }
            guard timed.count == changed.count, let newest = timed.map(\.1).max(),
                timed.filter({ $0.1 == newest }).count == 1
            else { return nil }
            return timed.first { $0.1 == newest }?.0
        }
    }

    /// Records the file whose bytes ended. Called with the lock held.
    private func closeCurrent() {
        guard let id = current else { return }
        changed.removeAll { $0.id == id }
        changed.append((id, Self.lastTime(tail)))
        current = nil
        tail = Data()
    }

    /// The `timestamp` of the last line of `tail` that is a JSON object with one, or nil.
    /// The text is guest data: it is parsed as JSON, never run, and only an ISO 8601 time is
    /// taken from it.
    static func lastTime(_ tail: Data) -> Date? {
        let lines = tail.split(separator: UInt8(ascii: "\n"))
        for line in lines.reversed() {
            guard line.first == UInt8(ascii: "{"),
                let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let text = object["timestamp"] as? String, text.utf8.count <= 64
            else { continue }
            return parseTime(text)
        }
        return nil
    }

    static func parseTime(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }
}
