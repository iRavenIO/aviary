import AviaryKit
import Darwin
import Foundation
import Observation

// Wave 14 (rulings N9, N10): the app runs the setup command of a sign-in way on the Mac, reads the
// token from its output and stores it like a pasted secret. Nothing here logs or writes the
// output. The token lives in bytes, in memory only, and is overwritten after use.

// MARK: Which client lists the ways

/// The one call that lists the sign-in ways of an agent. `LiveDaemonClient` answers it; the
/// credential models find it by casting the credential client they were given.
public protocol SignInWaysClient: Sendable {
    func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply
}

extension LiveDaemonClient: SignInWaysClient {}

/// Where a token found in the output is stored. `CredentialsModel` is the one implementation.
@MainActor
public protocol SignInTokenSink: AnyObject {
    /// Stores the token under the way's slot, header, format and hosts. Overwrites `token` before
    /// it returns. Returns nil on success, otherwise one sentence that holds no secret.
    func storeToken(_ token: inout Data, for way: SignInWay) async -> String?
}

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
/// Spec is silent: a newline inside a run ends the run. A terminal that wraps a long token at its
/// width would break it, so the host command runs in a terminal at least 200 columns wide.
///
/// The reader keeps only the run in progress and the best token, in two fixed buffers of
/// `capacity` bytes (far under 64 KiB). It never logs. `clear()` overwrites both buffers.
public final class SignInTokenReader {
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
    func storageForTests() -> [UInt8] {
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
    func commandEnvironment() -> [String: String] {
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
    private let pid: pid_t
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
        guard let slaveName = ttyname(slaveFD).map({ String(cString: $0) }) else {
            close(masterFD)
            close(slaveFD)
            throw AviaryError(.internal, message: "Could not open a terminal.")
        }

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
        var child: pid_t = 0
        let status = posix_spawn(&child, "/usr/bin/env", &actions, &attributes, argvC, envC)
        close(slaveFD)
        guard status == 0 else {
            close(masterFD)
            throw AviaryError(.internal, message: "Could not start the sign-in command.")
        }
        _ = fcntl(masterFD, F_SETFL, fcntl(masterFD, F_GETFL) | O_NONBLOCK)

        master = masterFD
        pid = child
        (output, continuation) = AsyncStream.makeStream(of: Data.self)
        Thread.detachNewThread { [self] in readLoop() }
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

// MARK: The model of one setup run

/// Waits for a duration and throws when the waiting task is cancelled. The app sleeps on the
/// clock; tests resume the wait by hand, so no test waits on the wall clock.
public typealias SignInSleeper = @Sendable (Duration) async throws -> Void

/// What the setup run of one way is doing. It never holds the token or any part of it.
/// `idle -> running -> storing -> stored | failed`, `running -> ended | endedWithoutStoring |
/// failed`. `cancel()` leads back to `idle`, except during `storing`: the call that began runs to
/// its end and sets `stored` or `failed`.
public enum SignInSetupState: Equatable, Sendable {
    case idle
    case running
    /// A token is being stored (premium plan A3: no Store button).
    case storing
    case stored
    /// The command ended without a token.
    case ended(exitCode: Int32)
    /// The command printed a token but ended with a status other than 0, so nothing was stored.
    case endedWithoutStoring(exitCode: Int32)
    /// One sentence for the person.
    case failed(String)
}

/// The found token on its way to the store call. One reference only, so a wipe reaches the
/// bytes and not a copy of them.
private final class SignInTokenBox {
    var data: Data
    init(_ data: Data) { self.data = data }
}

/// Runs the setup command of one way and stores the token it prints (rulings N9, N10; premium
/// plan A3). The view draws what `onOutput` hands it and sends typed bytes with `send`. A token is
/// stored without a button, once per run, and only when the command exits with status 0 or when
/// no output came for `quietTime` after a token: then the longest token of the run is taken, so a
/// cut redraw or an example printed first does not win. The command is ended after the call.
@MainActor @Observable
public final class SignInSetupModel: CustomStringConvertible, CustomDebugStringConvertible {
    public private(set) var state: SignInSetupState = .idle
    public private(set) var way: SignInWay?
    /// Receives each chunk of output, to draw it. Set by the view.
    @ObservationIgnored public var onOutput: (@MainActor (Data) -> Void)?

    @ObservationIgnored private let host: any SignInHostCommand
    @ObservationIgnored private weak var sink: (any SignInTokenSink)?
    @ObservationIgnored private let sleep: SignInSleeper
    @ObservationIgnored private var reader: SignInTokenReader?
    @ObservationIgnored private var process: (any SignInHostProcess)?
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var quiet: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var pending: SignInTokenBox?
    @ObservationIgnored private var storeTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    /// The length of every buffer this model wiped, in order. Holds no secret; read by tests.
    @ObservationIgnored private(set) var wipedLengthsForTests: [Int] = []
    /// The narrowest terminal the command gets: a token must fit on one line (see the reader).
    public static let minimumColumns = 200
    /// No output for this long after a token: the token is taken while the command still runs.
    public static let quietTime: Duration = .milliseconds(1500)
    /// The store call fails after this long without an answer.
    public static let storeTimeout: Duration = .seconds(30)
    public static let timeoutSentence = "The service did not answer. Try again."

    /// - Parameter sleep: waits for the quiet time and the store limit; the clock by default.
    public init(
        host: any SignInHostCommand, sink: any SignInTokenSink,
        sleep: @escaping SignInSleeper = { try await Task.sleep(for: $0) }
    ) {
        self.host = host
        self.sink = sink
        self.sleep = sleep
    }

    public nonisolated var description: String { "SignInSetupModel" }
    public nonisolated var debugDescription: String { "SignInSetupModel" }

    /// Whether the way has a command to run.
    public static func canRun(_ way: SignInWay) -> Bool {
        if case .hostCommand = way.setup { return true }
        return false
    }

    /// Starts the command of `way`. A run that is going is ended first; the result of a store
    /// call that is still open is then dropped.
    public func start(way: SignInWay, columns: Int = 200, rows: Int = 24) {
        guard case .hostCommand(let argv, let tokenPrefix) = way.setup else {
            state = .failed("This way has no command to run. Paste the secret instead.")
            return
        }
        cancel()
        generation += 1
        let mine = generation
        self.way = way
        let reader = SignInTokenReader(tokenPrefix: tokenPrefix)
        let process: any SignInHostProcess
        do {
            process = try host.start(
                argv: argv, columns: max(columns, Self.minimumColumns), rows: rows)
        } catch {
            state = .failed(CredentialsModel.sentence(error, redacting: nil))
            return
        }
        self.reader = reader
        self.process = process
        state = .running
        pump = Task { [weak self] in
            for await chunk in process.output {
                guard let self, self.generation == mine else { return }
                self.onOutput?(chunk)
                reader.feed(chunk)
                self.armQuietTimer(run: mine)
            }
            // The run in progress at the end of the output counts too.
            reader.finish()
            let code = await process.waitForExit()
            guard let self, self.generation == mine else { return }
            self.commandEnded(code)
        }
    }

    /// Types bytes into the command's terminal.
    public func send(_ bytes: Data) { process?.send(bytes) }

    /// Never narrower than `minimumColumns`, whatever the view asks.
    public func resize(columns: Int, rows: Int) {
        process?.resize(columns: max(columns, Self.minimumColumns), rows: rows)
    }

    /// Any output starts the quiet time again; it runs only while a token is kept.
    private func armQuietTimer(run mine: Int) {
        quiet?.cancel()
        quiet = nil
        guard reader?.hasToken == true else { return }
        let sleep = self.sleep
        quiet = Task { [weak self] in
            do { try await sleep(Self.quietTime) } catch { return }
            guard !Task.isCancelled, let self, self.generation == mine else { return }
            self.takeToken()
        }
    }

    /// Status 0 with a token stores it. Any other status stores nothing and wipes the reader.
    private func commandEnded(_ code: Int32) {
        quiet?.cancel()
        quiet = nil
        guard case .running = state else { return }
        let hadToken = reader?.hasToken == true
        if code == 0 && hadToken {
            takeToken()
            return
        }
        reader?.clear()
        process = nil
        state = hadToken ? .endedWithoutStoring(exitCode: code) : .ended(exitCode: code)
    }

    /// Takes the longest token of this run out of the reader and starts the store call.
    private func takeToken() {
        guard case .running = state, let reader, var token = reader.token else { return }
        reader.clear()
        found(&token)
    }

    /// Starts the one store call of a run. The output stops being read and the reader is cleared
    /// first, so no new copy of the token arrives; once the state left `running`, nothing more is
    /// taken. `token` is the caller's only copy; it is moved into a box or wiped, never left
    /// behind.
    private func found(_ token: inout Data) {
        guard case .running = state else {
            wipe(&token)
            return
        }
        guard let way, let sink else {
            wipe(&token)
            endCommand()
            state = .failed("The sign-in could not be stored. Try again.")
            return
        }
        generation += 1
        let mine = generation
        pump?.cancel()
        pump = nil
        quiet?.cancel()
        quiet = nil
        reader?.clear()
        let box = SignInTokenBox(token)
        token = Data()
        pending = box
        state = .storing
        let sleep = self.sleep
        timeout = Task { [weak self] in
            do { try await sleep(Self.storeTimeout) } catch { return }
            guard !Task.isCancelled, let self, self.generation == mine,
                case .storing = self.state
            else { return }
            // A late answer is ignored for the state; the store call still wipes its copy.
            self.generation += 1
            self.wipeBox(box)
            self.endCommand()
            self.state = .failed(Self.timeoutSentence)
        }
        storeTask = Task { await self.store(box, way: way, sink: sink, run: mine) }
    }

    /// Hands the token to the same save path as a pasted secret, then wipes this model's copy on
    /// every path: success, failure, a cancel during the call and a call that ran past the limit.
    /// When a new run started first, nothing is stored.
    private func store(
        _ box: SignInTokenBox, way: SignInWay, sink: any SignInTokenSink, run mine: Int
    ) async {
        guard generation == mine else {
            wipeBox(box)
            return
        }
        var token = box.data
        box.data = Data()
        if pending === box { pending = nil }
        let failure = await sink.storeToken(&token, for: way)
        wipe(&token)
        guard generation == mine else { return }
        timeout?.cancel()
        timeout = nil
        endCommand()
        state = failure.map { .failed($0) } ?? .stored
    }

    /// Ends the command and clears everything that was read. During `storing` the call that
    /// began runs to its end and sets the state; only the command and the reader go.
    public func cancel() {
        endCommand()
        if case .storing = state { return }
        generation += 1
        if let pending { wipeBox(pending) }
        if case .idle = state {} else { state = .idle }
    }

    /// Ends the command only while it runs. The view calls it when the terminal goes away, so a
    /// store call, its result or an ended run are left as they are.
    public func cancelIfRunning() {
        if case .running = state { cancel() }
    }

    /// Stops reading, ends the process and wipes the reader.
    private func endCommand() {
        pump?.cancel()
        pump = nil
        quiet?.cancel()
        quiet = nil
        process?.terminate()
        process = nil
        reader?.clear()
        reader = nil
    }

    private func wipeBox(_ box: SignInTokenBox) {
        if !box.data.isEmpty { wipe(&box.data) }
        if pending === box { pending = nil }
    }

    private func wipe(_ data: inout Data) {
        wipedLengthsForTests.append(data.count)
        Self.wipe(&data)
    }

    /// Waits for the store call of the last found token; for tests.
    func waitForStoreForTests() async { await storeTask?.value }

    /// Whether the model still holds a found token; for tests.
    var holdsTokenForTests: Bool { pending.map { !$0.data.isEmpty } ?? false }

    /// A copy of the reader's buffers, or nil without a reader; for tests.
    func readerStorageForTests() -> [UInt8]? { reader?.storageForTests() }

    nonisolated static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
        }
        data = Data()
    }
}
