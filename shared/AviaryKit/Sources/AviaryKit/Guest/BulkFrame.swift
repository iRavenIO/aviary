import Foundation

// The bulk channel (port 1023, spec 14.3) and the saved state of a run's agent (spec 14.5,
// M2b ruling T15).
//
// The channel carries frames of `Frame`'s format. One transfer is a stream of records and one
// end frame: a file frame names a file of the home, its mode and its size; data frames carry
// exactly that many bytes; then the next file frame or the end frame. An abort frame gives the
// transfer up. The host opens the channel before it sends `restoreState` (it writes) or
// `collectState` (it reads); the guest answers either with `status`.
//
// Spec is silent: the record format and every limit here. The fixtures in
// `tests/fixtures/vsock/bulk/` bind the Swift and Go sides.

/// The frame types of the bulk channel.
public enum BulkFrameType {
    /// Starts a record: mode (2 bytes), size (8 bytes), then the path, big-endian.
    public static let file: UInt8 = 0x01
    /// Bytes of the current record.
    public static let data: UInt8 = 0x02
    /// Ends the transfer: files (4 bytes), bytes (8 bytes), skipped (4 bytes), big-endian.
    public static let end: UInt8 = 0x03
    /// Gives the transfer up. No payload.
    public static let abort: UInt8 = 0x04
    /// The types a bulk channel accepts.
    public static let allowed: Set<UInt8> = [file, data, end, abort]
}

/// The limits of one transfer. Spec is silent on each of them.
public enum BulkLimits {
    /// The largest payload of a bulk frame.
    public static let payloadBytes = 256 * 1024
    /// Records in one transfer.
    public static let files = 20_000
    /// Bytes of one record.
    public static let fileBytes = 64 << 20
    /// Bytes of all records together.
    public static let totalBytes = 256 << 20
    /// Bytes of a record's path.
    public static let pathBytes = 1_024
    /// The largest mode: the permission bits only, never setuid, setgid or sticky.
    public static let modeMax = 0o777
    /// The largest skipped count.
    public static let skippedMax = Int(UInt32.max)
    /// Entries of `persist` in `configureRun`.
    public static let persistEntries = 8
    /// Bytes of one `persist` entry: `~/` and a relative path.
    public static let persistEntryBytes = GuestLimits.relativePathBytes + 2

    static let fileHeader = 10
    static let endLength = 16
}

/// One frame of the bulk channel.
public enum BulkFrame: Sendable, Equatable, Hashable {
    /// Starts a record. `path` is relative to the home and clean.
    case file(path: String, mode: Int, size: Int)
    /// 1 to `BulkLimits.payloadBytes` bytes of the current record.
    case data([UInt8])
    /// Ends the transfer. `skipped` counts what the sender left out: links, devices, sockets,
    /// pipes and names a record cannot carry.
    case end(files: Int, bytes: Int, skipped: Int)
    /// Gives the transfer up.
    case abort

    static let context = "bulk"

    /// A decoder for the bulk channel's byte stream.
    public static func makeDecoder() -> FrameDecoder {
        FrameDecoder(allowedTypes: BulkFrameType.allowed, maxPayloadLength: BulkLimits.payloadBytes)
    }

    /// Decodes one frame. Throws for an unknown type, a payload of the wrong length, a path
    /// that is not valid UTF-8 or not clean, and a value out of range.
    public static func decode(_ frame: Frame) throws(AviaryError) -> BulkFrame {
        let p = frame.payload
        let message: BulkFrame
        switch frame.type {
        case BulkFrameType.file:
            guard p.count > BulkLimits.fileHeader,
                p.count <= BulkLimits.fileHeader + BulkLimits.pathBytes
            else {
                throw lengthError("file", p.count, "11 to 1034")
            }
            let size = Self.uint64(p, 2)
            guard size <= UInt64(BulkLimits.fileBytes) else {
                throw GuestWireError.message(
                    context + ", file", "\"size\" is \(size), more than \(BulkLimits.fileBytes)")
            }
            let bytes = Array(p[BulkLimits.fileHeader...])
            // A string that does not hold the same bytes back was not valid UTF-8.
            let path = String(decoding: bytes, as: UTF8.self)
            guard Array(path.utf8) == bytes else {
                throw GuestWireError.message(context + ", file", "\"path\" is not valid UTF-8")
            }
            message = .file(path: path, mode: Int(Self.uint16(p, 0)), size: Int(size))
        case BulkFrameType.data:
            message = .data(p)
        case BulkFrameType.end:
            guard p.count == BulkLimits.endLength else {
                throw lengthError("end", p.count, "16")
            }
            let total = Self.uint64(p, 4)
            guard total <= UInt64(BulkLimits.totalBytes) else {
                throw GuestWireError.message(
                    context + ", end", "\"bytes\" is \(total), more than \(BulkLimits.totalBytes)")
            }
            message = .end(
                files: Int(Self.uint32(p, 0)), bytes: Int(total), skipped: Int(Self.uint32(p, 12)))
        case BulkFrameType.abort:
            guard p.isEmpty else {
                throw lengthError("abort", p.count, "0")
            }
            message = .abort
        default:
            throw GuestWireError.unknownFrameType(frame.type)
        }
        try message.validate()
        return message
    }

    /// The frame. Throws when a value is out of range.
    public func frame() throws(AviaryError) -> Frame {
        try validate()
        switch self {
        case .file(let path, let mode, let size):
            var out: [UInt8] = []
            Self.append(&out, UInt64(mode), bytes: 2)
            Self.append(&out, UInt64(size), bytes: 8)
            out.append(contentsOf: path.utf8)
            return try Frame(type: BulkFrameType.file, payload: out)
        case .data(let bytes):
            return try Frame(type: BulkFrameType.data, payload: bytes)
        case .end(let files, let bytes, let skipped):
            var out: [UInt8] = []
            Self.append(&out, UInt64(files), bytes: 4)
            Self.append(&out, UInt64(bytes), bytes: 8)
            Self.append(&out, UInt64(skipped), bytes: 4)
            return try Frame(type: BulkFrameType.end, payload: out)
        case .abort:
            return try Frame(type: BulkFrameType.abort, payload: [])
        }
    }

    /// Throws when a value breaks the limits.
    public func validate() throws(AviaryError) {
        switch self {
        case .file(let path, let mode, let size):
            let check = WireCheck(context: Self.context + ", file")
            try check.string(path, "path", .cleanRelativePath, BulkLimits.pathBytes)
            try check.integer(mode, "mode", 0...BulkLimits.modeMax)
            try check.integer(size, "size", 0...BulkLimits.fileBytes)
        case .data(let bytes):
            guard (1...BulkLimits.payloadBytes).contains(bytes.count) else {
                throw GuestWireError.message(
                    Self.context + ", data",
                    "\(bytes.count) bytes, not 1 to \(BulkLimits.payloadBytes)")
            }
        case .end(let files, let bytes, let skipped):
            let check = WireCheck(context: Self.context + ", end")
            try check.integer(files, "files", 0...BulkLimits.files)
            try check.integer(bytes, "bytes", 0...BulkLimits.totalBytes)
            try check.integer(skipped, "skipped", 0...BulkLimits.skippedMax)
        case .abort:
            break
        }
    }

    private static func lengthError(_ name: String, _ got: Int, _ want: String) -> AviaryError {
        GuestWireError.message(context, "\(name) frame: \(got) bytes, not \(want)")
    }

    private static func uint(_ p: [UInt8], _ at: Int, _ count: Int) -> UInt64 {
        p[at..<(at + count)].reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func uint16(_ p: [UInt8], _ at: Int) -> UInt64 { uint(p, at, 2) }
    private static func uint32(_ p: [UInt8], _ at: Int) -> UInt64 { uint(p, at, 4) }
    private static func uint64(_ p: [UInt8], _ at: Int) -> UInt64 { uint(p, at, 8) }

    private static func append(_ out: inout [UInt8], _ value: UInt64, bytes: Int) {
        for shift in stride(from: (bytes - 1) * 8, through: 0, by: -8) {
            out.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }
}

/// What one finished transfer held.
public struct BulkResult: Sendable, Equatable, Hashable {
    public var files: Int
    public var bytes: Int
    public var skipped: Int

    public init(files: Int, bytes: Int, skipped: Int) {
        self.files = files
        self.bytes = bytes
        self.skipped = skipped
    }
}

/// Checks the order and the limits of one transfer, frame by frame. It holds no file bytes: the
/// caller writes them. After an error, an end or an abort it refuses every later frame.
///
/// Paths are compared by their UTF-8 bytes, not as Swift strings: two strings that Swift finds
/// equal may name two files on the guest.
public struct BulkReceiver: Sendable {
    /// The record whose data is being received.
    public struct Record: Sendable, Equatable {
        public let path: String
        public let mode: Int
        public let size: Int
    }

    private let persist: [[UInt8]]
    private var files = 0
    private var total = 0
    private var paths: Set<[UInt8]> = []
    private var received = 0
    private var failure: AviaryError?
    /// The record whose data is being received, or nil.
    public private(set) var current: Record?
    /// True once a valid end frame came; `result` is then the transfer's.
    public private(set) var done = false
    /// True once the sender gave up.
    public private(set) var aborted = false
    /// The transfer's numbers once `done`.
    public private(set) var result = BulkResult(files: 0, bytes: 0, skipped: 0)

    /// A receiver for records below the `persist` entries (each `~/...`). An entry that is not
    /// valid is left out; with no valid entry every record is refused.
    public init(persist: [String]) {
        self.persist = persist.compactMap(PersistEntry.relative)
    }

    /// Checks one frame. Throws on a frame out of order, a record that is not below a persist
    /// entry, a path sent before or below a file sent before, a limit passed, and an end frame
    /// whose numbers do not match what came or that ends a transfer in which a file is the
    /// folder of another record, in either order.
    public mutating func take(_ frame: BulkFrame) throws(AviaryError) {
        if let failure { throw failure }
        do {
            try step(frame)
        } catch {
            failure = error
            throw error
        }
    }

    /// Called when the stream ends. Throws unless an end frame came.
    public func finish() throws(AviaryError) {
        if let failure { throw failure }
        if aborted { throw Self.refused("the sender gave up the transfer") }
        if !done { throw Self.refused("the stream ended before its end frame") }
    }

    private static func refused(_ detail: String) -> AviaryError {
        GuestWireError.message(BulkFrame.context, detail)
    }

    private mutating func step(_ frame: BulkFrame) throws(AviaryError) {
        guard !done, !aborted else {
            throw Self.refused("a frame after the end of the stream")
        }
        try frame.validate()
        switch frame {
        case .file(let path, let mode, let size):
            if let current {
                throw Self.refused(
                    "a file frame before the data of \(WireJSON.quoted(current.path)) was complete")
            }
            guard files + 1 <= BulkLimits.files else {
                throw Self.refused("more than \(BulkLimits.files) files")
            }
            guard total + size <= BulkLimits.totalBytes else {
                throw Self.refused("more than \(BulkLimits.totalBytes) bytes together")
            }
            let bytes = Array(path.utf8)
            guard persist.contains(where: { PersistEntry.isAtOrBelow(bytes, $0) }) else {
                throw Self.refused("a record that is not below a persist entry")
            }
            guard !paths.contains(bytes) else {
                throw Self.refused("a path that was sent before")
            }
            for (i, byte) in bytes.enumerated() where byte == 0x2F {
                if paths.contains(Array(bytes[..<i])) {
                    throw Self.refused("a record below a file that was sent before")
                }
            }
            paths.insert(bytes)
            files += 1
            total += size
            current = Record(path: path, mode: mode, size: size)
            received = 0
            closeComplete()
        case .data(let bytes):
            guard let current else {
                throw Self.refused("a data frame outside a record")
            }
            guard received + bytes.count <= current.size else {
                throw Self.refused("more data than the size of \(WireJSON.quoted(current.path))")
            }
            received += bytes.count
            closeComplete()
        case .end(let endFiles, let endBytes, let skipped):
            if let current {
                throw Self.refused(
                    "the end frame before the data of \(WireJSON.quoted(current.path)) was complete"
                )
            }
            guard endFiles == files, endBytes == total else {
                throw Self.refused(
                    "the end frame names \(endFiles) files and \(endBytes) bytes; "
                        + "\(files) and \(total) came")
            }
            // Plan ruling T17, D-1: a file sent after a record below it is found only here.
            if let parent = BulkPathOrder.fileAboveRecord(paths) {
                throw Self.refused(
                    "the file \(WireJSON.quoted(String(decoding: parent, as: UTF8.self))) "
                        + "is also the folder of another record")
            }
            done = true
            result = BulkResult(files: files, bytes: total, skipped: skipped)
        case .abort:
            aborted = true
        }
    }

    private mutating func closeComplete() {
        if let current, received == current.size {
            self.current = nil
        }
    }
}

/// Finds a file that another record of the same transfer needs as a folder (plan ruling T17,
/// D-1). Such a state can never be restored: the guest would find a folder where the file is
/// due, or the reverse, and fail the whole restore.
public enum BulkPathOrder {
    /// The first path of `paths` that is a file while another path lies below it, or nil.
    ///
    /// The paths are sorted once, as bytes, with `/` ordered before every other byte. In that
    /// order every path below `a` comes straight after `a`, so only neighbours are compared.
    /// Plain byte order would not do: `x.y` and `x-y` sort between `x` and `x/z`, because `.`
    /// and `-` are smaller than `/`. The sort holds references to the arrays already kept, not copies of their bytes.
    public static func fileAboveRecord(_ paths: some Collection<[UInt8]>) -> [UInt8]? {
        let sorted = paths.sorted(by: precedes)
        for (a, b) in zip(sorted, sorted.dropFirst()) where isBelow(b, a) {
            return a
        }
        return nil
    }

    /// True when `path` is below `parent`: `parent` plus `/` is a prefix of it.
    static func isBelow(_ path: [UInt8], _ parent: [UInt8]) -> Bool {
        path.count > parent.count && path[parent.count] == slash
            && path.starts(with: parent)
    }

    private static let slash = UInt8(ascii: "/")

    /// Byte order with `/` first.
    private static func precedes(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        for (x, y) in zip(a, b) where x != y {
            if x == slash { return true }
            if y == slash { return false }
            return x < y
        }
        return a.count < b.count
    }
}

/// The host's requests to restore and to save the agent's state (spec 14.3 `collectState`,
/// spec 14.5 step 3). They travel on the control channel like `HostControlMessage`; the guest
/// answers with `status` and one of `AgentStateStatus`.
///
/// Spec is silent: the name `restoreState`. Spec 14.3 names `collectState` only.
public enum AgentStateRequest: String, Sendable, Equatable, Hashable, CaseIterable {
    /// The host writes the saved state on the bulk channel; the guest puts it in the home.
    case restoreState
    /// The guest writes the persist folders on the bulk channel.
    case collectState

    static let context = "control, host to guest"

    /// The message as canonical JSON.
    public func payload() throws(AviaryError) -> [UInt8] {
        try WireJSON.encode(.object(["type": .string(rawValue)]))
    }

    /// The message in one frame.
    public func frame() throws(AviaryError) -> Frame {
        try Frame(type: MessageFrameType.json, payload: payload())
    }

    /// Decodes one request. Throws for another type and for any field.
    public static func decode(payload: [UInt8]) throws(AviaryError) -> AgentStateRequest {
        let (type, members) = try WireJSON.message(payload, context: context)
        guard let request = AgentStateRequest(rawValue: type) else {
            throw WireJSON.unknownType(type, context: context)
        }
        _ = try WireFields(members, type, keys: [])
        return request
    }
}

/// The `state` of the guest's `status` answer to an `AgentStateRequest`.
public enum AgentStateStatus {
    public static let restored = "stateRestored"
    /// The guest's own work on the files failed: the stored state cannot be restored as it is.
    public static let restoreFailed = "restoreFailed"
    /// The stream from the host ended before its end frame, carried an abort frame or could not
    /// be read (plan ruling T18, E-1). The stored state may be good.
    public static let restoreIncomplete = "restoreIncomplete"
    public static let collected = "stateCollected"
    public static let collectFailed = "collectFailed"
}
