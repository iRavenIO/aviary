import AviaryKit
import Darwin
import Dispatch
import Foundation
import Synchronization
import os

/// A descriptor handed to a helper at a fixed number (spec 14.4).
///
/// Every helper receives its sockets as inherited descriptors, so no socket file exists that
/// another process could connect to. After the helper has started, the supervisor calls
/// `closeParentCopy` once, so the parent holds no copy of the helper's end (amendment B16).
public struct HandedDescriptor: Sendable {
    /// The descriptor in this process.
    public let descriptor: Int32
    /// The number the helper sees it at: 1 (standard output) or 3 and above.
    public let childNumber: Int32
    /// Closes this process's copy. Called once, after a successful start only.
    public let closeParentCopy: @Sendable () -> Void

    /// A descriptor whose owner closes it, for example `NetworkSocketPair.closeHostEnd`.
    public init(
        _ descriptor: Int32,
        as childNumber: Int32,
        closeParentCopy: @escaping @Sendable () -> Void
    ) {
        self.descriptor = descriptor
        self.childNumber = childNumber
        self.closeParentCopy = closeParentCopy
    }

    /// A descriptor the supervisor owns: it is closed with `close(2)` after the start.
    public static func owned(_ descriptor: Int32, as childNumber: Int32) -> HandedDescriptor {
        HandedDescriptor(descriptor, as: childNumber) { _ = close(descriptor) }
    }
}

/// What to start.
public struct HelperSpec: Sendable {
    /// A short name for logs, for example `av-netstack`.
    public var name: String
    /// Absolute path of the helper binary.
    public var executable: String
    /// Arguments after the program name.
    public var arguments: [String]
    /// The helper's whole environment. Nothing of `aviaryd`'s environment is passed on.
    /// Spec is silent: the environment starts empty.
    public var environment: [String: String]
    /// The descriptors the helper inherits. No other descriptor reaches it.
    public var descriptors: [HandedDescriptor]
    /// Absolute path of a sandbox profile. When set, the helper runs under
    /// `/usr/bin/sandbox-exec -f <profile>` (spec 15.5).
    public var sandboxProfile: String?
    /// The profile's parameters, passed as `-D KEY=VALUE` before `-f`, in key order. A key is
    /// upper-case letters, digits and underscores; a value is not empty and holds no NUL.
    public var sandboxParameters: [String: String]

    public init(
        name: String,
        executable: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        descriptors: [HandedDescriptor] = [],
        sandboxProfile: String? = nil,
        sandboxParameters: [String: String] = [:]
    ) {
        self.name = name
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.descriptors = descriptors
        self.sandboxProfile = sandboxProfile
        self.sandboxParameters = sandboxParameters
    }
}

/// How a helper ended.
public enum HelperExit: Sendable, Equatable, Hashable {
    /// The helper exited with this status.
    case exited(code: Int32)
    /// A signal ended the helper.
    case signaled(signal: Int32)
    /// Spec is silent: another part of the process reaped the helper first, so its status is
    /// lost. The helper is gone all the same.
    case unknown
}

/// One line the helper wrote to its standard error (spec 15.7: helpers write JSON lines).
public struct HelperLogLine: Sendable, Equatable, Hashable {
    /// The name from the helper's `HelperSpec`.
    public let helper: String
    /// The helper's process id.
    public let pid: Int32
    /// The line without its line break, decoded as UTF-8 with replacement characters.
    public let text: String
    /// True when the line is one JSON object, as helpers should write.
    public let isJSONObject: Bool
    /// True when the line was longer than `HelperSupervisor.maxLogLineBytes` and was cut.
    public let truncated: Bool

    public init(helper: String, pid: Int32, text: String, isJSONObject: Bool, truncated: Bool) {
        self.helper = helper
        self.pid = pid
        self.text = text
        self.isJSONObject = isJSONObject
        self.truncated = truncated
    }
}

/// A started helper. The exit is learned from the process itself through a process source
/// (amendment B16), never from a framework callback.
public final class HelperProcess: Sendable {
    public let name: String
    public let pid: Int32

    private struct State {
        var exit: HelperExit?
        var waiters: [UInt64: CheckedContinuation<HelperExit?, Never>] = [:]
        var nextWaiter: UInt64 = 0
        var source: (any DispatchSourceProcess)?
    }

    private let state = Mutex(State())
    /// Every `waitpid` and every signal to the helper runs on this queue. Until the helper is
    /// reaped here its pid cannot be reused, so a signal never reaches another process.
    private let queue: DispatchQueue
    private let onExit: (@Sendable (HelperProcess, HelperExit) -> Void)?

    init(name: String, pid: Int32, onExit: (@Sendable (HelperProcess, HelperExit) -> Void)?) {
        self.name = name
        self.pid = pid
        self.onExit = onExit
        self.queue = DispatchQueue(label: "com.iraven.aviary.helper.\(name).\(pid)")
    }

    /// The exit, once the helper has been reaped.
    public var exit: HelperExit? { state.withLock { $0.exit } }

    /// Waits until the helper has ended.
    public func waitForExit() async -> HelperExit {
        await wait(timeout: nil) ?? .unknown
    }

    /// Waits at most `timeout`; nil when the helper still runs then.
    public func waitForExit(timeout: Duration) async -> HelperExit? {
        await wait(timeout: timeout)
    }

    /// Sends a signal while the helper has not been reaped. False when it was already gone.
    @discardableResult
    public func send(_ signal: Int32) -> Bool {
        queue.sync {
            guard state.withLock({ $0.exit == nil }) else { return false }
            return kill(pid, signal) == 0
        }
    }

    func watch() {
        let source = DispatchSource.makeProcessSource(
            identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler { [self] in reap(blocking: true) }
        state.withLock { $0.source = source }
        source.resume()
        // A helper that ended before the source was armed is reaped here.
        queue.async { [self] in reap(blocking: false) }
    }

    private func wait(timeout: Duration?) async -> HelperExit? {
        let id: UInt64 = state.withLock { state in
            state.nextWaiter += 1
            return state.nextWaiter
        }
        return await withCheckedContinuation { continuation in
            let done: HelperExit? = state.withLock { state in
                if let exit = state.exit { return exit }
                state.waiters[id] = continuation
                return nil
            }
            if let done {
                continuation.resume(returning: done)
                return
            }
            if let timeout {
                let deadline = DispatchTime.now() + timeout.dispatchInterval
                DispatchQueue.global().asyncAfter(deadline: deadline) { [self] in
                    let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
                    waiter?.resume(returning: nil)
                }
            }
        }
    }

    /// Runs on `queue` only.
    private func reap(blocking: Bool) {
        guard state.withLock({ $0.exit == nil }) else { return }
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(pid, &status, blocking ? 0 : WNOHANG)
        } while result == -1 && errno == EINTR
        if result == 0 { return }
        finish(result == pid ? Self.decode(status) : .unknown)
    }

    private func finish(_ exit: HelperExit) {
        let (waiters, source) = state.withLock { state in
            state.exit = exit
            let waiters = Array(state.waiters.values)
            state.waiters = [:]
            let source = state.source
            state.source = nil
            return (waiters, source)
        }
        source?.cancel()
        for waiter in waiters { waiter.resume(returning: exit) }
        if let onExit {
            DispatchQueue.global().async { onExit(self, exit) }
        }
    }

    /// The `WIFEXITED`, `WEXITSTATUS` and `WTERMSIG` macros, which Swift does not import.
    static func decode(_ status: Int32) -> HelperExit {
        let low = status & 0x7f
        if low == 0 { return .exited(code: (status >> 8) & 0xff) }
        if low != 0x7f { return .signaled(signal: low) }
        return .unknown
    }
}

/// Starts and stops the helper processes of `aviaryd` (spec 6.1, 6.4, 14.4, 15.5).
///
/// A helper inherits only the descriptors listed in its `HelperSpec`, at their fixed numbers,
/// plus standard input from `/dev/null`, standard output from `/dev/null` unless a descriptor
/// is handed at 1, and standard error on a pipe whose lines go to the log sink. Every other
/// descriptor is closed in the child (`POSIX_SPAWN_CLOEXEC_DEFAULT`).
public actor HelperSupervisor {
    /// The sandbox launcher of spec 15.5.
    public static let sandboxExec = "/usr/bin/sandbox-exec"
    /// Time between SIGTERM and SIGKILL. Spec is silent: 5 seconds.
    public static let defaultGracePeriod: Duration = .seconds(5)
    /// Longest stderr line passed on whole. Spec is silent: 64 KiB; the rest of a longer line
    /// is dropped and the line is marked truncated.
    public static let maxLogLineBytes = 64 * 1024

    private let logSink: @Sendable (HelperLogLine) -> Void
    private var helpers: [HelperProcess] = []
    private let logger = Logger(subsystem: "com.iraven.aviary", category: "gateway")

    /// `logSink` receives every stderr line of every helper, in order per helper, on a
    /// background queue.
    public init(logSink: @escaping @Sendable (HelperLogLine) -> Void) {
        self.logSink = logSink
    }

    /// The helpers that have not been reaped yet.
    public var running: [HelperProcess] {
        helpers.removeAll { $0.exit != nil }
        return helpers
    }

    /// Starts a helper. `onExit` runs once, on a background queue, when the helper has been
    /// reaped; `aviaryd` treats an unexpected exit of a gateway helper as the gateway crash of
    /// ADR 0007.
    public func start(
        _ spec: HelperSpec,
        onExit: (@Sendable (HelperProcess, HelperExit) -> Void)? = nil
    ) throws(AviaryError) -> HelperProcess {
        let (path, argv) = try Self.commandLine(for: spec)
        let (pid, stderrRead) = try Self.spawn(spec, path: path, argv: argv)

        // Amendment B16: the parent drops its copy of each handed end once the helper runs, so
        // the pair does not outlive the helper.
        for handed in spec.descriptors { handed.closeParentCopy() }

        let process = HelperProcess(name: spec.name, pid: pid, onExit: onExit)
        process.watch()
        StderrReader(fd: stderrRead, helper: spec.name, pid: pid, sink: logSink).start()
        helpers.removeAll { $0.exit != nil }
        helpers.append(process)
        logger.info("started helper \(spec.name, privacy: .public) as pid \(pid)")
        return process
    }

    /// Stops a helper: SIGTERM, then SIGKILL when it is still running after `grace`.
    @discardableResult
    public func stop(
        _ helper: HelperProcess,
        grace: Duration = HelperSupervisor.defaultGracePeriod
    ) async -> HelperExit {
        if let exit = helper.exit { return exit }
        helper.send(SIGTERM)
        if let exit = await helper.waitForExit(timeout: grace) { return exit }
        logger.notice("helper \(helper.name, privacy: .public) ignored SIGTERM; sending SIGKILL")
        helper.send(SIGKILL)
        return await helper.waitForExit()
    }

    /// Stops every helper that still runs.
    public func stopAll(grace: Duration = HelperSupervisor.defaultGracePeriod) async {
        let current = running
        await withTaskGroup(of: Void.self) { group in
            for helper in current {
                group.addTask { _ = await self.stop(helper, grace: grace) }
            }
        }
        helpers.removeAll { $0.exit != nil }
    }

    /// The program and its argument vector, with the sandbox prefix when a profile is set.
    public static func commandLine(
        for spec: HelperSpec
    ) throws(AviaryError) -> (path: String, argv: [String]) {
        guard !spec.name.isEmpty else {
            throw refusal("A helper needs a name.")
        }
        guard spec.executable.hasPrefix("/") else {
            throw refusal("The helper \(spec.name) must be given by an absolute path.")
        }
        guard let profile = spec.sandboxProfile else {
            guard spec.sandboxParameters.isEmpty else {
                throw refusal("The helper \(spec.name) has sandbox parameters but no profile.")
            }
            return (spec.executable, [spec.executable] + spec.arguments)
        }
        guard profile.hasPrefix("/") else {
            throw refusal("The sandbox profile of \(spec.name) must be an absolute path.")
        }
        var parameters: [String] = []
        for (key, value) in spec.sandboxParameters.sorted(by: { $0.key < $1.key }) {
            guard isParameterKey(key), !value.isEmpty, !value.utf8.contains(0) else {
                throw refusal("A sandbox parameter of \(spec.name) is not in the allowed form.")
            }
            parameters += ["-D", "\(key)=\(value)"]
        }
        return (
            sandboxExec,
            [sandboxExec] + parameters + ["-f", profile, spec.executable] + spec.arguments
        )
    }

    /// A sandbox parameter name: an upper-case letter or underscore, then upper-case letters,
    /// digits and underscores. It never holds `=`, so the split in sandbox-exec is unambiguous.
    private static func isParameterKey(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard let first = bytes.first, (first >= 0x41 && first <= 0x5A) || first == 0x5F else {
            return false
        }
        return bytes.allSatisfy {
            ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F
        }
    }

    // MARK: Spawning

    private static func spawn(
        _ spec: HelperSpec, path: String, argv: [String]
    ) throws(AviaryError) -> (pid: Int32, stderrRead: Int32) {
        try checkDescriptors(spec)

        var pipeEnds: [Int32] = [-1, -1]
        guard pipe(&pipeEnds) == 0 else { throw failure("create the log pipe of \(spec.name)") }
        let stderrRead = pipeEnds[0]
        defer { close(pipeEnds[1]) }
        _ = fcntl(stderrRead, F_SETFD, FD_CLOEXEC)
        _ = fcntl(pipeEnds[1], F_SETFD, FD_CLOEXEC)

        // Every source is first copied above every child number, so a dup2 in the child never
        // overwrites a source that a later dup2 still needs. The copies are close-on-exec.
        let floor = max(3, (spec.descriptors.map(\.childNumber).max() ?? 0) + 1)
        var copies: [Int32] = []
        defer { for fd in copies { close(fd) } }
        for fd in [pipeEnds[1]] + spec.descriptors.map(\.descriptor) {
            let copy = fcntl(fd, F_DUPFD_CLOEXEC, floor)
            guard copy >= 0 else {
                close(stderrRead)
                throw failure("copy a descriptor for \(spec.name)")
            }
            copies.append(copy)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Spec is silent on standard input and output: both are /dev/null unless a descriptor
        // is handed at 1.
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        if !spec.descriptors.contains(where: { $0.childNumber == 1 }) {
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&actions, copies[0], 2)
        for (handed, copy) in zip(spec.descriptors, copies.dropFirst()) {
            posix_spawn_file_actions_adddup2(&actions, copy, handed.childNumber)
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        posix_spawnattr_setflags(&attributes, Int16(flags))
        // Spec is silent: the helper starts with no blocked signal and every signal at its
        // default action, whatever `aviaryd` itself ignores or blocks.
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        sigdelset(&allSignals, SIGKILL)
        sigdelset(&allSignals, SIGSTOP)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)

        let environment = spec.environment.sorted { $0.key < $1.key }.map {
            "\($0.key)=\($0.value)"
        }
        var pid: pid_t = 0
        let result = withCStrings(argv) { argvPointers in
            withCStrings(environment) { environmentPointers in
                posix_spawn(&pid, path, &actions, &attributes, argvPointers, environmentPointers)
            }
        }
        guard result == 0 else {
            close(stderrRead)
            // Spec is silent: when the start fails, the caller keeps its descriptors.
            let reason = String(cString: strerror(result))
            throw AviaryError(
                .internal, message: "Aviary could not start the helper \(spec.name): \(reason).")
        }
        return (pid, stderrRead)
    }

    private static func checkDescriptors(_ spec: HelperSpec) throws(AviaryError) {
        var seen = Set<Int32>()
        for handed in spec.descriptors {
            guard handed.childNumber == 1 || handed.childNumber >= 3 else {
                throw refusal(
                    "The helper \(spec.name) cannot receive a descriptor at \(handed.childNumber); "
                        + "0 and 2 are kept for /dev/null and the log.")
            }
            guard seen.insert(handed.childNumber).inserted else {
                throw refusal(
                    "The helper \(spec.name) was given two descriptors at \(handed.childNumber).")
            }
            guard handed.descriptor >= 0, fcntl(handed.descriptor, F_GETFD) != -1 else {
                throw refusal(
                    "The descriptor for \(spec.name) at \(handed.childNumber) is not open.")
            }
        }
    }

    private static func refusal(_ message: String) -> AviaryError {
        AviaryError(.internal, message: message)
    }

    private static func failure(_ action: String) -> AviaryError {
        let reason = String(cString: strerror(errno))
        return AviaryError(.internal, message: "Aviary could not \(action): \(reason).")
    }
}

/// Calls `body` with a NULL-terminated C array of copies of `strings`.
private func withCStrings<R>(
    _ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R
) -> R {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { for pointer in pointers { free(pointer) } }
    return body(pointers)
}

/// Reads a helper's stderr pipe and passes each line to the sink, in order.
private final class StderrReader: @unchecked Sendable {
    // Unchecked: `buffer` and `dropping` are touched only on `queue`.
    private let fd: Int32
    private let helper: String
    private let pid: Int32
    private let sink: @Sendable (HelperLogLine) -> Void
    private let queue: DispatchQueue
    private var buffer: [UInt8] = []
    private var dropping = false
    private var source: (any DispatchSourceRead)?

    init(fd: Int32, helper: String, pid: Int32, sink: @escaping @Sendable (HelperLogLine) -> Void) {
        self.fd = fd
        self.helper = helper
        self.pid = pid
        self.sink = sink
        self.queue = DispatchQueue(label: "com.iraven.aviary.helper-log.\(helper).\(pid)")
    }

    func start() {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        // The handlers keep the reader alive until the source is cancelled at end of file.
        source.setEventHandler { [self] in readAvailable() }
        source.setCancelHandler { [self] in
            close(fd)
            self.source = nil
        }
        self.source = source
        source.resume()
    }

    private func readAvailable() {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                consume(chunk[0..<count])
                continue
            }
            if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
            // End of file or a read error: the last partial line is passed on, then the pipe
            // is closed.
            if !buffer.isEmpty || dropping { emit(truncated: dropping) }
            source?.cancel()
            return
        }
    }

    private func consume(_ bytes: ArraySlice<UInt8>) {
        var rest = bytes[...]
        while let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
            append(rest[rest.startIndex..<newline])
            emit(truncated: dropping)
            rest = rest[rest.index(after: newline)...]
        }
        append(rest)
    }

    private func append(_ bytes: ArraySlice<UInt8>) {
        let room = HelperSupervisor.maxLogLineBytes - buffer.count
        if bytes.count > room {
            buffer.append(contentsOf: bytes.prefix(max(room, 0)))
            dropping = true
        } else {
            buffer.append(contentsOf: bytes)
        }
    }

    private func emit(truncated: Bool) {
        if buffer.last == UInt8(ascii: "\r") { buffer.removeLast() }
        let data = Data(buffer)
        let isObject =
            !truncated
            && ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) != nil
        let line = HelperLogLine(
            helper: helper, pid: pid, text: String(decoding: buffer, as: UTF8.self),
            isJSONObject: isObject, truncated: truncated)
        buffer.removeAll(keepingCapacity: true)
        dropping = false
        sink(line)
    }
}

extension Duration {
    fileprivate var dispatchInterval: DispatchTimeInterval {
        let (seconds, attoseconds) = components
        if seconds < 0 { return .nanoseconds(0) }
        // About 292 years in nanoseconds fit in Int64; anything longer waits forever.
        guard seconds < 9_000_000_000 else { return .never }
        return .nanoseconds(Int(seconds * 1_000_000_000 + attoseconds / 1_000_000_000))
    }
}
