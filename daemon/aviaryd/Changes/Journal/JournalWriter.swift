import Darwin
import Foundation

/// The step a `JournalWriter` is about to take. The fault hook receives it.
public enum JournalWriteStep: Equatable, Sendable {
    /// Writing `begin` and every `plan` record.
    case plan
    /// Writing the `done` mark of a sequence number.
    case done(Int)
    case end
    case rollback
    /// Syncing the file to disk.
    case sync
}

/// Writes one apply journal (ruling H21).
///
/// - `init` creates `journal.jsonl` (O_CREAT, O_EXCL, O_NOFOLLOW, mode 0600), writes `begin`
///   and every `plan` record in one write, and syncs, before it returns.
/// - `markDone` appends a `done` mark and syncs at least every `syncEvery` marks.
/// - `finish` and `rollback` append their record and sync; the writer then takes no more.
///
/// Every error is thrown. After a failed write the writer cuts the file back to its last whole
/// record before the next write, so a later `rollback()` still leaves a readable journal. After
/// a failed sync it takes nothing more (`JournalError.writerFailed`).
public final class JournalWriter {
    public typealias FaultHook = (JournalWriteStep) throws -> Void

    public let begin: JournalBegin
    public let operations: [JournalOperation]
    public let syncEvery: Int

    private var fd: Int32
    private let faultHook: FaultHook?
    private var marked: Set<Int> = []
    private var unsyncedMarks = 0
    /// Length of the file up to its last whole record.
    private var goodLength: off_t = 0
    /// A write failed after `goodLength`; cut back before the next write.
    private var dirty = false
    private var failed = false
    private var closed = false

    /// Creates the journal in `folder` and writes the plan.
    public init(
        folder: URL, begin: JournalBegin, operations: [JournalOperation], syncEvery: Int = 64,
        faultHook: FaultHook? = nil
    ) throws {
        guard begin.count == operations.count else {
            throw JournalError.invalidRecord("count does not match the operations")
        }
        for (index, op) in operations.enumerated() where op.seq != index {
            throw JournalError.invalidRecord("sequence number \(op.seq) at position \(index)")
        }
        try JournalRecord.begin(begin).validate()
        var block = try JournalRecord.begin(begin).encodedLine()
        for op in operations {
            let record = JournalRecord.plan(op)
            try record.validate()
            block.append(try record.encodedLine())
        }
        // Review A-2: the marks, `end` and `rollback` come later and the reader refuses a file
        // over the limit, so their room is counted now. Both closing records are counted,
        // though at most one stays in the file, to keep the bound simple and safe.
        let tail = try Self.tailBytes(operationCount: operations.count)
        guard block.count <= JournalFormat.maxFileBytes,
            tail <= JournalFormat.maxFileBytes - block.count
        else {
            throw JournalError.invalidRecord("plan larger than the journal limit")
        }

        self.begin = begin
        self.operations = operations
        self.syncEvery = max(1, min(syncEvery, 64))
        self.faultHook = faultHook

        let dirFd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFd >= 0 else { throw JournalError.io(call: "open folder", errno: errno) }
        defer { close(dirFd) }
        let fileFd = openat(
            dirFd, JournalFormat.fileName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_APPEND | O_CLOEXEC, 0o600)
        guard fileFd >= 0 else { throw JournalError.io(call: "openat", errno: errno) }
        self.fd = fileFd
        do {
            guard fchmod(fileFd, 0o600) == 0 else {
                throw JournalError.io(call: "fchmod", errno: errno)
            }
            try append(block, step: .plan)
            try sync(full: true)
            // The new name must survive a crash too.
            guard fsync(dirFd) == 0 else {
                throw JournalError.io(call: "fsync folder", errno: errno)
            }
        } catch {
            // Nothing of the project was written yet; leave no half journal behind.
            close(fileFd)
            self.fd = -1
            unlinkat(dirFd, JournalFormat.fileName, 0)
            throw error
        }
    }

    deinit {
        if fd >= 0 { close(fd) }
    }

    /// Marks operation `seq` as done. Syncs when `syncEvery` marks are not yet synced.
    public func markDone(_ seq: Int) throws {
        try checkOpen()
        guard seq >= 0, seq < operations.count else {
            throw JournalError.invalidRecord("sequence number \(seq) out of range")
        }
        guard !marked.contains(seq) else {
            throw JournalError.invalidRecord("sequence number \(seq) already marked")
        }
        try append(try JournalRecord.done(seq: seq).encodedLine(), step: .done(seq))
        marked.insert(seq)
        unsyncedMarks += 1
        if unsyncedMarks >= syncEvery {
            // Marks are a hint only (ruling H21), so a barrier sync is enough for them.
            try sync(full: false)
        }
    }

    /// Writes `end` and syncs. The apply is complete.
    public func finish() throws {
        try checkOpen()
        try append(try JournalRecord.end.encodedLine(), step: .end)
        try sync(full: true)
        closeFile()
    }

    /// Writes `rollback` and syncs. Call it once the project is back to its state before Apply.
    public func rollback() throws {
        try checkOpen()
        try append(try JournalRecord.rollback.encodedLine(), step: .rollback)
        try sync(full: true)
        closeFile()
    }

    /// The marks written so far.
    public var markedOperations: Set<Int> { marked }

    /// Bytes of one `done` mark per sequence number `0..<operationCount`, plus `end` and
    /// `rollback`. A `done` line is fixed text plus the decimal digits of its number.
    static func tailBytes(operationCount: Int) throws -> Int {
        let fixed = try JournalRecord.done(seq: 0).encodedLine().count - 1
        var total = 0
        var digits = 1
        var low = 0
        var high = 10  // Numbers in low..<high have `digits` digits.
        while low < operationCount {
            let n = min(high, operationCount) - low
            total += n * (fixed + digits)
            low = high
            digits += 1
            let (next, overflow) = high.multipliedReportingOverflow(by: 10)
            high = overflow ? Int.max : next
        }
        total += try JournalRecord.end.encodedLine().count
        total += try JournalRecord.rollback.encodedLine().count
        return total
    }

    // MARK: - Private

    private func checkOpen() throws {
        if failed { throw JournalError.writerFailed }
        if closed { throw JournalError.writerClosed }
    }

    private func closeFile() {
        closed = true
        if fd >= 0 {
            close(fd)
            fd = -1
        }
    }

    private func append(_ data: Data, step: JournalWriteStep) throws {
        if dirty {
            guard ftruncate(fd, goodLength) == 0 else {
                throw JournalError.io(call: "ftruncate", errno: errno)
            }
            dirty = false
        }
        try faultHook?(step)
        dirty = true
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base + offset, raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw JournalError.io(call: "write", errno: errno)
                }
                if n == 0 { throw JournalError.io(call: "write", errno: EIO) }
                offset += n
            }
        }
        dirty = false
        goodLength += off_t(data.count)
    }

    /// Syncs the file. `full` uses F_FULLFSYNC, which also flushes the drive's cache: the plan
    /// must be on disk before the engine writes a project file. Otherwise F_BARRIERFSYNC, which
    /// is fsync plus an ordering barrier and costs far less. Both fall back to fsync where the
    /// volume does not support them.
    private func sync(full: Bool) throws {
        do {
            try faultHook?(.sync)
            if fcntl(fd, full ? F_FULLFSYNC : F_BARRIERFSYNC) != 0 {
                guard fsync(fd) == 0 else { throw JournalError.io(call: "fsync", errno: errno) }
            }
        } catch {
            failed = true
            throw error
        }
        unsyncedMarks = 0
    }
}
