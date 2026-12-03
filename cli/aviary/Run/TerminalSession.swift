import AviaryKit
import Darwin
import Dispatch
import Foundation

// The CLI side of the terminal channel (spec 14.2, amendment B1; plan rulings R5, R14, R15).
//
// The session owns the daemon's socket and the three standard descriptors for as long as the
// run lasts. Waiting uses one `poll(2)` call over the socket, stdin and a wake pipe, so there is
// no timer and no busy loop: a key press is read and sent in the same wake-up.

/// A signal the session reacts to.
enum SessionSignal: UInt8, Sendable, CaseIterable {
    case interrupt = 1
    case terminate = 2
    case hangUp = 3
    case windowChange = 4

    var number: Int32 {
        switch self {
        case .interrupt: SIGINT
        case .terminate: SIGTERM
        case .hangUp: SIGHUP
        case .windowChange: SIGWINCH
        }
    }
}

/// Where the session gets its signals. Tests use a fake that never signals the process.
protocol SessionSignalSource: AnyObject, Sendable {
    /// Starts delivery. `deliver` may be called from any thread.
    func start(_ deliver: @escaping @Sendable (SessionSignal) -> Void)
    func stop()
}

/// The real source: Dispatch signal sources for SIGINT, SIGTERM, SIGHUP and SIGWINCH.
final class SystemSignalSource: SessionSignalSource, @unchecked Sendable {
    private var sources: [DispatchSourceSignal] = []
    private var saved: [Int32: sig_t?] = [:]

    func start(_ deliver: @escaping @Sendable (SessionSignal) -> Void) {
        for signal in SessionSignal.allCases {
            saved[signal.number] = Darwin.signal(signal.number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(
                signal: signal.number, queue: DispatchQueue.global())
            source.setEventHandler { deliver(signal) }
            source.resume()
            sources.append(source)
        }
    }

    func stop() {
        for source in sources { source.cancel() }
        sources = []
        for (number, handler) in saved { _ = Darwin.signal(number, handler ?? SIG_DFL) }
        saved = [:]
    }
}

/// The three standard descriptors, injected.
struct StandardDescriptors: Sendable {
    var input: Int32
    var output: Int32
    var error: Int32

    static let process = StandardDescriptors(
        input: STDIN_FILENO, output: STDOUT_FILENO, error: STDERR_FILENO)
}

/// How a session ended.
enum TerminalSessionResult: Sendable, Equatable {
    /// The agent ended. `status` follows R15: its code, or 128 plus the signal.
    case exited(status: Int32)
    /// The daemon's socket closed with no exit frame. The caller exits 75.
    case daemonGone
    /// The CLI got SIGTERM or SIGHUP, forwarded it, and no exit frame came in time.
    case abandoned(SessionSignal)
    /// A guest terminal left alone: SIGTERM or SIGHUP (`signal`), or the end of its input (nil).
    /// Nothing was sent to the agent, and the run goes on for the other terminals (review B-1).
    case detached(SessionSignal?)
    /// The person pressed the detach key (`DetachKeyScanner`, F2). Nothing was sent to the
    /// agent for it, only this terminal closes, and the run goes on. A clean leave: exit 0.
    case detachKey

    /// The process exit status, as R15 says.
    var exitStatus: Int32 {
        switch self {
        case .exited(let status): status
        case .daemonGone: 75
        case .abandoned(let signal): 128 + signal.number
        // Spec is silent: a detach by signal exits 128 plus the signal, like a stopped run; a
        // detach by the end of input is a clean leave and exits 0.
        case .detached(let signal): signal.map { 128 + $0.number } ?? 0
        case .detachKey: 0
        }
    }
}

final class TerminalSession: @unchecked Sendable {
    private let daemon: Int32
    private let standard: StandardDescriptors
    private let filterOn: Bool
    private let signals: SessionSignalSource
    private let exitWait: TimeInterval
    /// An attached terminal is a guest: its hangup, termination and end of input close this
    /// terminal alone and are never sent to the agent (T13, B-1).
    private let guest: Bool

    private var wake: (read: Int32, write: Int32) = (-1, -1)
    private var saved: termios?
    private var stdoutOpen = true
    private var stderrOpen = true
    private var outputFilter = TerminalFilter()
    private var errorFilter = TerminalFilter()
    private var decoder = TerminalFrame.makeDecoder()
    /// Scans the input for the detach key; only when stdin is a terminal (F2). Input from a
    /// pipe or a file passes through unchanged, so a script's bytes are never taken.
    private var detachKey: DetachKeyScanner?
    /// How long the start of a key sequence is held for the rest before it is sent as it is.
    static let heldInputWait: Int32 = 50
    /// When the scanner began to hold its current start of a sequence (monotonic nanoseconds).
    private var heldSince: UInt64?

    static func millisecondsSince(_ start: UInt64) -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        return Int32(clamping: (now &- start) / 1_000_000)
    }

    /// `exitWait` is how long to wait for the exit frame after SIGTERM or SIGHUP.
    init(
        daemon: Int32, standard: StandardDescriptors = .process, filterOn: Bool,
        signals: SessionSignalSource = SystemSignalSource(), exitWait: TimeInterval = 2,
        guest: Bool = false
    ) {
        self.guest = guest
        self.daemon = daemon
        self.standard = standard
        self.filterOn = filterOn
        self.signals = signals
        self.exitWait = exitWait
    }

    /// Runs the session until the agent ends. Throws when the daemon sends a bad frame.
    func run() throws -> TerminalSessionResult {
        var pipeFds: [Int32] = [0, 0]
        guard pipe(&pipeFds) == 0 else { throw POSIXError(POSIXError.Code(rawValue: errno)!) }
        wake = (pipeFds[0], pipeFds[1])
        for fd in pipeFds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(wake.read, F_SETFL, O_NONBLOCK)

        // A closed stdout or a closed daemon socket must not kill the process.
        let oldPipe = Darwin.signal(SIGPIPE, SIG_IGN)
        var on: Int32 = 1
        setsockopt(daemon, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        let writeFd = wake.write
        signals.start { signal in
            var byte = signal.rawValue
            _ = Darwin.write(writeFd, &byte, 1)
        }
        let stdinIsTerminal = isatty(standard.input) == 1
        if stdinIsTerminal {
            enterRawMode()
            detachKey = DetachKeyScanner()
        }

        defer {
            signals.stop()
            restoreTerminal()
            _ = Darwin.signal(SIGPIPE, oldPipe)
            close(wake.read)
            close(wake.write)
        }

        sendResize()
        return try loop()
    }

    // MARK: Terminal mode

    private func enterRawMode() {
        var original = termios()
        guard tcgetattr(standard.input, &original) == 0 else { return }
        var raw = original
        cfmakeraw(&raw)
        guard tcsetattr(standard.input, TCSANOW, &raw) == 0 else { return }
        saved = original
    }

    /// Turns off the modes the agent may have turned on, for a terminal the agent keeps (F2,
    /// review Medium 1). CAN ends any sequence the agent left half written. Then: the kitty
    /// keyboard flags are cleared and their stack popped, modifyOtherKeys off, bracketed paste
    /// off, mouse reporting off, the main screen back and the cursor shown. The flags are
    /// cleared again on the main screen, as kitty keeps one stack per screen. ESC 7 before
    /// `CSI ? 1049 l` saves the cursor, so a terminal that is already on the main screen does
    /// not move it to the place saved when the agent last switched screens.
    static let modeReset: [UInt8] = Array(
        ("\u{18}\u{1B}[=0u\u{1B}[<99u\u{1B}[>4;0m\u{1B}[?2004l"
            + "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l"
            + "\u{1B}7\u{1B}[?1049l\u{1B}[=0u\u{1B}[<99u\u{1B}[?25h").utf8)

    /// Leaves while the agent still runs: resets the terminal's modes when stdout is a terminal,
    /// then restores the terminal's settings.
    private func leave(_ result: TerminalSessionResult) -> TerminalSessionResult {
        if isatty(standard.output) == 1 { write(Self.modeReset, output: true) }
        restoreTerminal()
        return result
    }

    private func restoreTerminal() {
        guard var original = saved else { return }
        saved = nil
        while tcsetattr(standard.input, TCSADRAIN, &original) != 0 && errno == EINTR {}
    }

    private func sendResize() {
        guard isatty(standard.output) == 1 else { return }
        var size = winsize()
        guard ioctl(standard.output, TIOCGWINSZ, &size) == 0, size.ws_row > 0, size.ws_col > 0
        else { return }
        send(.resize(rows: Int(size.ws_row), columns: Int(size.ws_col)))
    }

    // MARK: Main loop

    private func loop() throws -> TerminalSessionResult {
        var inputOpen = true
        var deadline: Date?
        var pending: SessionSignal?
        let outputIsTerminal = filterOn && isatty(standard.output) == 1
        let errorIsTerminal = filterOn && isatty(standard.error) == 1
        var daemonOpen = true
        var buffer = [UInt8](repeating: 0, count: GuestLimits.terminalPayloadBytes)

        while true {
            var fds = [
                pollfd(fd: daemon, events: Int16(POLLIN), revents: 0),
                pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0),
                pollfd(
                    fd: inputOpen ? standard.input : -1, events: Int16(POLLIN), revents: 0),
            ]
            var timeout: Int32 = -1
            if let deadline {
                let left = deadline.timeIntervalSinceNow
                if left <= 0 { return .abandoned(pending ?? .terminate) }
                timeout = Int32(min(left * 1000 + 1, Double(Int32.max)))
            }
            if detachKey?.isHolding == true, let heldSince {
                // The wait for the rest of a held start counts from when it was first held, not
                // from this turn of the loop, so the agent's output cannot stretch it (Low 1).
                let left = Int32(max(0, Self.heldInputWait - Self.millisecondsSince(heldSince)))
                timeout = timeout < 0 ? left : min(timeout, left)
            }
            let ready = poll(&fds, nfds_t(fds.count), timeout)
            if ready < 0 {
                if errno == EINTR { continue }
                return .daemonGone
            }
            let inputReady =
                inputOpen && ready > 0 && fds[2].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0
            if !inputReady, detachKey?.isHolding == true, let heldSince,
                Self.millisecondsSince(heldSince) >= Self.heldInputWait
            {
                // No more input came in time: the held start of a sequence was not the key.
                if let held = detachKey?.flush() { sendData(held) }
                self.heldSince = nil
            }
            if ready == 0 { continue }

            if fds[1].revents & Int16(POLLIN) != 0 {
                while true {
                    var byte: UInt8 = 0
                    let count = Darwin.read(wake.read, &byte, 1)
                    if count < 0 && errno == EINTR { continue }
                    if count <= 0 { break }
                    guard let signal = SessionSignal(rawValue: byte) else { continue }
                    switch signal {
                    case .interrupt: send(.signal(.int))
                    case .windowChange: sendResize()
                    case .terminate, .hangUp:
                        if guest { return leave(.detached(signal)) }
                        if pending == nil {
                            pending = signal
                            // The agent was told to stop: the session now waits for its exit,
                            // and the detach key no longer leaves (Low 3).
                            if let held = detachKey?.flush() { sendData(held) }
                            detachKey = nil
                            heldSince = nil
                            send(signal == .terminate ? .signal(.term) : .signal(.hup))
                            restoreTerminal()
                            deadline = Date(timeIntervalSinceNow: exitWait)
                        }
                    }
                }
            }

            if inputReady {
                let count = readRetry(standard.input, &buffer)
                if count > 0 {
                    let bytes = Array(buffer[0..<count])
                    let wasHolding = detachKey?.isHolding == true
                    switch detachKey?.feed(bytes) ?? .pass(bytes) {
                    case .pass(let out):
                        sendData(out)
                        // A start held anew is timed from now; one still held keeps its time.
                        if detachKey?.isHolding != true {
                            heldSince = nil
                        } else if !wasHolding || heldSince == nil {
                            heldSince = DispatchTime.now().uptimeNanoseconds
                        }
                    case .detach(let before):
                        // Only this terminal leaves: no frame for the key, no signal, no end of
                        // input. The CLI then closes its own leg and the run goes on (E77).
                        sendData(before)
                        return leave(.detachKey)
                    }
                } else {
                    if let held = detachKey?.flush() { sendData(held) }
                    heldSince = nil
                    inputOpen = false
                    if guest { return leave(.detached(nil)) }
                    send(.endOfInput)
                }
            }

            if daemonOpen, fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                let count = readRetry(daemon, &buffer)
                if count <= 0 {
                    daemonOpen = false
                    flushFilters(outputIsTerminal, errorIsTerminal)
                    return .daemonGone
                }
                var input = buffer[0..<count]
                while let frame = try decode(&input) {
                    switch frame {
                    case .data(let bytes):
                        emit(bytes, output: true, filtered: outputIsTerminal)
                    case .stderr(let bytes):
                        emit(bytes, output: false, filtered: errorIsTerminal)
                    case .exit(let code, let signal):
                        flushFilters(outputIsTerminal, errorIsTerminal)
                        return .exited(status: Int32(signal == 0 ? code : 128 + signal))
                    default:
                        break
                    }
                }
            }
        }
    }

    private func decode(_ input: inout ArraySlice<UInt8>) throws -> TerminalFrame? {
        guard let frame = try decoder.next(from: &input) else { return nil }
        return try TerminalFrame.decode(frame: frame, direction: .fromGuest)
    }

    // MARK: Output

    private func emit(_ bytes: [UInt8], output: Bool, filtered: Bool) {
        var out = bytes
        if filtered {
            out = output ? outputFilter.filter(bytes) : errorFilter.filter(bytes)
        }
        write(out, output: output)
    }

    private func flushFilters(_ outputFiltered: Bool, _ errorFiltered: Bool) {
        if outputFiltered { write(outputFilter.finish(), output: true) }
        if errorFiltered { write(errorFilter.finish(), output: false) }
    }

    private func write(_ bytes: [UInt8], output: Bool) {
        guard !bytes.isEmpty, output ? stdoutOpen : stderrOpen else { return }
        let ok = Self.writeAll(output ? standard.output : standard.error, bytes)
        if !ok {
            if output { stdoutOpen = false } else { stderrOpen = false }
        }
    }

    /// Writes every byte, across short writes and EINTR. False on any other error (EPIPE).
    static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress, $0.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN {
                    var wait = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&wait, 1, 100)
                    continue
                }
                return false
            }
            offset += count
        }
        return true
    }

    /// Sends input bytes as data frames of at most the payload limit (a held tail can make one
    /// read a little longer than the buffer).
    private func sendData(_ bytes: [UInt8]) {
        var start = 0
        while start < bytes.count {
            let end = min(bytes.count, start + GuestLimits.terminalPayloadBytes)
            send(.data(Array(bytes[start..<end])))
            start = end
        }
    }

    private func send(_ frame: TerminalFrame) {
        guard let encoded = try? frame.frame(direction: .toGuest).encoded() else { return }
        _ = Self.writeAll(daemon, encoded)
    }

    private func readRetry(_ fd: Int32, _ buffer: inout [UInt8]) -> Int {
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            return count
        }
    }
}
