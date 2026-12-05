import Darwin
import Foundation

/// Runs one av-diff process and reads its standard output as lines, with every bound in
/// force while reading (H6): one line at most `maxLine` bytes, all output at most
/// `maxTotal` bytes, and a time limit after which the process is killed. Nothing is
/// buffered beyond one line. The process starts with an empty environment, in `/`, with
/// only standard input, output and error open.
struct DiffProcess {
    var path: String
    var argv: [String]
    var input: [UInt8]
    var maxLine: Int
    var maxTotal: Int
    var timeLimit: Duration

    struct Ended {
        var status: Int32
        var stderr: String
    }

    /// Runs the process, hands each line (without its newline) to `onLine`, and returns how
    /// it ended. Any error kills the process first. The process is reaped before this returns.
    func run(_ onLine: (inout [UInt8]) throws(DiffFailure) -> Void) throws(DiffFailure) -> Ended {
        var stdinPipe: [Int32] = [-1, -1]
        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        guard pipe(&stdinPipe) == 0 else { throw Self.startFailure(errno) }
        guard pipe(&stdoutPipe) == 0 else {
            Self.closeAll(stdinPipe)
            throw Self.startFailure(errno)
        }
        guard pipe(&stderrPipe) == 0 else {
            Self.closeAll(stdinPipe + stdoutPipe)
            throw Self.startFailure(errno)
        }
        // Close-on-exec at once, so a process another part of aviaryd starts does not keep
        // a pipe end open (the child gets its three by dup2).
        for fd in stdinPipe + stdoutPipe + stderrPipe { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        let pid: pid_t
        do {
            pid = try spawn(stdin: stdinPipe[0], stdout: stdoutPipe[1], stderr: stderrPipe[1])
        } catch {
            Self.closeAll(stdinPipe + stdoutPipe + stderrPipe)
            throw error
        }
        Self.closeAll([stdinPipe[0], stdoutPipe[1], stderrPipe[1]])
        let child = Child(pid: pid)

        // Standard input on its own thread: a helper that does not read must not block us.
        let inputEnd = stdinPipe[1]
        let errorEnd = stderrPipe[0]
        _ = fcntl(inputEnd, F_SETNOSIGPIPE, 1)
        let writer = Thread.detachNewThreadWithJoin { [input] in
            Self.writeAll(inputEnd, input)
            _ = close(inputEnd)
        }
        let stderrText = LockedBox<[UInt8]>([])
        let errorReader = Thread.detachNewThreadWithJoin {
            stderrText.set(Self.drain(errorEnd, keep: DiffLimits.maxStderrBytes))
            _ = close(errorEnd)
        }
        // The time limit has a thread of its own. A timer on a shared dispatch queue does not
        // fire while every thread of that pool is busy, and then the limit would not hold.
        let ended = DispatchSemaphore(value: 0)
        let limit = timeLimit.timeInterval
        let watchdog = Thread.detachNewThreadWithJoin {
            if ended.wait(timeout: .now() + limit) == .timedOut { child.kill(timedOut: true) }
        }

        var failure: DiffFailure?
        do {
            try readLines(stdoutPipe[0], onLine)
        } catch {
            failure = error
            child.kill(timedOut: false)
        }
        _ = close(stdoutPipe[0])
        let status = child.waitAndReap()
        ended.signal()
        watchdog.join()
        writer.join()
        errorReader.join()
        if child.timedOut {
            throw DiffFailure(
                .timeout, "av-diff did not finish within its time limit and was stopped.")
        }
        if let failure { throw failure }
        return Ended(status: status, stderr: String(decoding: stderrText.get(), as: UTF8.self))
    }

    private func readLines(
        _ fd: Int32, _ onLine: (inout [UInt8]) throws(DiffFailure) -> Void
    ) throws(DiffFailure) {
        var pending: [UInt8] = []
        var total = 0
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw DiffFailure(.helperFailed, "The output of av-diff could not be read.")
            }
            if count == 0 { break }
            total += count
            guard total <= maxTotal else {
                throw DiffFailure(.outputTooLarge, "av-diff wrote more than the daemon reads.")
            }
            var start = 0
            while let newline = chunk[start..<count].firstIndex(of: 10) {
                pending.append(contentsOf: chunk[start..<newline])
                try checkLength(pending)
                try onLine(&pending)
                pending.removeAll(keepingCapacity: true)
                start = newline + 1
            }
            pending.append(contentsOf: chunk[start..<count])
            try checkLength(pending)
        }
        if !pending.isEmpty {
            throw DiffFailure(.helperFailed, "The output of av-diff ends inside a record.")
        }
    }

    /// A record with its newline is at most `maxLine` bytes (`wire.Writer`).
    private func checkLength(_ line: [UInt8]) throws(DiffFailure) {
        guard line.count + 1 <= maxLine else {
            throw DiffFailure(.badRecord, "av-diff wrote a record over the record size limit.")
        }
    }

    private func spawn(stdin: Int32, stdout: Int32, stderr: Int32) throws(DiffFailure) -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout, 1)
        posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        posix_spawn_file_actions_addchdir_np(&actions, "/")
        // Every other descriptor of aviaryd is closed in the child.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer { for arg in cArgs { free(arg) } }
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, &cArgs, &environment)
        guard result == 0 else { throw Self.startFailure(result) }
        return pid
    }

    private static func startFailure(_ code: Int32) -> DiffFailure {
        DiffFailure(
            .helperFailed, "av-diff could not be started (\(String(cString: strerror(code)))).")
    }

    private static func closeAll(_ fds: [Int32]) {
        for fd in fds where fd >= 0 { _ = close(fd) }
    }

    private static func writeAll(_ fd: Int32, _ bytes: [UInt8]) {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR { continue }
                return
            }
            offset += written
        }
    }

    /// Reads to the end and keeps the first `keep` bytes.
    private static func drain(_ fd: Int32, keep: Int) -> [UInt8] {
        var kept: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { return kept }
            if kept.count < keep { kept += chunk[0..<min(count, keep - kept.count)] }
        }
    }
}

/// The child process. `kill` never reaches a reaped pid: the exit is first observed without
/// reaping, the flag is set under the lock, and only then is the child reaped.
private final class Child: @unchecked Sendable {
    let pid: pid_t
    private let lock = NSLock()
    private var exited = false
    private var killedByTimer = false

    init(pid: pid_t) { self.pid = pid }

    var timedOut: Bool { lock.withLock { killedByTimer } }

    func kill(timedOut: Bool) {
        lock.withLock {
            guard !exited else { return }
            if timedOut { killedByTimer = true }
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    func waitAndReap() -> Int32 {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0 && errno == EINTR {}
        lock.withLock { exited = true }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        if status & 0x7F == 0 { return (status >> 8) & 0xFF }
        return 128 + (status & 0x7F)
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ new: T) { lock.withLock { value = new } }
}

/// A thread that can be waited for.
final class JoinableThread: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    func join() { done.wait() }
    fileprivate func finish() { done.signal() }
}

extension Thread {
    static func detachNewThreadWithJoin(_ body: @escaping @Sendable () -> Void) -> JoinableThread {
        let handle = JoinableThread()
        Thread.detachNewThread {
            body()
            handle.finish()
        }
        return handle
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
