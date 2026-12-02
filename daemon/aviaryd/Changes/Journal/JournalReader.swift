import Darwin
import Foundation

/// Why a journal is damaged.
public enum JournalDamageKind: String, Equatable, Sendable {
    /// The file is larger than `JournalFormat.maxFileBytes`.
    case fileTooLarge
    /// A line is longer than `JournalFormat.maxLineBytes`.
    case lineTooLong
    /// A complete line (one that ends with a newline) does not parse, or holds a key the
    /// format does not know.
    case badLine
    /// A record has a version other than 1.
    case unknownVersion
    /// A record parses but breaks a rule of its own (path, hash, mode, operation shape).
    case invalidRecord
    /// The first record is not `begin`, or the file holds no record.
    case missingBegin
    /// A second `begin`.
    case repeatedBegin
    /// A `plan` record after the first `done`.
    case planAfterDone
    /// A sequence number outside the plan, or a `plan` out of order.
    case sequenceOutOfRange
    /// A `done` mark for the same operation twice.
    case repeatedSequence
    /// The number of `plan` records differs from the count in `begin`.
    case countMismatch
    /// `begin` and only part of the plan, and nothing after. The writer syncs the whole plan
    /// before the engine writes anything, so no project file was touched.
    case planIncomplete
    /// A record after `end` or `rollback`.
    case recordAfterEnd
}

/// A damaged journal: the reason and the line (from 1) where it was found, if any.
public struct JournalDamage: Equatable, Sendable, CustomStringConvertible {
    public var kind: JournalDamageKind
    public var line: Int?
    public var detail: String

    public init(kind: JournalDamageKind, line: Int?, detail: String = "") {
        self.kind = kind
        self.line = line
        self.detail = detail
    }

    public var description: String {
        var text = kind.rawValue
        if let line { text += " at line \(line)" }
        if !detail.isEmpty { text += ": \(detail)" }
        return text
    }
}

/// What a readable journal holds.
public struct JournalContents: Equatable, Sendable {
    public var begin: JournalBegin
    public var operations: [JournalOperation]
    /// Sequence numbers with a `done` mark. A hint only: recovery decides from the state of
    /// each path (ruling H21, `RecoveryClassifier`).
    public var marked: Set<Int>
    /// A torn last line (bytes after the last newline) was dropped.
    public var droppedTornTail: Bool
}

/// The result of reading a journal.
public enum JournalReadResult: Equatable, Sendable {
    /// `end` was written: the apply finished.
    case complete(JournalContents)
    /// `rollback` was written: the project is back to its state before Apply.
    case rolledBack(JournalContents)
    /// `begin` and the whole plan, with no `end` or `rollback`: offer Finish or Undo (H22).
    case interrupted(JournalContents)
    /// The journal cannot be trusted.
    case damaged(JournalDamage)
}

/// Reads an apply journal. Everything in the file is checked; nothing in it is trusted.
public enum JournalReader {
    /// Reads `journal.jsonl` in `folder`. Throws only when the file cannot be opened or read;
    /// a bad file gives `.damaged`.
    public static func read(folder: URL) throws -> JournalReadResult {
        try read(file: folder.appendingPathComponent(JournalFormat.fileName))
    }

    /// Reads the journal at `file`, which must be a regular file and not a symlink.
    public static func read(file: URL) throws -> JournalReadResult {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw JournalError.io(call: "open", errno: errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw JournalError.io(call: "fstat", errno: errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw JournalError.notRegularFile }
        guard info.st_size <= off_t(JournalFormat.maxFileBytes) else {
            return .damaged(JournalDamage(kind: .fileTooLarge, line: nil))
        }
        // Read at most one byte past the limit, in case the file grows while it is read.
        let cap = JournalFormat.maxFileBytes + 1
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while data.count < cap {
            let want = min(buffer.count, cap - data.count)
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, want) }
            if n < 0 {
                if errno == EINTR { continue }
                throw JournalError.io(call: "read", errno: errno)
            }
            if n == 0 { break }
            data.append(contentsOf: buffer[0..<n])
        }
        return parse(data)
    }

    /// Parses the bytes of a journal. Pure; never traps on any input.
    public static func parse(_ data: Data) -> JournalReadResult {
        guard data.count <= JournalFormat.maxFileBytes else {
            return .damaged(JournalDamage(kind: .fileTooLarge, line: nil))
        }
        let bytes = Data(data)  // Indices from 0, whatever slice the caller passed.

        // Split into lines. A last part without a newline is a torn tail and is dropped.
        var lines: [Range<Int>] = []
        var start = 0
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            while start < raw.count,
                let hit = memchr(base + start, 0x0A, raw.count - start)
            {
                let i = base.distance(to: UnsafeRawPointer(hit))
                lines.append(start..<i)
                start = i + 1
            }
        }
        // Only bytes after the last newline are a torn tail. A complete line that does not
        // parse is damage, wherever it is (review A-9).
        let droppedTail = start < bytes.count
        for (index, range) in lines.enumerated() where range.count > JournalFormat.maxLineBytes {
            return .damaged(JournalDamage(kind: .lineTooLong, line: index + 1))
        }
        if droppedTail, bytes.count - start > JournalFormat.maxLineBytes {
            return .damaged(JournalDamage(kind: .lineTooLong, line: lines.count + 1))
        }

        var records: [(line: Int, record: JournalRecord)] = []
        let decoder = JournalCoding.decoder
        for (index, range) in lines.enumerated() {
            let lineNumber = index + 1
            let record: JournalRecord
            do {
                record = try decoder.decode(JournalRecord.self, from: bytes.subdata(in: range))
            } catch JournalError.unknownVersion(let v) {
                return .damaged(
                    JournalDamage(kind: .unknownVersion, line: lineNumber, detail: "v \(v)"))
            } catch {
                return .damaged(JournalDamage(kind: .badLine, line: lineNumber))
            }
            do {
                try record.validate()
            } catch {
                return .damaged(
                    JournalDamage(kind: .invalidRecord, line: lineNumber, detail: "\(error)"))
            }
            records.append((lineNumber, record))
        }
        return assemble(records, droppedTail: droppedTail)
    }

    /// Applies the rules between records.
    private static func assemble(
        _ records: [(line: Int, record: JournalRecord)], droppedTail: Bool
    ) -> JournalReadResult {
        guard let first = records.first, case .begin(let begin) = first.record else {
            return .damaged(JournalDamage(kind: .missingBegin, line: records.first?.line))
        }
        var operations: [JournalOperation] = []
        var marked: Set<Int> = []
        var sawDone = false
        enum Ending { case end, rollback }
        var ending: Ending?

        for (line, record) in records.dropFirst() {
            if ending != nil {
                return .damaged(JournalDamage(kind: .recordAfterEnd, line: line))
            }
            switch record {
            case .begin:
                return .damaged(JournalDamage(kind: .repeatedBegin, line: line))
            case .plan(let op):
                if sawDone {
                    return .damaged(JournalDamage(kind: .planAfterDone, line: line))
                }
                guard op.seq == operations.count, op.seq < begin.count else {
                    return .damaged(
                        JournalDamage(
                            kind: .sequenceOutOfRange, line: line, detail: "plan \(op.seq)"))
                }
                operations.append(op)
            case .done(let seq):
                guard operations.count == begin.count else {
                    return .damaged(JournalDamage(kind: .countMismatch, line: line))
                }
                sawDone = true
                guard seq < begin.count else {
                    return .damaged(
                        JournalDamage(kind: .sequenceOutOfRange, line: line, detail: "done \(seq)"))
                }
                guard marked.insert(seq).inserted else {
                    return .damaged(
                        JournalDamage(kind: .repeatedSequence, line: line, detail: "done \(seq)"))
                }
            case .end, .rollback:
                guard operations.count == begin.count else {
                    return .damaged(JournalDamage(kind: .countMismatch, line: line))
                }
                ending = record == .end ? .end : .rollback
            }
        }
        guard operations.count == begin.count else {
            return .damaged(JournalDamage(kind: .planIncomplete, line: nil))
        }
        let contents = JournalContents(
            begin: begin, operations: operations, marked: marked, droppedTornTail: droppedTail)
        switch ending {
        case .end: return .complete(contents)
        case .rollback: return .rolledBack(contents)
        case nil: return .interrupted(contents)
        }
    }
}
