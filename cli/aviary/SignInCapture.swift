import AviaryKit
import Darwin
import Foundation

/// How the setup command of a sign-in way ended when the CLI captured its output (C62).
enum HostCaptureOutcome: Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable
{
    /// The token the command printed: the caller's only copy, which it stores and wipes.
    case token(Data)
    /// The command ended with this status and printed no token.
    case exited(Int32)
    /// The command printed a token but ended with a status other than 0; nothing is kept.
    case exitedWithToken(Int32)
    case notFound
    case failedToStart

    var description: String {
        switch self {
        case .token: "token (hidden)"
        case .exited(let code): "exited \(code)"
        case .exitedWithToken(let code): "exited \(code) after a token"
        case .notFound: "not found"
        case .failedToStart: "failed to start"
        }
    }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Runs the setup command of a way the way the app does (C51, C62): in a pseudo terminal at
/// least 200 columns wide, its output copied to this terminal, the token read from it by the
/// shared reader. The person's keys go to the command while it runs. Only at a terminal: the
/// caller checks that, so piped input never reaches the command.
enum SignInCapture {
    /// The live capture of this process.
    static func live(context: CLIContext)
        -> @Sendable ([String], String) async -> HostCaptureOutcome
    {
        let environment = context.environment
        let home = context.homeDirectory
        return { argv, tokenPrefix in
            let host = LiveSignInHostCommand(environment: environment, home: home)
            fflush(stdout)
            fflush(stderr)
            let keys = RawKeys.start()
            defer { keys?.stop() }
            return await run(
                argv: argv, tokenPrefix: tokenPrefix, host: host,
                path: host.commandEnvironment()["PATH"], columns: terminalColumns(),
                onStart: { process in keys?.forward(to: process) },
                output: { chunk in writeAll(STDOUT_FILENO, chunk) })
        }
    }

    /// One capture with `host`. `path` is the search path of the command, to tell a missing
    /// program apart from one that failed.
    static func run(
        argv: [String], tokenPrefix: String, host: any SignInHostCommand, path: String?,
        columns: Int = TokenCapture.minimumColumns,
        sleep: @escaping TokenCapture.Sleeper = { try await Task.sleep(for: $0) },
        onStart: @Sendable (any SignInHostProcess) -> Void = { _ in },
        output: @escaping @Sendable (Data) -> Void
    ) async -> HostCaptureOutcome {
        guard let name = argv.first, HostProgram.resolve(name, path: path) != nil else {
            return .notFound
        }
        let capture = TokenCapture(host: host, sleep: sleep)
        do {
            switch try await capture.run(
                argv: argv, tokenPrefix: tokenPrefix, columns: columns, onStart: onStart,
                onOutput: output)
            {
            case .token(let token): return .token(token)
            case .ended(let code): return .exited(code)
            case .endedWithoutToken(let code): return .exitedWithToken(code)
            }
        } catch {
            return .failedToStart
        }
    }

    private static func terminalColumns() -> Int {
        var size = winsize()
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 {
            return max(Int(size.ws_col), TokenCapture.minimumColumns)
        }
        return TokenCapture.minimumColumns
    }

    static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }
}

/// The person's terminal in raw mode while the command runs, so each key reaches the command as
/// it is typed. The settings come back on every path, also on SIGINT, SIGTERM and SIGHUP.
private final class RawKeys: @unchecked Sendable {
    private let guardian: TerminalGuard
    private let lock = NSLock()
    private var stopped = false
    /// Signalled when the forwarding thread has ended; nil until `forward` starts one.
    private var ended: DispatchSemaphore?

    private init(guardian: TerminalGuard) { self.guardian = guardian }

    /// Nil when standard input is not a terminal: then no key is read at all.
    static func start() -> RawKeys? {
        guard isatty(STDIN_FILENO) != 0 else { return nil }
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return nil }
        var raw = original
        cfmakeraw(&raw)
        let guardian = TerminalGuard(descriptor: STDIN_FILENO, original: original)
        guardian.arm()
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else {
            guardian.restore()
            return nil
        }
        return RawKeys(guardian: guardian)
    }

    /// Copies each key typed to the command until `stop()`.
    func forward(to process: any SignInHostProcess) {
        let done = DispatchSemaphore(value: 0)
        let first = lock.withLock { () -> Bool in
            guard ended == nil, !stopped else { return false }
            ended = done
            return true
        }
        guard first else { return }
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 1024)
            defer {
                SecretInput.zero(&buffer)
                done.signal()
            }
            while !lock.withLock({ stopped }) {
                var watched = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let ready = poll(&watched, 1, 100)
                if ready < 0 && errno != EINTR { return }
                guard ready > 0 else { continue }
                let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                if count <= 0 { return }
                if lock.withLock({ stopped }) { return }
                process.send(Data(buffer[0..<count]))
            }
        }
    }

    /// Waits for the forwarding thread to end before it returns, so that thread cannot read
    /// and drop the first bytes of a secret pasted at the next prompt.
    func stop() {
        let done = lock.withLock { () -> DispatchSemaphore? in
            stopped = true
            return ended
        }
        done?.wait()
        guardian.restore()
    }
}
