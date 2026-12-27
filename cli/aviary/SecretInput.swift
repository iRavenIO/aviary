import Darwin
import Foundation

/// Where a secret comes from: a prompt with no echo on a terminal, else one line of standard
/// input. Never an argument, a file path or the environment.
enum SecretInput {
    /// The most bytes of one secret line read; the daemon's own limit is lower.
    static let maximumBytes = 65_536

    static func read(slot: String, context: CLIContext) throws(SecretInputError) -> Data {
        if isatty(STDIN_FILENO) != 0 {
            return try prompt(slot: slot, from: STDIN_FILENO, style: context.style)
        }
        return try readLine(from: STDIN_FILENO)
    }

    /// One line from `fd`: bytes up to the first line feed, with that line feed (and a
    /// carriage return before it) removed. End of input ends the line. The rest is not read.
    static func readLine(from fd: Int32) throws(SecretInputError) -> Data {
        var bytes = [UInt8]()
        defer { zero(&bytes) }
        var one: UInt8 = 0
        while true {
            let count = Darwin.read(fd, &one, 1)
            if count < 0 {
                if errno == EINTR { continue }
                throw SecretInputError(message: "the secret could not be read.")
            }
            if count == 0 || one == 0x0A { break }
            guard bytes.count < maximumBytes else {
                throw SecretInputError(message: "the secret is longer than \(maximumBytes) bytes.")
            }
            bytes.append(one)
        }
        if bytes.last == 0x0D { bytes.removeLast() }
        return Data(bytes)
    }

    /// The characters of a token: `A-Z`, `a-z`, `0-9`, `-` and `_`.
    static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F: true
        default: false
        }
    }

    /// A pasted secret from `fd`. Empty lines before it are skipped, so a copy that starts
    /// with a line break still works. When the first line holds only token characters, the
    /// lines that follow at once (`ready` says more input is waiting) and hold only token
    /// characters are joined to it, so a token the terminal wrapped is read whole. An empty line,
    /// a line with any other character, or no more input ends it; such a line is dropped.
    static func readPasted(
        from fd: Int32, ready: (Int32) -> Bool = { SecretInput.inputWaiting($0) }
    ) throws(SecretInputError) -> Data {
        var line = try readLine(from: fd)
        var skipped = 0
        while isBlank(line) {
            wipe(&line)
            skipped += 1
            // End of input or a run of empty lines with nothing after them.
            guard skipped < 64, ready(fd) else { return Data() }
            line = try readLine(from: fd)
        }
        guard line.allSatisfy(isTokenByte) else { return line }
        var joined = line
        wipe(&line)
        while ready(fd) {
            var next = try readLine(from: fd)
            defer { wipe(&next) }
            guard !next.isEmpty, next.allSatisfy(isTokenByte) else { break }
            guard joined.count + next.count <= maximumBytes else {
                wipe(&joined)
                throw SecretInputError(message: "the secret is longer than \(maximumBytes) bytes.")
            }
            joined.append(next)
        }
        return joined
    }

    private static func isBlank(_ line: Data) -> Bool {
        line.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
    }

    /// Whether more input waits on `fd` now or within a moment: the rest of one paste arrives
    /// in the same burst. Not a limit on the person: the paste itself is never cut by time.
    static func inputWaiting(_ fd: Int32) -> Bool {
        var watched = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let ready = poll(&watched, 1, 100)
            if ready < 0 && errno == EINTR { continue }
            return ready > 0 && watched.revents & Int16(POLLIN) != 0
        }
    }

    static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
        }
        data = Data()
    }

    /// Asks on standard error with echo off, reads the pasted secret, and restores the terminal
    /// on every path: a normal end, an error, and SIGINT, SIGTERM or SIGHUP. `TCSANOW` keeps what
    /// was pasted before the prompt showed.
    static func prompt(
        slot: String, from fd: Int32, style: TerminalStyle = .plain
    ) throws(SecretInputError) -> Data {
        var original = termios()
        guard tcgetattr(fd, &original) == 0 else {
            throw SecretInputError(message: "the terminal could not be read.")
        }
        var quiet = original
        quiet.c_lflag &= ~tcflag_t(ECHO)
        let guardian = TerminalGuard(descriptor: fd, original: original)
        guardian.arm()
        defer { guardian.restore() }
        guard tcsetattr(fd, TCSANOW, &quiet) == 0 else {
            throw SecretInputError(message: "the terminal echo could not be turned off.")
        }
        let text = style.title("Secret for \(slot) (not shown):") + " "
        _ = text.withCString { Darwin.write(STDERR_FILENO, $0, strlen($0)) }
        defer { _ = Darwin.write(STDERR_FILENO, "\n", 1) }
        return try readPasted(from: fd)
    }

    static func zero(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
        }
    }
}

// The saved terminal state for the signal handler, which may use no Swift runtime.
nonisolated(unsafe) private var savedDescriptor: Int32 = -1
nonisolated(unsafe) private var savedTermios = termios()
nonisolated(unsafe) private var savedShowCursor = false
nonisolated(unsafe) private var savedLeaveAlternate = false

private func restoreAndRaise(_ signalNumber: Int32) {
    if savedDescriptor >= 0 { tcsetattr(savedDescriptor, TCSANOW, &savedTermios) }
    if savedLeaveAlternate { _ = Darwin.write(STDERR_FILENO, "\u{1B}[?1049l", 8) }
    if savedShowCursor { _ = Darwin.write(STDERR_FILENO, "\u{1B}[?25h", 6) }
    _ = Darwin.write(STDERR_FILENO, "\n", 1)
    signal(signalNumber, SIG_DFL)
    raise(signalNumber)
}

/// Restores the terminal's settings on `restore()` and when a terminating signal arrives.
final class TerminalGuard {
    private let descriptor: Int32
    private let original: termios
    private var previous: [(Int32, sigaction)] = []
    /// Whether a signal also shows the cursor again on standard error (a menu hides it).
    private let showsCursor: Bool
    /// Whether a signal also leaves the alternate screen (the full-screen home enters it).
    private let leavesAlternateScreen: Bool

    init(
        descriptor: Int32, original: termios, showsCursor: Bool = false,
        leavesAlternateScreen: Bool = false
    ) {
        self.descriptor = descriptor
        self.original = original
        self.showsCursor = showsCursor
        self.leavesAlternateScreen = leavesAlternateScreen
    }

    func arm() {
        savedDescriptor = descriptor
        savedTermios = original
        savedShowCursor = showsCursor
        savedLeaveAlternate = leavesAlternateScreen
        for number in [SIGINT, SIGTERM, SIGHUP] {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = restoreAndRaise
            sigemptyset(&action.sa_mask)
            var old = sigaction()
            sigaction(number, &action, &old)
            previous.append((number, old))
        }
    }

    func restore() {
        var settings = original
        tcsetattr(descriptor, TCSANOW, &settings)
        for (number, var old) in previous { sigaction(number, &old, nil) }
        previous = []
        savedDescriptor = -1
        savedShowCursor = false
        savedLeaveAlternate = false
    }
}
