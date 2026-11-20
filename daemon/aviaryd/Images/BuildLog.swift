import AviaryKit
import AviaryStorage
import AviaryVM
import Darwin
import Foundation
import Synchronization

/// The log of one image build (ruling R9): the build VM's console lines, every step's output and
/// the driver's own notes, each line with a timestamp, in one file while the build runs:
/// `images/.building/<build-id>/build.log`. When the build ends, the whole log becomes one blob
/// (spec 13.11) and its hash goes to `image_builds.logBlob` and the manifest's `log`.
///
/// Spec 13.11 gap (handover): a build has no run, so a build log has no `blob_refs` row. The
/// blob cleanup treats a hash in `image_builds.logBlob` as the reference (`BlobRefs`).
///
/// Every line is written as
///
///     2026-11-20T09:30:00.000001Z console: <text>
///     2026-11-20T09:30:01.000000Z step 3 stdout: <text>
///     2026-11-20T09:30:02.000000Z aviaryd: <text>
///
/// The handlers of the VM manager and the guest channels call it from their own queues and
/// actors, so every method is safe to call from any thread.
public final class BuildLog: Sendable {
    /// The live file's name. `aviary image logs` reads this name (task 14).
    public static let fileName = "build.log"
    /// Spec is silent on a size limit. A step can print without end, and the blob is read into
    /// memory once, so the log keeps its first 32 MiB and then only the driver's own notes.
    public static let maxBytes = 32 * 1024 * 1024
    /// Spec is silent: the longest line kept whole, as for the console (`VMManager`).
    public static let maxLineBytes = VMManager.maxConsoleLineBytes

    /// The live file.
    public let url: URL

    private struct StreamKey: Hashable {
        var index: Int
        var stream: StepOutputStream
    }

    private struct State {
        var fd: Int32
        var written = 0
        var truncated = false
        var pending: [StreamKey: [UInt8]] = [:]
        /// Set by `close()`: the file's bytes then.
        var closedContents: Data?
        /// Notes written after `close()`. They are part of `contents()`, not of the file.
        var lateLines: [String] = []
    }

    private let state: Mutex<State>
    private let now: @Sendable () -> EpochMicroseconds

    /// Creates `build.log` in `folder`. A file already there is refused, so two builds never
    /// share a log.
    public init(folder: URL, now: @escaping @Sendable () -> EpochMicroseconds) throws(AviaryError) {
        let url = folder.appendingPathComponent(Self.fileName, isDirectory: false)
        let fd = open(
            url.path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AviaryError(
                .internal,
                message: "Aviary could not create the build log \(url.path): "
                    + "\(String(cString: strerror(errno))).")
        }
        self.url = url
        self.now = now
        self.state = Mutex(State(fd: fd))
    }

    deinit {
        state.withLock { state in
            if state.fd >= 0 { Darwin.close(state.fd) }
        }
    }

    // MARK: Writing

    /// A line of the driver's own. Kept even when the log is full, so the reason a build ended
    /// is always in it.
    public func note(_ text: String) {
        let line = Self.line(time: now(), source: "aviaryd", text: text)
        state.withLock { state in
            if state.closedContents != nil {
                state.lateLines.append(line)
            } else {
                Self.write(line, time: now(), to: &state, force: true)
            }
        }
    }

    /// One console line of the build VM.
    public func console(_ line: ConsoleLine) {
        let text = Self.line(time: line.time, source: "console", text: line.text)
        state.withLock { state in
            guard state.closedContents == nil else { return }
            Self.write(text, time: line.time, to: &state, force: false)
        }
    }

    /// A piece of a step's output. Whole lines are written at once; a partial line waits for its
    /// end, for `endStep(_:)` or for `close()`.
    public func stepOutput(_ output: StepOutput) {
        let time = now()
        state.withLock { state in
            // A full log takes no more output, so nothing is held for it either.
            guard state.closedContents == nil, !state.truncated else { return }
            let key = StreamKey(index: output.index, stream: output.stream)
            var pending = state.pending[key] ?? []
            let data = output.data
            var start = data.startIndex
            while start < data.endIndex {
                let end = data[start...].firstIndex(of: UInt8(ascii: "\n"))
                pending.append(contentsOf: data[start..<(end ?? data.endIndex)])
                // A line longer than the limit is cut there; the rest follows as the next line.
                while pending.count >= Self.maxLineBytes {
                    Self.writeStep(
                        Array(pending.prefix(Self.maxLineBytes)), key: key, time: time,
                        to: &state)
                    pending.removeFirst(Self.maxLineBytes)
                }
                guard let end else { break }
                Self.writeStep(pending, key: key, time: time, to: &state)
                pending.removeAll(keepingCapacity: true)
                start = data.index(after: end)
            }
            state.pending[key] = pending.isEmpty ? nil : pending
        }
    }

    /// Writes what is left of step `index`'s partial lines.
    public func endStep(_ index: Int) {
        let time = now()
        state.withLock { state in
            guard state.closedContents == nil else { return }
            Self.flush(&state, time: time) { $0.index == index }
        }
    }

    // MARK: Ending

    /// Writes the partial lines, closes the file and returns its bytes. Later calls return the
    /// same bytes. Throws when the file cannot be read back.
    @discardableResult
    public func close() throws(AviaryError) -> Data {
        let time = now()
        let result: Result<Data, AviaryError> = state.withLock { state in
            if let done = state.closedContents { return .success(done) }
            Self.flush(&state, time: time) { _ in true }
            Darwin.close(state.fd)
            state.fd = -1
            do {
                let data = try Data(contentsOf: url)
                state.closedContents = data
                return .success(data)
            } catch {
                return .failure(
                    AviaryError(
                        .internal,
                        message: "Aviary could not read the build log \(url.path): \(error)"))
            }
        }
        return try result.get()
    }

    /// The whole log: the file's bytes and every note written after `close()`. Closes the file
    /// first when it is still open.
    public func contents() throws(AviaryError) -> Data {
        var data = try close()
        let late = state.withLock { $0.lateLines }
        for line in late { data.append(Data(line.utf8)) }
        return data
    }

    /// Stores `contents()` as a blob and returns its hash.
    public func store(in blobs: BlobStore) throws(AviaryError) -> String {
        let data = try contents()
        do {
            return try blobs.put(data)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "Aviary could not store the build log: \(error)")
        }
    }

    /// True once the log reached `maxBytes` and output was left out.
    public var isTruncated: Bool { state.withLock { $0.truncated } }

    // MARK: Lines

    /// One log line with its line break.
    public static func line(time: EpochMicroseconds, source: String, text: String) -> String {
        "\(ConsoleLine.timestamp(time)) \(source): \(text)\n"
    }

    /// `data` with one note of the driver's at its end, for a log that is already closed: the
    /// one line of a build that never started, or the reason of a build cut by a daemon death
    /// (ruling Q15).
    public static func appending(
        _ text: String, to data: Data, time: EpochMicroseconds
    ) -> Data {
        var out = data
        if let last = out.last, last != UInt8(ascii: "\n") { out.append(UInt8(ascii: "\n")) }
        out.append(Data(line(time: time, source: "aviaryd", text: text).utf8))
        return out
    }

    private static func writeStep(
        _ bytes: [UInt8], key: StreamKey, time: EpochMicroseconds, to state: inout State
    ) {
        var bytes = bytes
        if bytes.last == UInt8(ascii: "\r") { bytes.removeLast() }
        let text = String(decoding: bytes, as: UTF8.self)
        write(
            line(time: time, source: "step \(key.index) \(key.stream.rawValue)", text: text),
            time: time, to: &state, force: false)
    }

    private static func flush(
        _ state: inout State, time: EpochMicroseconds, where matches: (StreamKey) -> Bool
    ) {
        let keys = state.pending.keys.filter(matches).sorted {
            ($0.index, $0.stream.rawValue) < ($1.index, $1.stream.rawValue)
        }
        for key in keys {
            if let bytes = state.pending.removeValue(forKey: key), !bytes.isEmpty {
                writeStep(bytes, key: key, time: time, to: &state)
            }
        }
    }

    private static func write(
        _ line: String, time: EpochMicroseconds, to state: inout State, force: Bool
    ) {
        guard state.fd >= 0 else { return }
        let bytes = Array(line.utf8)
        if !force {
            if state.truncated { return }
            if state.written + bytes.count > maxBytes {
                state.truncated = true
                let mark = Self.line(
                    time: time, source: "aviaryd",
                    text: "The build log reached \(maxBytes / (1024 * 1024)) MiB. "
                        + "Later console lines and step output are left out.")
                writeAll(Array(mark.utf8), to: &state)
                return
            }
        }
        writeAll(bytes, to: &state)
    }

    private static func writeAll(_ bytes: [UInt8], to state: inout State) {
        var offset = 0
        while offset < bytes.count {
            let wrote = bytes.withUnsafeBytes {
                Darwin.write(state.fd, $0.baseAddress! + offset, bytes.count - offset)
            }
            if wrote > 0 {
                offset += wrote
            } else if wrote < 0, errno == EINTR {
                continue
            } else {
                // Spec is silent: a full disk must not stop the build's own work, so the line
                // is given up. The build fails anyway when the disk is full.
                return
            }
        }
        state.written += bytes.count
    }
}
