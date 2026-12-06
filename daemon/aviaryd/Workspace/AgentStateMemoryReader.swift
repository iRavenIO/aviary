import AviaryKit
import Darwin
import Foundation

// Reads an agent's memory out of the sealed state of a project and agent (design C72), with no
// run running. The state stays sealed: the reader reads `state.bin` by descriptor with
// `O_NOFOLLOW`, checks every record and the SHA-256 the same way a restore does, and keeps only
// the entries under the agent's memory paths, in memory. It never writes: no file, no folder,
// no set-aside of a damaged state (unlike `AgentStateStore.load`). No path a guest chose ever
// becomes a path on the Mac. Every byte it returns is untrusted input written by an agent.

/// One memory file read from a sealed state.
public struct AgentStateMemoryFile: Sendable, Equatable {
    /// Relative to the guest home, as the state holds it.
    public let path: String
    /// The size of the whole file in the state.
    public let sizeBytes: UInt64
    /// At most the reader's `maxFileBytes` first bytes of the file.
    public let bytes: Data

    public var truncated: Bool { UInt64(bytes.count) < sizeBytes }

    public init(path: String, sizeBytes: UInt64, bytes: Data) {
        self.path = path
        self.sizeBytes = sizeBytes
        self.bytes = bytes
    }
}

/// The memory of one sealed state.
public struct AgentStateMemory: Sendable, Equatable {
    public let files: [AgentStateMemoryFile]
    public let savedAt: Date
    /// Memory files of the state that were not kept: a path a reply may not carry (a control
    /// character such as ESC) or a file over `maxFiles`.
    public let leftOut: Int

    public init(files: [AgentStateMemoryFile], savedAt: Date, leftOut: Int = 0) {
        self.files = files
        self.savedAt = savedAt
        self.leftOut = leftOut
    }
}

/// The results of earlier reads, keyed by the state file's identity (device, inode, size,
/// modification and change times) and the read's arguments, so the Memory page does not hash a
/// whole state (up to 256 MiB) on every call. A saved state is a new file or a new change time,
/// so it never hits an old entry. Bounded by entries and by kept bytes; the oldest go first.
public final class AgentStateMemoryCache: @unchecked Sendable {
    struct Key: Hashable {
        var device: Int64
        var inode: UInt64
        var size: Int64
        var modified: [Int]
        var changed: [Int]
        var projectID: String
        var agentID: String
        var persist: [String]
        var memoryPaths: [String]
        var only: String?
        var maxFileBytes: Int
        var maxFiles: Int
    }

    public let maxEntries: Int
    public let maxBytes: Int
    private let lock = NSLock()
    private var entries: [Key: (memory: AgentStateMemory, bytes: Int)] = [:]
    private var order: [Key] = []
    private var bytes = 0

    /// Spec is silent: 64 entries and 32 MiB, enough for the rows of one Memory page.
    public init(maxEntries: Int = 64, maxBytes: Int = 32 << 20) {
        self.maxEntries = maxEntries
        self.maxBytes = maxBytes
    }

    private var hitCount = 0

    public var count: Int { lock.withLock { entries.count } }
    /// How many reads the cache answered.
    public var hits: Int { lock.withLock { hitCount } }

    func get(_ key: Key) -> AgentStateMemory? {
        lock.withLock {
            let found = entries[key]?.memory
            if found != nil { hitCount += 1 }
            return found
        }
    }

    func put(_ key: Key, _ memory: AgentStateMemory) {
        let size = memory.files.reduce(0) { $0 + $1.bytes.count + $1.path.utf8.count }
        guard size <= maxBytes, maxEntries > 0 else { return }
        lock.withLock {
            if let old = entries.removeValue(forKey: key) {
                bytes -= old.bytes
                order.removeAll { $0 == key }
            }
            while !order.isEmpty && (order.count >= maxEntries || bytes + size > maxBytes) {
                let first = order.removeFirst()
                bytes -= entries.removeValue(forKey: first)?.bytes ?? 0
            }
            entries[key] = (memory, size)
            order.append(key)
            bytes += size
        }
    }
}

public struct AgentStateMemoryReader: Sendable {
    public let store: AgentStateStore
    /// The most bytes kept of one file. A larger file is cut, never kept whole.
    public var maxFileBytes: Int
    /// The most memory files kept. Spec is silent: the bound of a row of the Memory page.
    public var maxFiles: Int
    /// Earlier results; nil reads every time.
    public let cache: AgentStateMemoryCache?

    public init(
        store: AgentStateStore, maxFileBytes: Int = MemoryLimits.maxTextBytes,
        maxFiles: Int = MemoryLimits.maxFilesPerRow, cache: AgentStateMemoryCache? = nil
    ) {
        self.store = store
        self.maxFileBytes = maxFileBytes
        self.maxFiles = maxFiles
        self.cache = cache
    }

    /// The memory paths of a definition: the `context.files` entries based in the home whose id
    /// names memory, as relative paths. Spec is silent: which entries count as memory. The ids
    /// `user-memory` and `auto-memory` of the shipped definitions do; settings, skills and MCP
    /// files do not.
    public static func memoryPaths(_ files: [(id: String, homeBased: Bool, path: String)])
        -> [String]
    {
        files.filter { $0.homeBased && $0.id.split(separator: "-").contains("memory") }
            .map(\.path)
    }

    /// True when `path` is one of `memoryPaths` or lies below one, and is a Markdown file.
    /// Compared as UTF-8 bytes. Spec is silent: only `.md` files count, so the session
    /// transcripts that share `.claude/projects` with auto memory are never read.
    static func isMemory(_ path: String, memoryPaths: [String]) -> Bool {
        let bytes = Array(path.utf8)
        guard path.hasSuffix(".md"), AgentStatePath.problem(bytes, maxBytes: 1_024) == nil
        else { return false }
        return memoryPaths.contains { entry in
            let prefix = Array(entry.utf8)
            if bytes == prefix { return true }
            return bytes.count > prefix.count && bytes.starts(with: prefix)
                && bytes[prefix.count] == UInt8(ascii: "/")
        }
    }

    /// Reads the memory files of the stored state, or nil when there is none. `only` keeps
    /// one path. Throws when the folder or file is a link, or when the state fails its check:
    /// a bad record, a path with `..` or `/` at its start, a hash that does not match. Writes
    /// nothing.
    public func read(
        projectID: String, agentID: String, persist: [String], memoryPaths: [String],
        only: String? = nil
    ) throws -> AgentStateMemory? {
        guard let dir = try store.openFolder(projectID: projectID, agentID: agentID, create: false)
        else { return nil }
        defer { Darwin.close(dir) }
        let fd = openat(
            dir, AgentStateStore.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ENOENT { return nil }
            if code == ELOOP {
                throw AviaryError(
                    .invalidState, message: "The saved agent state is a link, so it is not read.")
            }
            throw AgentStateStore.failure("cannot open the stored state", code)
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw AviaryError(
                .invalidState, message: "The saved agent state is not a regular file.")
        }
        let key = AgentStateMemoryCache.Key(
            device: Int64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
            modified: [Int(info.st_mtimespec.tv_sec), Int(info.st_mtimespec.tv_nsec)],
            changed: [Int(info.st_ctimespec.tv_sec), Int(info.st_ctimespec.tv_nsec)],
            projectID: projectID, agentID: agentID, persist: persist, memoryPaths: memoryPaths,
            only: only, maxFileBytes: maxFileBytes, maxFiles: maxFiles)
        if let hit = cache?.get(key) { return hit }
        var checker = try AgentStateRecordChecker(persist: persist, limits: store.limits)
        var files: [AgentStateMemoryFile] = []
        var leftOut = 0
        var current: (header: AgentStateFileHeader, bytes: Data, keep: Bool)?
        func close() {
            if let done = current, done.keep {
                files.append(
                    AgentStateMemoryFile(
                        path: done.header.path, sizeBytes: done.header.byteCount,
                        bytes: done.bytes))
            }
            current = nil
        }
        let limit = max(0, maxFileBytes)
        let most = maxFiles
        let summary = try AgentStateStore.parse(fd: fd, checker: &checker, chunkBytes: 64 << 10) {
            event in
            switch event {
            case .file(let header):
                close()
                var wanted =
                    Self.isMemory(header.path, memoryPaths: memoryPaths)
                    && (only == nil || only == header.path)
                // Security: a path the client's decode would refuse (ESC or another control
                // character) is left out and counted, so one agent cannot break the whole reply.
                if wanted, !MemoryLimits.isMemoryPath(header.path) || files.count >= most {
                    wanted = false
                    leftOut += 1
                }
                current = (header, Data(), wanted)
            case .bytes(let data):
                guard var open = current, open.keep, open.bytes.count < limit else { return }
                open.bytes.append(data.prefix(limit - open.bytes.count))
                current = open
            case .end:
                close()
            }
        }
        // Only a state that passed every check, its hash included, gives anything back.
        let memory = AgentStateMemory(files: files, savedAt: summary.savedAt, leftOut: leftOut)
        cache?.put(key, memory)
        return memory
    }
}
