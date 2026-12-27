import Darwin
import Foundation

// First-test fixes F1: the token reader and the pseudo terminal runner, shared by the
// app and the CLI. Nothing here logs or writes the output. The token lives in bytes, in memory
// only, and is overwritten after use.

// MARK: Reading the token from terminal output

/// Finds a token in the bytes a terminal prints. Feed it chunks in any split. It drops terminal
/// control codes (CSI, OSC and other escape sequences, carriage returns and the other control
/// bytes), and takes the longest run of `[A-Za-z0-9_-]` that starts with `tokenPrefix` and has at
/// least 20 characters after the prefix. A run counts once a byte that is not part of it follows,
/// or at `finish()`. When two runs qualify, the longer one wins; at the same length the first
/// stays, so a cut redraw never replaces a whole token. A CSI code that moves the cursor (final
/// byte `A` to `H`, `d` or `f`) ends a run like a space, so the text after a cursor move is never
/// joined to the token.
///
/// A newline inside a run ends the run. A terminal that wraps a long token at its
/// width would break it, so the host command runs in a terminal at least 200 columns wide.
///
/// The reader keeps only the run in progress and the best token, in two fixed buffers of
/// `capacity` bytes (far under 64 KiB). It never logs. `clear()` overwrites both buffers.
public final class SignInTokenReader: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var description: String { "SignInTokenReader" }
    public var debugDescription: String { "SignInTokenReader" }
    /// No child is shown, so `dump` and a debugger summary never print a buffer.
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    public static let minimumAfterPrefix = 20
    /// The longest run kept. A longer run cannot be a token and is dropped.
    public static let capacity = 4096

    private enum Escape { case ground, esc, escIntermediate, csi, string, stringEsc }

    private let prefix: [UInt8]
    private let run: UnsafeMutablePointer<UInt8>
    private let best: UnsafeMutablePointer<UInt8>
    private var runCount = 0
    private var bestCount = 0
    private var overflow = false
    private var escape = Escape.ground
    private var stringBytes = 0

    public init(tokenPrefix: String) {
        prefix = Array(tokenPrefix.utf8)
        run = .allocate(capacity: Self.capacity)
        best = .allocate(capacity: Self.capacity)
        run.initialize(repeating: 0, count: Self.capacity)
        best.initialize(repeating: 0, count: Self.capacity)
    }

    deinit {
        clear()
        run.deallocate()
        best.deallocate()
    }

    /// Bytes held now: the run in progress and the best token.
    public var bufferedCount: Int { runCount + bestCount }

    /// Whether a qualifying token was kept, without making a copy of it.
    public var hasToken: Bool { bestCount > 0 }

    /// The best token so far, as a new copy, or nil.
    public var token: Data? {
        bestCount == 0 ? nil : Data(UnsafeBufferPointer(start: best, count: bestCount))
    }

    /// Takes the next chunk. Returns the token when a run that ended in this chunk qualified,
    /// otherwise nil.
    @discardableResult
    public func feed(_ chunk: Data) -> Data? {
        var found = false
        for byte in chunk where process(byte) { found = true }
        return found ? token : nil
    }

    /// The output ended: the run in progress ends too. Returns the token when that run qualified.
    @discardableResult
    public func finish() -> Data? {
        closeRun() ? token : nil
    }

    /// Overwrites both buffers and forgets everything.
    public func clear() {
        _ = memset_s(run, Self.capacity, 0, Self.capacity)
        _ = memset_s(best, Self.capacity, 0, Self.capacity)
        runCount = 0
        bestCount = 0
        overflow = false
        escape = .ground
        stringBytes = 0
    }

    /// A copy of both whole buffers, for tests that look for left-over bytes.
    /// Public only so the tests of the app and the CLI can check the wipe; it holds no more than
    /// `token` already gives.
    public func storageForTests() -> [UInt8] {
        Array(UnsafeBufferPointer(start: run, count: Self.capacity))
            + Array(UnsafeBufferPointer(start: best, count: Self.capacity))
    }

    // MARK: Parts

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: true
        default: false
        }
    }

    /// Returns true when this byte closed a qualifying run.
    private func process(_ input: UInt8) -> Bool {
        let byte = input
        while true {
            switch escape {
            case .ground:
                if byte == 0x1B {
                    escape = .esc
                    return false
                }
                if Self.isTokenByte(byte) {
                    if runCount < Self.capacity {
                        run[runCount] = byte
                        runCount += 1
                    } else {
                        overflow = true
                    }
                    return false
                }
                // Carriage returns and the other control bytes vanish; a newline and a tab
                // separate, like any other byte that is not part of a token.
                if byte == 0x0D || (byte < 0x20 && byte != 0x0A && byte != 0x09) || byte == 0x7F {
                    return false
                }
                return closeRun()
            case .esc:
                switch byte {
                case 0x5B: escape = .csi
                case 0x5D, 0x50, 0x58, 0x5E, 0x5F:
                    escape = .string
                    stringBytes = 0
                case 0x20...0x2F: escape = .escIntermediate
                case 0x1B: escape = .esc
                default: escape = .ground
                }
                return false
            case .escIntermediate:
                if !(0x20...0x2F).contains(byte) { escape = .ground }
                return false
            case .csi:
                switch byte {
                case 0x41...0x48, 0x64, 0x66:
                    // A cursor move: what follows is not next to the run on screen.
                    escape = .ground
                    return closeRun()
                case 0x40...0x7E: escape = .ground
                case 0x20...0x3F: break
                case 0x1B: escape = .esc
                default: escape = .ground
                }
                return false
            case .string:
                if byte == 0x07 {
                    escape = .ground
                } else if byte == 0x1B {
                    escape = .stringEsc
                } else {
                    stringBytes += 1
                    if stringBytes > 4096 { escape = .ground }
                }
                return false
            case .stringEsc:
                if byte == 0x5C {
                    escape = .ground
                    return false
                }
                escape = .esc
                continue  // the byte starts a new sequence
            }
        }
    }

    /// Ends the run in progress. True when it qualified and became the best token.
    private func closeRun() -> Bool {
        defer {
            if runCount > 0 { _ = memset_s(run, runCount, 0, runCount) }
            runCount = 0
            overflow = false
        }
        guard !overflow, !prefix.isEmpty, runCount >= prefix.count + Self.minimumAfterPrefix
        else { return false }
        for index in 0..<prefix.count where run[index] != prefix[index] { return false }
        guard runCount > bestCount else { return false }
        if bestCount > 0 { _ = memset_s(best, bestCount, 0, bestCount) }
        best.update(from: run, count: runCount)
        bestCount = runCount
        return true
    }
}

// MARK: Running the command on the Mac

/// A command running in a pseudo terminal on the Mac.
public protocol SignInHostProcess: AnyObject, Sendable {
    /// Everything the command prints, in order. It ends when the terminal closes.
    var output: AsyncStream<Data> { get }
    /// Types bytes into the terminal.
    func send(_ bytes: Data)
    func resize(columns: Int, rows: Int)
    /// Ends the command and closes the terminal. Safe to call twice.
    func terminate()
    /// The exit code once the command ended; 128 plus the signal number after a signal.
    func waitForExit() async -> Int32
}

/// Starts a sign-in command. Tests use a fake; the app uses `LiveSignInHostCommand`.
public protocol SignInHostCommand: Sendable {
    /// Starts `argv` in a pseudo terminal. `argv` comes only from the daemon's reply and is never
    /// given to a shell.
    func start(argv: [String], columns: Int, rows: Int) throws -> any SignInHostProcess
}

/// Runs the command through `/usr/bin/env`, which finds the program on the person's PATH plus the
/// usual folders of a Homebrew or Claude install. The command gets a small environment of its
/// own, never the whole environment of the app, so no Aviary secret reaches it.
public struct LiveSignInHostCommand: SignInHostCommand {
    private let baseEnvironment: [String: String]
    private let home: String

    /// - Parameters:
    ///   - environment: the person's environment; the process's own by default.
    ///   - home: the home folder, for the `~` folders of PATH.
    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) {
        baseEnvironment = environment
        self.home = home
    }

    /// The environment of the command: a short list of names, not a copy of the app's own.
    public func commandEnvironment() -> [String: String] {
        var result: [String: String] = [:]
        for name in ["HOME", "USER", "LOGNAME", "SHELL", "LANG", "TMPDIR"] {
            if let value = baseEnvironment[name] { result[name] = value }
        }
        for (name, value) in baseEnvironment where name.hasPrefix("LC_") { result[name] = value }
        result["HOME"] = result["HOME"] ?? home
        result["TERM"] = "xterm-256color"
        let extra = [
            "/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.claude/local",
        ]
        // Only absolute folders: the program never comes from the app's working folder.
        let person = (baseEnvironment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        var seen = Set<String>()
        result["PATH"] = (person + extra).filter { seen.insert($0).inserted }
            .joined(separator: ":")
        return result
    }

    public func start(argv: [String], columns: Int, rows: Int) throws -> any SignInHostProcess {
        guard let program = argv.first, !program.isEmpty, !program.hasPrefix("-"),
            !program.contains("="), !program.contains("/")
        else { throw AviaryError(.configInvalid, message: "The sign-in command is not valid.") }
        guard !argv.contains(where: { $0.contains("\0") }) else {
            throw AviaryError(.configInvalid, message: "The sign-in command is not valid.")
        }
        return try LiveSignInHostProcess(
            argv: ["env"] + argv, environment: commandEnvironment(), columns: columns,
            rows: rows)
    }
}

/// The running command. One reader thread feeds `output`; one reaper thread collects the exit.
final class LiveSignInHostProcess: SignInHostProcess, @unchecked Sendable {
    let output: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var master: Int32
    private var masterOpen = true
    private var closing = false
    /// Set once, in `init`, before anyone else has the object.
    private var pid: pid_t = 0
    private var exitCode: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    init(argv: [String], environment: [String: String], columns: Int, rows: Int) throws {
        var size = winsize(
            ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: columns), ws_xpixel: 0,
            ws_ypixel: 0)
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        guard openpty(&masterFD, &slaveFD, nil, nil, &size) == 0 else {
            throw AviaryError(.internal, message: "Could not open a terminal.")
        }
        // Not `ttyname`: it looks the name up in tables of the whole process, and fails or gives
        // another terminal's name when two commands start at the same time.
        var name = [CChar](repeating: 0, count: 128)
        guard ptsname_r(masterFD, &name, name.count) == 0 else {
            close(masterFD)
            close(slaveFD)
            throw AviaryError(.internal, message: "Could not open a terminal.")
        }

        let slaveName = String(cString: name)

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        // A new session, then the terminal opened as file 0 becomes its controlling terminal.
        posix_spawn_file_actions_addopen(&actions, 0, slaveName, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argvC = argv.map { strdup($0) } + [nil]
        let envC = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argvC { free(pointer) }
            for pointer in envC { free(pointer) }
        }
        _ = fcntl(masterFD, F_SETFL, fcntl(masterFD, F_GETFL) | O_NONBLOCK)
        master = masterFD
        (output, continuation) = AsyncStream.makeStream(of: Data.self)
        // The reader runs before the command starts: macOS waits only a moment for the output of
        // a command that ended to be read, and then throws it away.
        let reading = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [self] in
            reading.signal()
            readLoop()
        }
        reading.wait()

        var child: pid_t = 0
        let status = posix_spawn(&child, "/usr/bin/env", &actions, &attributes, argvC, envC)
        close(slaveFD)
        guard status == 0 else {
            // The reader closes the terminal.
            lock.withLock { closing = true }
            throw AviaryError(.internal, message: "Could not start the sign-in command.")
        }
        pid = child
        Thread.detachNewThread { [self] in reap() }
    }

    private func readLoop() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            lock.lock()
            let stop = closing
            let fd = master
            lock.unlock()
            if stop { break }
            var watched = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&watched, 1, 100)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { continue }
            if watched.revents & Int16(POLLIN) != 0 {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 {
                    continuation.yield(Data(buffer[0..<count]))
                    continue
                }
                if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                break
            }
            if watched.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { break }
        }
        buffer.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
        }
        lock.lock()
        if masterOpen {
            close(master)
            masterOpen = false
        }
        lock.unlock()
        continuation.finish()
    }

    private func reap() {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR {
                status = 127 << 8
                break
            }
        }
        let code: Int32 = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
        lock.lock()
        exitCode = code
        let pending = waiters
        waiters = []
        lock.unlock()
        for waiter in pending { waiter.resume(returning: code) }
    }

    func send(_ bytes: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard masterOpen, !closing else { return }
        var offset = 0
        var retries = 0
        bytes.withUnsafeBytes { raw in
            while offset < raw.count, retries < 50 {
                let written = write(master, raw.baseAddress! + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && (errno == EAGAIN || errno == EINTR) {
                    retries += 1
                    usleep(2000)
                } else {
                    break
                }
            }
        }
    }

    func resize(columns: Int, rows: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard masterOpen, !closing else { return }
        var size = winsize(
            ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: columns), ws_xpixel: 0,
            ws_ypixel: 0)
        _ = ioctl(master, TIOCSWINSZ, &size)
    }

    func terminate() {
        lock.lock()
        closing = true
        let alive = exitCode == nil
        lock.unlock()
        if alive { kill(pid, SIGTERM) }
    }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let code = exitCode {
                lock.unlock()
                continuation.resume(returning: code)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

// MARK: One capture run

/// How a capture run ended. The token case is the caller's only copy: it stores it and wipes it.
/// No case prints the token.
public enum TokenCaptureOutcome: Sendable, Equatable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    /// A token to store: the command ended with status 0, or it printed a token and then
    /// `TokenCapture.quietTime` passed without output.
    case token(Data)
    /// The command ended without a token.
    case ended(exitCode: Int32)
    /// The command printed a token but ended with a status other than 0; nothing is kept.
    case endedWithoutToken(exitCode: Int32)

    public var description: String {
        switch self {
        case .token: "token (hidden)"
        case .ended(let code): "ended (status \(code))"
        case .endedWithoutToken(let code): "ended with a token but status \(code)"
        }
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Runs the setup command of a sign-in way in a pseudo terminal at least `minimumColumns` wide,
/// hands every chunk of output to the caller (to show it) and reads the token itself.
/// The run ends with a token when the command exits with status 0 and a token was read, or when
/// a token was read and no output came for `quietTime`; then the longest token of the run is
/// taken and the command is ended. Waits go through `sleep`, so tests never wait on the clock.
public final class TokenCapture: @unchecked Sendable, CustomStringConvertible,
    CustomDebugStringConvertible
{
    public typealias Sleeper = @Sendable (Duration) async throws -> Void

    /// The narrowest terminal the command gets: a token must fit on one line (see the reader).
    public static let minimumColumns = 200
    /// No output for this long after a token: the token is taken while the command still runs.
    public static let quietTime: Duration = .milliseconds(1500)

    private let host: any SignInHostCommand
    private let sleep: Sleeper
    private let lock = NSLock()
    // Guarded by `lock`.
    private var reader: SignInTokenReader?
    private var process: (any SignInHostProcess)?
    private var quiet: Task<Void, Never>?
    private var quietGeneration = 0
    private var result: CheckedContinuation<TokenCaptureOutcome, Never>?
    private var done = false

    public var description: String { "TokenCapture" }
    public var debugDescription: String { "TokenCapture" }

    public init(
        host: any SignInHostCommand,
        sleep: @escaping Sleeper = { try await Task.sleep(for: $0) }
    ) {
        self.host = host
        self.sleep = sleep
    }

    /// Runs `argv` once and returns how it ended. Throws only when the command cannot start; the
    /// error holds no output.
    /// - Parameters:
    ///   - onStart: gets the running process, so the caller can type into it and resize it.
    ///   - onOutput: gets each chunk of output, in order, to show it.
    public func run(
        argv: [String], tokenPrefix: String, columns: Int = TokenCapture.minimumColumns,
        rows: Int = 24, onStart: @Sendable (any SignInHostProcess) -> Void = { _ in },
        onOutput: @escaping @Sendable (Data) -> Void
    ) async throws -> TokenCaptureOutcome {
        let process = try host.start(
            argv: argv, columns: max(columns, Self.minimumColumns), rows: rows)
        let reader = SignInTokenReader(tokenPrefix: tokenPrefix)
        lock.withLock {
            self.reader = reader
            self.process = process
            done = false
        }
        onStart(process)
        return await withCheckedContinuation { continuation in
            lock.withLock { result = continuation }
            Task { await self.pump(process, onOutput: onOutput) }
        }
    }

    /// The buffers of the reader of the last run, or nil once it is gone; for tests.
    func readerStorageForTests() -> [UInt8]? { lock.withLock { reader?.storageForTests() } }

    // MARK: Parts

    private func pump(
        _ process: any SignInHostProcess, onOutput: @Sendable (Data) -> Void
    ) async {
        for await chunk in process.output {
            if lock.withLock({ done }) { return }
            onOutput(chunk)
            armQuiet(after: chunk)
        }
        let finished = lock.withLock { () -> Bool in
            reader?.finish()
            return done
        }
        if finished { return }
        let code = await process.waitForExit()
        lock.withLock {
            let hasToken = reader?.hasToken == true
            if code == 0 && hasToken {
                finishWithToken()
            } else {
                finish(hasToken ? .endedWithoutToken(exitCode: code) : .ended(exitCode: code))
            }
        }
    }

    /// Feeds the chunk. Any output starts the quiet time again; it runs only while a token is
    /// kept.
    private func armQuiet(after chunk: Data) {
        lock.withLock {
            guard !done, let reader else { return }
            reader.feed(chunk)
            quiet?.cancel()
            quiet = nil
            guard reader.hasToken else { return }
            quietGeneration += 1
            let mine = quietGeneration
            let sleep = self.sleep
            quiet = Task { [weak self] in
                do { try await sleep(Self.quietTime) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.lock.withLock {
                    guard self.quietGeneration == mine else { return }
                    self.finishWithToken()
                }
            }
        }
    }

    /// Takes the longest token out of the reader. Caller holds `lock`.
    private func finishWithToken() {
        guard !done, let token = reader?.token else { return }
        finish(.token(token))
    }

    /// Ends the run once: ends the command, wipes the reader and returns the outcome. Caller
    /// holds `lock`.
    private func finish(_ outcome: TokenCaptureOutcome) {
        guard !done else { return }
        done = true
        quiet?.cancel()
        quiet = nil
        quietGeneration += 1
        process?.terminate()
        process = nil
        reader?.clear()
        let continuation = result
        result = nil
        continuation?.resume(returning: outcome)
    }
}
