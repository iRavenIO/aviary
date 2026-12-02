import Darwin
import Foundation
import Synchronization

// The driver of plan task 17: starts a program on a pty or on pipes, reads what it writes with a
// deadline, sends bytes, resizes the pty and sends signals. The run scenarios use it to drive
// the built `aviary`. Nothing here boots a VM.

/// How the driven program's standard streams are connected.
enum DriverMode: Sendable, Equatable {
    /// One pty for all three streams. The program gets it as its controlling terminal.
    case pty(rows: UInt16, columns: UInt16)
    /// Three pipes: input, output and error apart.
    case pipes
}

/// How a program ended.
struct ProgramExit: Sendable, Equatable, CustomStringConvertible {
    /// The exit code, or nil when a signal ended the program.
    let code: Int32?
    let signal: Int32?

    /// The status a shell shows: the code, or 128 plus the signal number.
    var shellStatus: Int32 { code ?? (128 + (signal ?? 0)) }

    var description: String {
        if let code { return "exit \(code)" }
        return "signal \(signal ?? 0)"
    }

    /// Reads a `wait` status the way the C macros do.
    init(waitStatus status: Int32) {
        let low = status & 0x7f
        if low == 0 {
            code = (status >> 8) & 0xff
            signal = nil
        } else {
            code = nil
            signal = low
        }
    }
}

/// A program the runner started and drives.
final class DrivenProgram: Sendable {
    private struct State {
        var output: [UInt8] = []
        var errors: [UInt8] = []
        var input: Int32
        var status: ProgramExit?
        var readersLeft: Int
    }

    let pid: pid_t
    let mode: DriverMode
    private let master: Int32
    private let state: Mutex<State>

    /// Starts `executable`. Every environment variable is given; nothing is inherited.
    static func start(
        _ executable: String, _ arguments: [String], environment: [String: String],
        directory: URL? = nil, mode: DriverMode
    ) throws -> DrivenProgram {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        var flags = Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)
        if let directory {
            posix_spawn_file_actions_addchdir_np(&actions, directory.path)
        }
        // The child gets default signals and an empty mask, whatever the runner has set.
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        flags |= Int32(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        var master: Int32 = -1
        var heldSlave: Int32 = -1
        var inputWrite: Int32 = -1
        var outputRead: Int32 = -1
        var errorRead: Int32 = -1
        var childEnds: [Int32] = []
        var launch = (executable, arguments)
        switch mode {
        case .pty(let rows, let columns):
            master = posix_openpt(O_RDWR | O_NOCTTY)
            guard master >= 0, grantpt(master) == 0, unlockpt(master) == 0,
                let name = ptsname(master)
            else { throw ScenarioFailure("The runner could not open a pty: errno \(errno).") }
            _ = fcntl(master, F_SETFD, FD_CLOEXEC)
            // The size is set through a slave the runner holds open until the child has its own,
            // so the kernel does not reset it when the child opens the slave.
            heldSlave = open(String(cString: name), O_RDWR | O_NOCTTY)
            var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(heldSlave >= 0 ? heldSlave : master, UInt(TIOCSWINSZ), &size)
            // A new session. The file action below opens the slave before the session exists,
            // so it gives no controlling terminal. A shell therefore opens the slave again as
            // the session leader and then becomes the program (same process): the pty is the
            // controlling terminal and a resize reaches the program as SIGWINCH.
            flags |= Int32(POSIX_SPAWN_SETSID)
            let slave = String(cString: name)
            launch = (
                "/bin/sh",
                ["-c", "exec 0<>\"$0\" 1>&0 2>&0; exec \"$@\"", slave, executable] + arguments
            )
            posix_spawn_file_actions_addopen(&actions, 0, slave, O_RDWR, 0)
            posix_spawn_file_actions_adddup2(&actions, 0, 1)
            posix_spawn_file_actions_adddup2(&actions, 0, 2)
            inputWrite = master
        case .pipes:
            var input: [Int32] = [0, 0]
            var output: [Int32] = [0, 0]
            var error: [Int32] = [0, 0]
            guard pipe(&input) == 0, pipe(&output) == 0, pipe(&error) == 0 else {
                throw ScenarioFailure("The runner could not make pipes: errno \(errno).")
            }
            posix_spawn_file_actions_adddup2(&actions, input[0], 0)
            posix_spawn_file_actions_adddup2(&actions, output[1], 1)
            posix_spawn_file_actions_adddup2(&actions, error[1], 2)
            childEnds = [input[0], output[1], error[1]]
            inputWrite = input[1]
            outputRead = output[0]
            errorRead = error[0]
            for fd in [input[1], output[0], error[0]] { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        }
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var pid: pid_t = 0
        let argv = ([launch.0] + launch.1).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv + envp { free(pointer) }
        }
        let result = posix_spawn(&pid, launch.0, &actions, &attributes, argv, envp)
        for fd in childEnds { close(fd) }
        if heldSlave >= 0 { close(heldSlave) }
        guard result == 0 else {
            if master >= 0 { close(master) }
            for fd in [inputWrite, outputRead, errorRead] where fd >= 0 { close(fd) }
            throw ScenarioFailure("The runner could not start \(executable): errno \(result).")
        }
        let program = DrivenProgram(
            pid: pid, mode: mode, master: master, input: inputWrite,
            readers: mode == .pipes ? 2 : 1)
        if mode == .pipes {
            program.read(outputRead, into: \.output)
            program.read(errorRead, into: \.errors)
        } else {
            program.read(master, into: \.output)
        }
        return program
    }

    private init(pid: pid_t, mode: DriverMode, master: Int32, input: Int32, readers: Int) {
        self.pid = pid
        self.mode = mode
        self.master = master
        state = Mutex(State(input: input, readersLeft: readers))
    }

    /// One thread per stream: reads until the end, then counts itself out.
    private func read(_ fd: Int32, into field: WritableKeyPath<State, [UInt8]> & Sendable) {
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { break }
                state.withLock { $0[keyPath: field].append(contentsOf: buffer[0..<count]) }
            }
            if mode == .pipes { close(fd) }
            state.withLock { $0.readersLeft -= 1 }
        }
    }

    // MARK: Reading

    /// Everything written to the terminal, or to standard output in pipe mode.
    var bytes: [UInt8] { state.withLock { $0.output } }
    /// Everything written to standard error in pipe mode.
    var errorBytes: [UInt8] { state.withLock { $0.errors } }
    var text: String { String(decoding: bytes, as: UTF8.self) }
    var errorText: String { String(decoding: errorBytes, as: UTF8.self) }

    /// The text from byte offset `mark`.
    func text(after mark: Int) -> String {
        let all = bytes
        return String(decoding: all[min(mark, all.count)...], as: UTF8.self)
    }

    /// Waits until `needle` has appeared after `mark`. Returns the offset just after it, to use
    /// as the next mark. Fails after `timeout` with the tail of the output.
    @discardableResult
    func wait(
        for needle: String, after mark: Int = 0, timeout: Duration, what: String? = nil
    ) async throws -> Int {
        let wanted = Array(needle.utf8)
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: timeout)
        while true {
            let all = bytes
            if let found = Self.find(wanted, in: all, from: mark) { return found + wanted.count }
            if clock.now >= end || exited != nil {
                // One more look, in case the output arrived with the exit.
                try? await Task.sleep(for: .milliseconds(100))
                if let found = Self.find(wanted, in: bytes, from: mark) {
                    return found + wanted.count
                }
                let why = exited.map { "the program ended first (\($0))" } ?? "no answer in time"
                throw ScenarioFailure(
                    "\(what ?? "Waiting for \"\(needle)\""): \(why). Last output: "
                        + Self.tail(all))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func find(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count,
            start <= haystack.count - needle.count
        else { return nil }
        for index in start...(haystack.count - needle.count)
        where haystack[index] == needle[0]
            && Array(haystack[index..<index + needle.count]) == needle
        {
            return index
        }
        return nil
    }

    /// The last 300 bytes, made printable.
    static func tail(_ bytes: [UInt8]) -> String {
        let cut = bytes.suffix(300)
        let text = String(decoding: cut, as: UTF8.self)
        return "\"" + text.debugDescription.dropFirst().dropLast() + "\""
    }

    // MARK: Sending

    func send(_ bytes: [UInt8]) {
        let fd = state.withLock { $0.input }
        guard fd >= 0 else { return }
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress, $0.count)
            }
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { return }
            offset += count
        }
    }

    func send(_ text: String) { send(Array(text.utf8)) }

    /// Ends the input: closes the pipe, or sends Ctrl-D on a pty.
    func closeInput() {
        if mode == .pipes {
            let fd = state.withLock { state -> Int32 in
                defer { state.input = -1 }
                return state.input
            }
            if fd >= 0 { close(fd) }
        } else {
            send([0x04])
        }
    }

    /// Changes the pty's size. The kernel sends SIGWINCH to the foreground process group.
    func resize(rows: UInt16, columns: UInt16) {
        guard master >= 0 else { return }
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, UInt(TIOCSWINSZ), &size)
    }

    func signal(_ number: Int32) {
        if exited == nil { kill(pid, number) }
    }

    // MARK: Ending

    /// The exit, when the program has ended. Reaps it on the first call that sees it.
    var exited: ProgramExit? {
        state.withLock { state in
            if let status = state.status { return status }
            var raw: Int32 = 0
            let result = waitpid(pid, &raw, WNOHANG)
            guard result == pid else { return nil }
            state.status = ProgramExit(waitStatus: raw)
            return state.status
        }
    }

    /// Waits for the end, then for the readers to drain.
    func waitForExit(timeout: Duration) async throws -> ProgramExit {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: timeout)
        while true {
            if let status = exited {
                for _ in 0..<50 where state.withLock({ $0.readersLeft }) > 0 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                return status
            }
            if clock.now >= end {
                throw ScenarioFailure(
                    "The program did not end within \(Int(timeout.secondsValue)) s. Last output: "
                        + Self.tail(bytes))
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Ends the program for good: SIGTERM, then SIGKILL after `grace`. Safe to call twice.
    func terminate(grace: Duration = .seconds(2)) async {
        if exited == nil {
            kill(pid, SIGTERM)
            let clock = ContinuousClock()
            let end = clock.now.advanced(by: grace)
            while exited == nil && clock.now < end {
                try? await Task.sleep(for: .milliseconds(20))
            }
            if exited == nil {
                kill(pid, SIGKILL)
                for _ in 0..<100 where exited == nil {
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
        }
        let fd = state.withLock { state -> Int32 in
            defer { state.input = -1 }
            return state.input
        }
        if fd >= 0 { close(fd) }
    }
}
