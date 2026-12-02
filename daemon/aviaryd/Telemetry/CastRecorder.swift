import AviaryKit
import Foundation

/// Records a run's terminal to `runs/<run-id>/terminal.cast` (spec 13.9, 13.13; plan ruling T4).
///
/// The file is asciicast version 2: a header line `{"version":2,"width":W,"height":H,
/// "timestamp":T}`, then one JSON array per event, `[seconds, "o", text]` for output and
/// `[seconds, "r", "<cols>x<rows>"]` for a resize. Input is never recorded, so a typed password
/// is not stored. Output in pipe mode (stderr frames) is passed to `output(_:)` as well.
///
/// Trust boundary: the bytes come from the guest. They are decoded as UTF-8 across frame
/// borders (a wrong byte becomes U+FFFD), escaped as JSON strings, written flat into one file
/// under the run folder and never interpreted on the Mac. The file holds unfiltered output; the
/// filter of spec 7.7 is applied at export (M5).
///
/// The file is created by descriptor with `O_EXCL` and `O_NOFOLLOW`, mode 0600. An existing
/// file or a symbolic link at its name turns the recording off. At `maximumBytes` the recorder
/// writes one last event that says the recording was cut, and stops. A write failure ends the
/// recording and never the run: no call throws, and `stopReason` says why it stopped.
///
/// Concurrency: not `Sendable`. The owner calls it from one serial context, the task of the
/// terminal relay that reads the guest's frames for this run. Every call does at most one
/// `write(2)` of one line (repeated only for a partial write or `EINTR`).
public final class CastRecorder {
    /// The name of the file in the run folder (spec 13.9).
    public static let fileName = "terminal.cast"

    /// Spec is silent: the size limit of a recording. Plan ruling T4 and T9 give 64 MiB as a
    /// starting value.
    public static let maximumBytes = 64 * 1024 * 1024

    /// Spec is silent: the text of the last event of a recording that reached the limit.
    public static let cutText =
        "\r\n[Aviary: the recording was cut here because it reached its size limit.]\r\n"

    /// Room kept free below the limit for the last event. The cut line is well under this.
    static let cutReserve = 256

    /// The write call: descriptor, buffer, count; returns the count written, or -1 with
    /// `errno` set. `Darwin.write` outside tests; a test injects a failing one (review A 2.2).
    public typealias WriteCall = (Int32, UnsafeRawPointer, Int) -> Int

    /// True while events are written.
    public private(set) var isRecording: Bool
    /// Why the recording stopped, in a sentence; nil while it records or after `close()`.
    public private(set) var stopReason: String?
    /// The bytes written to the file so far.
    public private(set) var bytesWritten = 0

    private var descriptor: Int32
    private let clock: any TelemetryClock
    private let start: Duration
    private let limit: Int
    private var pending: [UInt8] = []
    private let writeCall: WriteCall

    /// Creates `terminal.cast` in the folder open at `runFolder` and writes the header. The
    /// recorder does not take ownership of `runFolder`.
    ///
    /// - Parameters:
    ///   - runFolder: a descriptor of `runs/<run-id>/`.
    ///   - columns: the first width of the terminal.
    ///   - rows: the first height of the terminal.
    ///   - clock: the clock of event times; times count from this call.
    ///   - startTime: the wall time of the header's `timestamp`.
    ///   - limit: the size limit of the file, `maximumBytes` outside tests.
    ///   - write: the write call, `Darwin.write` outside tests.
    public init(
        runFolder: Int32, columns: Int, rows: Int, clock: any TelemetryClock,
        startTime: Date = Date(), limit: Int = CastRecorder.maximumBytes,
        write: @escaping WriteCall = { fd, buffer, count in Darwin.write(fd, buffer, count) }
    ) {
        self.clock = clock
        self.start = clock.now()
        self.limit = limit
        self.writeCall = write
        // O_NOFOLLOW is kept as a second guard: with O_CREAT | O_EXCL a link at the name
        // already fails with EEXIST.
        let fd = openat(
            runFolder, Self.fileName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_APPEND, 0o600)
        descriptor = fd
        guard fd >= 0 else {
            let code = errno
            isRecording = false
            stopReason = Self.openFailure(code, runFolder: runFolder)
            return
        }
        isRecording = true
        // Spec is silent: a first size out of range is clamped to the range of a terminal frame.
        let width = Self.clamp(columns)
        let height = Self.clamp(rows)
        let timestamp = Int(startTime.timeIntervalSince1970.rounded(.down))
        let header =
            "{\"version\":2,\"width\":\(width),\"height\":\(height),\"timestamp\":\(timestamp)}\n"
        writeLine(Array(header.utf8))
    }

    /// Opens the run folder at `runFolderPath` (no link followed at its last component) and
    /// creates the file in it. A folder that cannot be opened turns the recording off.
    public convenience init(
        runFolderPath: String, columns: Int, rows: Int, clock: any TelemetryClock,
        startTime: Date = Date(), limit: Int = CastRecorder.maximumBytes,
        write: @escaping WriteCall = { fd, buffer, count in Darwin.write(fd, buffer, count) }
    ) {
        let folder = open(runFolderPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let code = errno
        self.init(
            runFolder: folder, columns: columns, rows: rows, clock: clock, startTime: startTime,
            limit: limit, write: write)
        if folder >= 0 {
            Darwin.close(folder)
        } else {
            stopReason =
                "The terminal recording is off: the run folder could not be opened "
                + "(\(String(cString: strerror(code))))."
        }
    }

    deinit {
        if descriptor >= 0 {
            Darwin.close(descriptor)
        }
    }

    /// Records guest output (a `data` or `stderr` frame from the guest).
    public func output(_ bytes: [UInt8]) {
        guard isRecording, !bytes.isEmpty else { return }
        var buffer = pending
        buffer.append(contentsOf: bytes)
        let held = Self.incompleteTailLength(buffer)
        pending = Array(buffer.suffix(held))
        buffer.removeLast(held)
        guard !buffer.isEmpty else { return }
        writeEvent("o", String(decoding: buffer, as: UTF8.self))
    }

    /// Records a resize of the terminal. A size out of the range of a terminal frame is ignored.
    public func resize(cols: Int, rows: Int) {
        guard isRecording else { return }
        guard GuestLimits.terminalDimension.contains(cols),
            GuestLimits.terminalDimension.contains(rows)
        else { return }
        writeEvent("r", "\(cols)x\(rows)")
    }

    /// Writes what is left of a split character (as U+FFFD) and closes the file. Later calls
    /// are ignored.
    public func close() {
        if isRecording, !pending.isEmpty {
            let rest = pending
            pending = []
            writeEvent("o", String(decoding: rest, as: UTF8.self))
        }
        stop(reason: nil)
    }

    // MARK: - Writing

    private func writeEvent(_ kind: String, _ text: String) {
        let line = Array(Self.eventLine(time: elapsed(), kind: kind, text: text).utf8)
        if bytesWritten + line.count + Self.cutReserve > limit {
            let cut = Array(Self.eventLine(time: elapsed(), kind: "o", text: Self.cutText).utf8)
            if bytesWritten + cut.count <= limit {
                writeLine(cut)
            }
            stop(
                reason:
                    "The terminal recording was cut: it reached its limit of \(limit) bytes.")
            return
        }
        writeLine(line)
    }

    /// One write of one line. A failure removes the part of the line that was written, closes
    /// the file and ends the recording.
    private func writeLine(_ line: [UInt8]) {
        guard descriptor >= 0 else { return }
        var offset = 0
        while offset < line.count {
            let written = line.withUnsafeBytes { raw in
                writeCall(descriptor, raw.baseAddress! + offset, line.count - offset)
            }
            if written <= 0 {
                let code = errno
                if written < 0, code == EINTR { continue }
                // A write of 0 bytes for a non-empty buffer would repeat for ever; it is a
                // failure too (review A 2.4).
                let cause = written == 0 ? "it wrote nothing" : String(cString: strerror(code))
                _ = ftruncate(descriptor, off_t(bytesWritten))
                stop(reason: "The terminal recording stopped: a write failed (\(cause)).")
                return
            }
            offset += written
        }
        bytesWritten += line.count
    }

    private func stop(reason: String?) {
        if descriptor >= 0 {
            Darwin.close(descriptor)
            descriptor = -1
        }
        if isRecording {
            stopReason = reason
        }
        isRecording = false
        pending = []
    }

    private func elapsed() -> Duration {
        let time = clock.now() - start
        return time < .zero ? .zero : time
    }

    // MARK: - Encoding

    /// `[seconds, "kind", "text"]` and a newline.
    static func eventLine(time: Duration, kind: String, text: String) -> String {
        "[\(seconds(time)),\(jsonString(kind)),\(jsonString(text))]\n"
    }

    /// Seconds with six decimals, as a JSON number.
    static func seconds(_ time: Duration) -> String {
        let parts = time.components
        let whole = max(parts.seconds, 0)
        let micro = max(parts.attoseconds / 1_000_000_000_000, 0)
        let digits = String(micro)
        return "\(whole)." + String(repeating: "0", count: max(6 - digits.count, 0)) + digits
    }

    /// A JSON string. Quotes, backslashes, every C0 control character, DEL, every C1 control
    /// character (U+0080 to U+009F, such as the one-character CSI U+009B) and the two line
    /// separators U+2028 and U+2029 are escaped, so a line holds no raw control character.
    static func jsonString(_ text: String) -> String {
        var out = "\""
        out.reserveCapacity(text.utf8.count + 2)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                let value = scalar.value
                if value < 0x20 || (0x7F...0x9F).contains(value) || value == 0x2028
                    || value == 0x2029
                {
                    let hex = String(value, radix: 16)
                    out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    /// The count of bytes at the end of `bytes` that start a valid UTF-8 sequence not yet
    /// complete. They are held for the next frame. Anything else is decoded now.
    static func incompleteTailLength(_ bytes: [UInt8]) -> Int {
        var index = bytes.count - 1
        var continuations = 0
        while index >= 0, continuations < 3, bytes[index] & 0xC0 == 0x80 {
            index -= 1
            continuations += 1
        }
        guard index >= 0 else { return 0 }
        let lead = bytes[index]
        let needed: Int
        switch lead {
        case 0xC2...0xDF: needed = 2
        case 0xE0...0xEF: needed = 3
        case 0xF0...0xF4: needed = 4
        default: return 0
        }
        let have = bytes.count - index
        guard have < needed else { return 0 }
        if have >= 2 {
            let second = bytes[index + 1]
            let valid: Bool
            switch lead {
            case 0xE0: valid = (0xA0...0xBF).contains(second)
            case 0xED: valid = (0x80...0x9F).contains(second)
            case 0xF0: valid = (0x90...0xBF).contains(second)
            case 0xF4: valid = (0x80...0x8F).contains(second)
            default: valid = true
            }
            guard valid else { return 0 }
        }
        return have
    }

    private static func clamp(_ value: Int) -> Int {
        let range = GuestLimits.terminalDimension
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// The sentence for a file that could not be created. With `O_CREAT | O_EXCL` a symbolic
    /// link at the name fails with `EEXIST`, so the name is looked at without following it to
    /// choose the sentence (review A 2.3).
    private static func openFailure(_ code: Int32, runFolder: Int32) -> String {
        switch code {
        case EEXIST:
            isSymbolicLink(fileName, in: runFolder)
                ? "The terminal recording is off: \(fileName) in the run folder is a symbolic link."
                : "The terminal recording is off: \(fileName) already exists in the run folder."
        default:
            "The terminal recording is off: \(fileName) could not be created "
                + "(\(String(cString: strerror(code))))."
        }
    }

    private static func isSymbolicLink(_ name: String, in folder: Int32) -> Bool {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFLNK
    }
}
