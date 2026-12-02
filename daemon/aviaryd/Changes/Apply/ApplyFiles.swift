import AviaryKit
import Darwin
import Foundation

/// `rows.json` in the apply folder: which rows of the change set the apply decides, and the
/// operations of each. Recovery and Undo need it to set the decisions of H23 and H24 after a
/// restart, when nothing else is left in memory.
///
/// Spec is silent on how an apply's rows are kept: `applies.files` has no place for a row's
/// operations or its Keep both name. The file is written and synced before the journal, so
/// any journal has one. Only the daemon writes the apply folder; the reader still checks it.
struct ApplyRowsFile: Codable, Equatable {
    static let fileName = "rows.json"
    static let maxBytes = 64 * 1024 * 1024

    struct Row: Codable, Equatable {
        var path: String
        var oldPath: String?
        var keptBothPath: String?
        /// `applied` or `skipped`.
        var decision: ChangeDecision
        var ops: [Int]
    }

    var v: Int
    var applyId: String
    var runId: RunID
    var changeSetId: String
    var ts: EpochMicroseconds
    var rows: [Row]

    func write(to folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        let fd = Darwin.open(
            folder.appendingPathComponent(Self.fileName).path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw ApplyError.applyFolder("rows.json: \(Errno.text(errno))") }
        defer { Darwin.close(fd) }
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw ApplyError.applyFolder("rows.json: \(Errno.text(errno))")
                }
                done += n
            }
        }
        // Review B-10: flushed as the journal's plan is, with F_FULLFSYNC, and plain fsync
        // where the volume does not support it.
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else {
            throw ApplyError.applyFolder("rows.json: \(Errno.text(errno))")
        }
    }

    /// Reads and checks the file against the journal's operation count.
    static func read(from folder: URL, operationCount: Int) throws -> ApplyRowsFile {
        let fd = Darwin.open(
            folder.appendingPathComponent(fileName).path,
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ApplyError.journalDamaged("rows.json missing") }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= maxBytes else {
            throw ApplyError.journalDamaged("rows.json is not a regular file of a sane size")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while data.count <= maxBytes {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw ApplyError.journalDamaged("rows.json: \(Errno.text(errno))")
            }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        guard let file = try? JSONDecoder().decode(ApplyRowsFile.self, from: data), file.v == 1
        else { throw ApplyError.journalDamaged("rows.json does not parse") }
        var seen = Set<Int>()
        for row in file.rows {
            guard row.decision == .applied || row.decision == .skipped,
                row.ops.allSatisfy({ $0 >= 0 && $0 < operationCount && seen.insert($0).inserted })
            else { throw ApplyError.journalDamaged("rows.json names a wrong operation") }
        }
        return file
    }
}

/// Appends records to an existing journal for recovery: the `JournalWriter` only creates
/// one. A torn last line is cut off first, so the next record starts on a line of its own.
final class JournalAppender {
    private var fd: Int32

    init(folder: URL) throws {
        let path = folder.appendingPathComponent(JournalFormat.fileName).path
        fd = Darwin.open(path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ApplyError.applyFolder("journal: \(Errno.text(errno))") }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            throw ApplyError.journalDamaged("the journal is not a regular file")
        }
        // Find the end of the last whole line.
        var end = off_t(st.st_size)
        var byte: UInt8 = 0
        while end > 0 {
            guard pread(fd, &byte, 1, end - 1) == 1 else { break }
            if byte == 0x0A { break }
            end -= 1
        }
        if end != off_t(st.st_size) {
            guard ftruncate(fd, end) == 0 else {
                let code = errno
                Darwin.close(fd)
                throw ApplyError.applyFolder("journal: \(Errno.text(code))")
            }
        }
        guard lseek(fd, 0, SEEK_END) >= 0 else {
            let code = errno
            Darwin.close(fd)
            throw ApplyError.applyFolder("journal: \(Errno.text(code))")
        }
    }

    deinit {
        if fd >= 0 { Darwin.close(fd) }
    }

    func append(_ record: JournalRecord, sync: Bool) throws {
        let data = try record.encodedLine()
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw JournalError.io(call: "write", errno: errno)
                }
                done += n
            }
        }
        if sync, fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 {
            throw JournalError.io(call: "fsync", errno: errno)
        }
    }
}

enum Errno {
    static func text(_ code: Int32) -> String { String(cString: strerror(code)) }
}
