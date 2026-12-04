import AviaryKit
import Darwin
import Foundation
import Observation

// The Terminal tab's side of the terminal channel (ruling E75).
//
// The guest's output is untrusted. `TerminalOutputGuard` removes every control string that could
// reach beyond the terminal's own screen before SwiftTerm sees a byte: the clipboard (OSC 52),
// links (OSC 8), titles (OSC 0, 1, 2), the directory and notification strings, and every other
// OSC, DCS, APC, PM and SOS string. It also removes the window report requests (CSI ... t), so
// the terminal never answers a title or size report for the guest. The view repeats the same
// refusals in its delegate, as a second layer.

/// Removes the control strings of an untrusted byte stream. It keeps its state between calls, so
/// a sequence split across two chunks is still found.
public struct TerminalOutputGuard: Sendable {
    /// The longest control string that is swallowed. A longer one ends here: the rest shows as text.
    static let maxStringLength = 8192
    /// The longest CSI sequence held back. Longer ones are not valid and pass as they are.
    static let maxCSILength = 64

    private enum State: Sendable {
        case ground
        case escape
        case csi
        /// Inside OSC, DCS, APC, PM or SOS. `bellEnds` is true for OSC.
        case string(bellEnds: Bool)
        /// After an ESC inside a string.
        case stringEscape(bellEnds: Bool)
    }

    private var state = State.ground
    private var held: [UInt8] = []
    private var swallowed = 0

    /// The count of control strings and requests removed so far.
    public private(set) var removed = 0

    public init() {}

    /// The bytes that may go on to the terminal.
    public mutating func filter(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(input.count)
        for byte in input { step(byte, into: &out) }
        return out
    }

    private mutating func step(_ byte: UInt8, into out: inout [UInt8]) {
        switch state {
        case .ground:
            if byte == 0x1B {
                state = .escape
            } else {
                out.append(byte)
            }
        case .escape:
            escape(byte, into: &out)
        case .csi:
            csi(byte, into: &out)
        case .string(let bellEnds):
            if byte == 0x1B {
                state = .stringEscape(bellEnds: bellEnds)
            } else if byte == 0x18 || byte == 0x1A || (bellEnds && byte == 0x07) {
                endString()
            } else {
                swallowed += 1
                if swallowed > Self.maxStringLength { endString() }
            }
        case .stringEscape:
            if byte == 0x5C {
                endString()
            } else {
                // Another sequence begins: the string is over and the byte follows an ESC.
                endString()
                state = .escape
                escape(byte, into: &out)
            }
        }
    }

    private mutating func endString() {
        state = .ground
        swallowed = 0
        removed += 1
    }

    private mutating func escape(_ byte: UInt8, into out: inout [UInt8]) {
        switch byte {
        case 0x5D:  // ]  OSC
            state = .string(bellEnds: true)
        case 0x50, 0x58, 0x5E, 0x5F:  // P X ^ _  DCS, SOS, PM, APC
            state = .string(bellEnds: false)
        case 0x5B:  // [  CSI
            state = .csi
            held = [0x1B, 0x5B]
        case 0x1B:
            // ESC ESC: the first is void, the second starts again.
            out.append(0x1B)
        case 0x18, 0x1A:
            state = .ground
        default:
            out.append(0x1B)
            out.append(byte)
            state = .ground
        }
    }

    private mutating func csi(_ byte: UInt8, into out: inout [UInt8]) {
        if byte == 0x1B {
            // The sequence was cut off by a new one: pass what we hold and start again.
            out.append(contentsOf: held)
            held = []
            state = .escape
            return
        }
        held.append(byte)
        if byte >= 0x40 && byte <= 0x7E {
            // The final byte. `t` is the window manipulation and report family.
            if byte == 0x74 {
                removed += 1
            } else {
                out.append(contentsOf: held)
            }
            held = []
            state = .ground
        } else if byte == 0x18 || byte == 0x1A || held.count > Self.maxCSILength {
            out.append(contentsOf: held)
            held = []
            state = .ground
        }
    }
}

/// The decisions of the view's delegate about what the guest may do on the Mac. Each answer is
/// fixed: the guest's output never reaches the clipboard, a link, the window title or the
/// working directory.
public enum TerminalGuestPolicy {
    public static let allowsClipboardWrite = false
    public static let allowsClipboardRead = false
    public static let allowsOpeningLinks = false
    public static let allowsTitleChange = false
    public static let allowsHostDirectoryChange = false

    /// The clipboard content the guest may read: never any.
    public static func clipboardRead() -> Data? { nil }
}

/// A connected terminal of one run: the `attachRun` socket with the `TerminalFrame` codec.
/// Output is untrusted and goes through `TerminalOutputGuard`.
public final class TerminalLink: @unchecked Sendable {
    /// The bytes for the terminal screen, standard output and error alike, already guarded.
    /// It ends when the run ends, the socket closes or `close()` is called.
    public let output: AsyncStream<Data>

    private let continuation: AsyncStream<Data>.Continuation
    private let descriptor: Int32
    private let handle: FileHandle
    private let writeQueue = DispatchQueue(label: "com.iraven.aviary.terminal-link.write")
    private let lock = NSLock()
    private var closed = false
    private var exit: (code: Int, signal: Int)?

    /// Takes over the client's end of the socket pair. The link closes the handle itself.
    public init(handle: FileHandle) {
        self.handle = handle
        self.descriptor = handle.fileDescriptor
        var on: Int32 = 1
        setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let (stream, continuation) = AsyncStream<Data>.makeStream(
            bufferingPolicy: .unbounded)
        self.output = stream
        self.continuation = continuation
        let thread = Thread { [self] in readLoop() }
        thread.name = "com.iraven.aviary.terminal-link.read"
        thread.start()
    }

    /// The agent's code and signal once its exit frame came; nil before.
    public var exitStatus: (code: Int, signal: Int)? { lock.withLock { exit } }

    /// Sends keys or pasted text to the agent. Large input goes in frames of the payload limit.
    public func send(_ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + GuestLimits.terminalPayloadBytes, bytes.count)
            write(.data(Array(bytes[offset..<end])))
            offset = end
        }
    }

    public func send(_ data: Data) { send([UInt8](data)) }

    /// Tells the guest the size of the screen. Values outside 1 to 65535 are ignored.
    public func resize(cols: Int, rows: Int) {
        guard GuestLimits.terminalDimension.contains(cols),
            GuestLimits.terminalDimension.contains(rows)
        else { return }
        write(.resize(rows: rows, columns: cols))
    }

    /// Leaves the run's terminal. The run goes on without it.
    public func close() {
        let first = lock.withLock { () -> Bool in
            defer { closed = true }
            return !closed
        }
        if first { shutdown(descriptor, SHUT_RDWR) }
    }

    private func write(_ frame: TerminalFrame) {
        guard let bytes = try? frame.frame(direction: .toGuest).encoded() else { return }
        writeQueue.async { [self] in
            guard !lock.withLock({ closed }) else { return }
            var offset = 0
            while offset < bytes.count {
                let count = bytes[offset...].withUnsafeBytes {
                    Darwin.write(descriptor, $0.baseAddress, $0.count)
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    return
                }
                offset += count
            }
        }
    }

    private func readLoop() {
        var decoder = TerminalFrame.makeDecoder()
        var guardian = TerminalOutputGuard()
        var buffer = [UInt8](repeating: 0, count: GuestLimits.terminalPayloadBytes)
        reading: while true {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress, $0.count)
            }
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { break }
            var input = buffer[0..<count]
            do {
                while let frame = try decoder.next(from: &input) {
                    switch try TerminalFrame.decode(frame: frame, direction: .fromGuest) {
                    case .data(let bytes), .stderr(let bytes):
                        let safe = guardian.filter(bytes)
                        if !safe.isEmpty { continuation.yield(Data(safe)) }
                    case .exit(let code, let signal):
                        lock.withLock { exit = (code, signal) }
                        break reading
                    default:
                        break
                    }
                }
            } catch {
                // A bad frame: the stream can no longer be trusted.
                break reading
            }
        }
        continuation.finish()
        lock.withLock { closed = true }
        // The last write on the queue ends before the descriptor goes.
        writeQueue.async { [handle] in try? handle.close() }
    }
}

/// The daemon calls of the Terminal tab. Tests use a fake.
public protocol TerminalClient: Sendable {
    func attachTerminal(runId: String) async throws -> TerminalLink
    func stopRun(_ runId: String) async throws -> RunSummary
    /// Puts a Running run on standby (ruling E83).
    func pauseRun(runId: String) async throws
}

extension LiveDaemonClient: TerminalClient {
    public func attachTerminal(runId: String) async throws -> TerminalLink {
        let handle = try await attachHandle(runId: runId)
        return TerminalLink(handle: handle)
    }
}

/// Which buttons of the Terminal tab work, from the run's state (ruling E79).
public enum TerminalToolbar {
    /// Play attaches to a run that can be attached. On an ended run it resumes instead
    /// (`playResumes`); on a run that is queued or starting it waits.
    public static func playEnabled(_ state: RunState, attached: Bool) -> Bool {
        attachable(state) && !attached
    }

    /// Whether Play on a run in `state` resumes it (ruling E81): it has ended.
    public static func playResumes(_ state: RunState) -> Bool { !Formatting.isActive(state) }

    /// The label and help of Play for a run in `state`.
    public static func playLabel(_ state: RunState) -> String {
        playResumes(state) ? "Resume the run" : "Attach to the run"
    }

    public static func stopEnabled(_ state: RunState) -> Bool { Formatting.isActive(state) }

    /// True when the daemon lets a terminal attach: the run is Running or on standby. A run
    /// that is queued or starting has no terminal yet, and the daemon refuses the attach.
    public static func attachable(_ state: RunState) -> Bool {
        state == .running || state == .paused
    }

    /// The identity of the terminal view. It changes with each Play and when the run becomes
    /// attachable, so a tab opened on a run that was still starting gets a new view, which
    /// attaches, the moment the run is Running.
    public static func screenIdentity(generation: Int, state: RunState) -> String {
        "\(generation)-\(attachable(state) ? "live" : "waiting")"
    }

    /// Pause puts a Running run on standby (ruling E83). A run already on standby, or one that
    /// has not started or has ended, cannot be paused.
    public static func pauseEnabled(_ state: RunState) -> Bool { state == .running }

    public static let pauseHelp = "Pause the run"

    /// The state shown in the tab's toolbar: "Standby" for a paused run (ruling E82), else
    /// nothing, as before.
    public static func stateLabel(_ state: RunState) -> String? {
        state == .paused ? "Standby" : nil
    }

    /// The line under a run on standby. Typing still goes to the agent: the daemon wakes the
    /// run first (ruling E82).
    public static func stateNote(_ state: RunState) -> String? {
        state == .paused ? "Type to wake it." : nil
    }
}

/// The state of one Terminal tab: attach, detach and stop.
@MainActor @Observable public final class RunTerminalModel {
    public enum Phase: Equatable, Sendable {
        case idle
        case connecting
        case attached
        /// The run's terminal closed. The text says how, when the agent's exit is known.
        case ended(String?)
        case failed(String)
    }

    public private(set) var phase = Phase.idle
    public private(set) var stopError: String?
    public private(set) var pauseError: String?
    public let runId: String
    private let client: (any TerminalClient)?
    private var link: TerminalLink?
    private var size: (cols: Int, rows: Int)?
    private var attachTask: Task<Void, Never>?

    public init(runId: String, client: (any TerminalClient)?) {
        self.runId = runId
        self.client = client
    }

    /// True when the app has a daemon to ask.
    public var hasDaemon: Bool { client != nil }

    /// Attaches and hands each chunk of guarded output to `onOutput`. Does nothing when a
    /// terminal is attached or being attached.
    public func attach(onOutput: @escaping @MainActor (Data) -> Void) {
        guard let client, attachTask == nil else { return }
        phase = .connecting
        let runId = runId
        attachTask = Task { [weak self] in
            do {
                let link = try await client.attachTerminal(runId: runId)
                guard let self, !Task.isCancelled else {
                    link.close()
                    return
                }
                self.link = link
                self.phase = .attached
                // The first resize makes the program redraw (ruling E76).
                if let size = self.size { link.resize(cols: size.cols, rows: size.rows) }
                for await data in link.output { onOutput(data) }
                guard !Task.isCancelled else { return }
                self.finish(link)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.attachTask = nil
                self.phase = .failed(Self.text(error))
            }
        }
    }

    /// Leaves the terminal. The run goes on.
    public func detach() {
        attachTask?.cancel()
        attachTask = nil
        link?.close()
        link = nil
        if phase == .attached || phase == .connecting { phase = .idle }
    }

    /// Keys from the person, to the agent.
    public func send(_ bytes: [UInt8]) { link?.send(bytes) }

    /// The size of the screen in cells. Kept for the attach, sent now when attached.
    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        size = (cols, rows)
        link?.resize(cols: cols, rows: rows)
    }

    /// Ends the run (ruling E79).
    public func stop() async {
        guard let client else { return }
        stopError = nil
        do { _ = try await client.stopRun(runId) } catch { stopError = Self.text(error) }
    }

    /// Puts the run on standby (ruling E83). The terminal stays attached; the next key wakes it.
    public func pause() async {
        guard let client else { return }
        pauseError = nil
        do { try await client.pauseRun(runId: runId) } catch { pauseError = Self.text(error) }
    }

    private func finish(_ link: TerminalLink) {
        guard self.link === link else { return }
        self.link = nil
        attachTask = nil
        phase = .ended(link.exitStatus.map(Self.exitText))
    }

    static func exitText(_ status: (code: Int, signal: Int)) -> String {
        status.signal == 0
            ? "The agent ended with code \(status.code)."
            : "The agent ended with signal \(status.signal)."
    }

    private static func text(_ error: any Error) -> String {
        (error as? AviaryError)?.message ?? error.localizedDescription
    }
}
