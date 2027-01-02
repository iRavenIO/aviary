import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviary

/// A signal source that the test drives by hand. It never signals the process.
final class FakeSignalSource: SessionSignalSource, @unchecked Sendable {
    private let handler = Mutex<(@Sendable (SessionSignal) -> Void)?>(nil)
    func start(_ deliver: @escaping @Sendable (SessionSignal) -> Void) {
        handler.withLock { $0 = deliver }
    }
    func stop() { handler.withLock { $0 = nil } }
    /// Waits until the session has started, so a signal is never lost.
    func send(_ signal: SessionSignal) {
        let end = Date(timeIntervalSinceNow: 5)
        while handler.withLock({ $0 }) == nil && Date() < end { usleep(1_000) }
        handler.withLock { $0 }?(signal)
    }
    /// The same from a task, without holding a thread of the pool that the session needs too.
    func sendWhenStarted(_ signal: SessionSignal) async {
        while handler.withLock({ $0 }) == nil, !Task.isCancelled {
            await steadyPause(.milliseconds(5))
        }
        handler.withLock { $0 }?(signal)
    }
}

/// A plain pipe pair or a pty pair, and helpers to read and write them.
struct Pair {
    var a: Int32
    var b: Int32

    static func pipePair() -> Pair {
        var fds: [Int32] = [0, 0]
        pipe(&fds)
        return Pair(a: fds[0], b: fds[1])
    }

    /// `a` is the master, `b` the slave.
    static func pty(rows: UInt16 = 0, columns: UInt16 = 0) -> Pair {
        var master: Int32 = 0
        var slave: Int32 = 0
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        openpty(&master, &slave, nil, nil, &size)
        return Pair(a: master, b: slave)
    }
}

func writeAll(_ fd: Int32, _ bytes: [UInt8]) {
    #expect(TerminalSession.writeAll(fd, bytes))
}

/// Reads from `fd` until `done` is true for what has come in, or `seconds` pass.
func readUntil(_ fd: Int32, seconds: TimeInterval = 5, _ done: ([UInt8]) -> Bool) -> [UInt8] {
    var all: [UInt8] = []
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(all) && Date() < end {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if poll(&p, 1, 50) > 0 {
            var buf = [UInt8](repeating: 0, count: 65_536)
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            all += buf[0..<n]
        }
    }
    return all
}

func frames(_ bytes: [UInt8], _ direction: TerminalDirection) -> [TerminalFrame] {
    var decoder = TerminalFrame.makeDecoder()
    var input = bytes[...]
    var result: [TerminalFrame] = []
    while let f = try? decoder.next(from: &input) {
        if let t = try? TerminalFrame.decode(frame: f, direction: direction) { result.append(t) }
    }
    return result
}

func encode(_ frame: TerminalFrame) -> [UInt8] {
    try! frame.frame(direction: .fromGuest).encoded()
}

func closeAll(_ fds: [Int32]) {
    for fd in fds { Darwin.close(fd) }
}

/// The bound only ends a test that would hang; a loaded machine must not fail it.
func waitFor(_ condition: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: 60)
    while !condition() && Date() < end { usleep(5_000) }
    return condition()
}

/// Runs blocking `work` on a thread of its own, so that it holds no thread of Swift's pool.
func onOwnThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: work()) }
    }
}

/// Runs `body`; after 90 s `expire` frees the descriptors it waits on, and the test fails.
func withLimit<T>(
    _ expire: @escaping @Sendable () -> Void, _ body: () async throws -> T
) async rethrows -> T {
    let expired = Flag()
    expired.on = false
    let limit = DispatchWorkItem {
        expired.on = true
        expire()
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: limit)
    defer {
        limit.cancel()
        #expect(!expired.on, "still waiting after the limit")
    }
    return try await body()
}

/// Closes what `fd` stood for and keeps the number taken, so that a later `close` is harmless.
func hangUp(_ fd: Int32) {
    let null = open("/dev/null", O_RDWR)
    dup2(null, fd)
    Darwin.close(null)
}

/// Everything that comes from `fd` within `seconds`.
func drain(_ fd: Int32, for seconds: TimeInterval) -> [UInt8] {
    var all: [UInt8] = []
    let end = Date(timeIntervalSinceNow: seconds)
    while Date() < end {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if poll(&p, 1, 20) > 0 {
            var buf = [UInt8](repeating: 0, count: 65_536)
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            all += buf[0..<n]
        }
    }
    return all
}

func holds(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
    guard bytes.count >= part.count else { return false }
    return (0...(bytes.count - part.count)).contains {
        bytes[$0..<($0 + part.count)].elementsEqual(part)
    }
}

/// A flag that two threads share.
final class Flag: Sendable {
    private let value = Mutex(true)
    var on: Bool {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}

/// A session puts back what it found for SIGPIPE when it ends. Side by side in one process, that would take the
/// protection from another session, so the tests switch the signal off before the first one.
let quietPipe: Void = { _ = Darwin.signal(SIGPIPE, SIG_IGN) }()

/// One session on its own thread, with a fake daemon end on a socketpair.
final class Harness: @unchecked Sendable {
    let daemonEnd: Int32
    let sessionEnd: Int32
    let signals = FakeSignalSource()
    let result = Mutex<TerminalSessionResult?>(nil)
    let failure = Mutex<Bool>(false)
    let done = DispatchSemaphore(value: 0)

    init() {
        quietPipe
        var fds: [Int32] = [0, 0]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        daemonEnd = fds[0]
        sessionEnd = fds[1]
    }

    func start(
        _ standard: StandardDescriptors, filter: Bool = true, exitWait: TimeInterval = 2,
        guest: Bool = false
    ) {
        let session = TerminalSession(
            daemon: sessionEnd, standard: standard, filterOn: filter, signals: signals,
            exitWait: exitWait, guest: guest)
        Thread.detachNewThread {
            do {
                let outcome = try session.run()
                self.result.withLock { $0 = outcome }
            } catch {
                self.failure.withLock { $0 = true }
            }
            self.done.signal()
        }
    }

    func finish() -> TerminalSessionResult? {
        _ = done.wait(timeout: .now() + 5)
        return result.withLock { $0 }
    }

    func close() {
        Darwin.close(daemonEnd)
        Darwin.close(sessionEnd)
    }
}

@Suite(.serialized, .ownThreads) struct TerminalSessionTests {
    func isRaw(_ fd: Int32) -> Bool {
        var t = termios()
        tcgetattr(fd, &t)
        return t.c_lflag & tcflag_t(ICANON) == 0
    }

    @Test func rawModeIsSetAndRestoredAtExit() {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        let err = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: err.b))
        #expect(waitFor { isRaw(tty.b) })
        // Ctrl-C is a byte, not a signal.
        writeAll(tty.a, [0x03])
        let got = readUntil(h.daemonEnd) { !$0.isEmpty }
        #expect(frames(got, .toGuest) == [.data([0x03])])
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        #expect(!isRaw(tty.b))
        closeAll([tty.a, tty.b, out.a, out.b, err.a, err.b])
        h.close()
    }

    @Test func rawModeIsRestoredAfterSigterm() {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(
            StandardDescriptors(input: tty.b, output: out.b, error: out.b), exitWait: 0.3)
        #expect(waitFor { isRaw(tty.b) })
        h.signals.send(.terminate)
        let got = readUntil(h.daemonEnd) { !frames($0, .toGuest).isEmpty }
        #expect(frames(got, .toGuest).contains(.signal(.term)))
        #expect(waitFor { !isRaw(tty.b) })
        let outcome = h.finish()
        #expect(outcome == .abandoned(.terminate))
        #expect(outcome?.exitStatus == 143)
        closeAll([tty.a, tty.b, out.a, out.b])
        h.close()
    }

    @Test func sighupForwardsAndThenTheExitFrameEndsIt() {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: out.b))
        #expect(waitFor { isRaw(tty.b) })
        h.signals.send(.hangUp)
        let got = readUntil(h.daemonEnd) { !frames($0, .toGuest).isEmpty }
        #expect(frames(got, .toGuest).contains(.signal(.hup)))
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 1)))
        #expect(h.finish() == .exited(status: 129))
        #expect(!isRaw(tty.b))
        closeAll([tty.a, tty.b, out.a, out.b])
        h.close()
    }

    /// A guest that is told to leave sends nothing to the agent, restores the terminal and exits.
    @Test(arguments: [SessionSignal.terminate, .hangUp])
    func aGuestDetachesOnATerminationSignalAndSendsNothing(signal: SessionSignal) {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: out.b), guest: true)
        #expect(waitFor { isRaw(tty.b) })
        h.signals.send(signal)
        #expect(h.finish() == .detached(signal))
        #expect(h.result.withLock { $0 }?.exitStatus == 128 + signal.number)
        #expect(!isRaw(tty.b))
        // The session never wrote a frame; close its end and read what the daemon side got.
        Darwin.close(h.sessionEnd)
        let got = readUntil(h.daemonEnd) { _ in false }
        #expect(frames(got, .toGuest).isEmpty)
        closeAll([tty.a, tty.b, out.a, out.b, h.daemonEnd])
    }

    @Test func aGuestDetachesAtTheEndOfInputAndSendsNoEndOfInputFrame() {
        let h = Harness()
        let input = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: input.a, output: out.b, error: out.b), guest: true)
        Darwin.close(input.b)
        let outcome = h.finish()
        #expect(outcome == .detached(nil))
        #expect(outcome?.exitStatus == 0)
        Darwin.close(h.sessionEnd)
        let got = readUntil(h.daemonEnd) { _ in false }
        #expect(frames(got, .toGuest).isEmpty)
        closeAll([input.a, out.a, out.b, h.daemonEnd])
    }

    @Test func aGuestStillSendsKeystrokesAndTheInterruptSignal() {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: out.b), guest: true)
        #expect(waitFor { isRaw(tty.b) })
        writeAll(tty.a, [0x03])
        h.signals.send(.interrupt)
        let got = readUntil(h.daemonEnd) { frames($0, .toGuest).count >= 2 }
        let sent = frames(got, .toGuest)
        #expect(sent.contains(.data([0x03])))
        #expect(sent.contains(.signal(.int)))
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        closeAll([tty.a, tty.b, out.a, out.b])
        h.close()
    }

    @Test func aRunTerminalStillSendsTheEndOfInput() {
        let h = Harness()
        let input = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: input.a, output: out.b, error: out.b))
        Darwin.close(input.b)
        let got = readUntil(h.daemonEnd) { frames($0, .toGuest).contains(.endOfInput) }
        #expect(frames(got, .toGuest).contains(.endOfInput))
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        closeAll([input.a, out.a, out.b])
        h.close()
    }

    @Test func resizeAtStartAndAfterAWindowChange() {
        let h = Harness()
        let tty = Pair.pty(rows: 24, columns: 80)
        let err = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: tty.b, error: err.b))
        var got = readUntil(h.daemonEnd) { !frames($0, .toGuest).isEmpty }
        #expect(frames(got, .toGuest) == [.resize(rows: 24, columns: 80)])
        var size = winsize(ws_row: 50, ws_col: 132, ws_xpixel: 0, ws_ypixel: 0)
        ioctl(tty.a, TIOCSWINSZ, &size)
        h.signals.send(.windowChange)
        got = readUntil(h.daemonEnd) { !frames($0, .toGuest).isEmpty }
        #expect(frames(got, .toGuest) == [.resize(rows: 50, columns: 132)])
        writeAll(h.daemonEnd, encode(.exit(code: 3, signal: 0)))
        #expect(h.finish() == .exited(status: 3))
        closeAll([tty.a, tty.b, err.a, err.b])
        h.close()
    }

    @Test func noResizeWhenStdoutIsNotATerminal() {
        let h = Harness()
        let inp = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: out.b))
        h.signals.send(.windowChange)
        writeAll(inp.b, Array("x".utf8))
        let got = readUntil(h.daemonEnd) { !$0.isEmpty }
        #expect(frames(got, .toGuest) == [.data([0x78])])
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        closeAll([inp.a, inp.b, out.a, out.b])
        h.close()
    }

    static let osc52: [UInt8] = Array("a\u{1B}]52;c;SGVsbG8=\u{07}b".utf8)

    @Test func osc52IsFilteredOnATerminalAndPassedToAPipe() {
        // On a terminal.
        var h = Harness()
        var inp = Pair.pipePair()
        let tty = Pair.pty()
        var err = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: tty.b, error: err.b))
        writeAll(h.daemonEnd, encode(.data(Self.osc52)))
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        var shown = readUntil(tty.a) { String(decoding: $0, as: UTF8.self).contains("b") }
        #expect(!String(decoding: shown, as: UTF8.self).contains("52;c"))
        #expect(shown.contains(UInt8(ascii: "a")))
        closeAll([inp.a, inp.b, tty.a, tty.b, err.a, err.b])
        h.close()

        // On a pipe.
        h = Harness()
        inp = Pair.pipePair()
        let out = Pair.pipePair()
        err = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: err.b))
        writeAll(h.daemonEnd, encode(.data(Self.osc52)))
        writeAll(h.daemonEnd, encode(.stderr(Array("oops".utf8))))
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        shown = readUntil(out.a) { $0.count >= Self.osc52.count }
        #expect(shown == Self.osc52)
        let errBytes = readUntil(err.a) { $0.count >= 4 }
        #expect(String(decoding: errBytes, as: UTF8.self) == "oops")
        closeAll([inp.a, inp.b, out.a, out.b, err.a, err.b])
        h.close()
    }

    @Test(arguments: [(0, 0, Int32(0)), (7, 0, 7), (0, 9, 137), (0, 15, 143), (1, 2, 130)])
    func exitStatusMapping(code: Int, signal: Int, expected: Int32) {
        let h = Harness()
        let inp = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: out.b))
        writeAll(h.daemonEnd, encode(.exit(code: code, signal: signal)))
        #expect(h.finish() == .exited(status: expected))
        closeAll([inp.a, inp.b, out.a, out.b])
        h.close()
    }

    @Test func pipeModeSendsEndOfInputOnceAndKeepsReading() {
        let h = Harness()
        let inp = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: out.b))
        writeAll(inp.b, Array("hello".utf8))
        Darwin.close(inp.b)
        let got = readUntil(h.daemonEnd) { frames($0, .toGuest).contains(.endOfInput) }
        #expect(frames(got, .toGuest) == [.data(Array("hello".utf8)), .endOfInput])
        usleep(50_000)
        writeAll(h.daemonEnd, encode(.data(Array("late".utf8))))
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        #expect(String(decoding: readUntil(out.a) { $0.count >= 4 }, as: UTF8.self) == "late")
        closeAll([inp.a, out.a, out.b])
        h.close()
    }

    @Test func sigintInPipeModeIsForwardedAsAFrame() {
        let h = Harness()
        let inp = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: out.b))
        h.signals.send(.interrupt)
        let got = readUntil(h.daemonEnd) { !$0.isEmpty }
        #expect(frames(got, .toGuest) == [.signal(.int)])
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 2)))
        #expect(h.finish() == .exited(status: 130))
        closeAll([inp.a, inp.b, out.a, out.b])
        h.close()
    }

    @Test func daemonClosingWithoutExitIsDaemonGone() {
        let h = Harness()
        let inp = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: out.b))
        Darwin.close(h.daemonEnd)
        let outcome = h.finish()
        #expect(outcome == .daemonGone)
        #expect(outcome?.exitStatus == 75)
        closeAll([inp.a, inp.b, out.a, out.b])
        Darwin.close(h.sessionEnd)
    }

    @Test func largeInputIsChunkedAtThePayloadLimit() {
        let h = Harness()
        let inp = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: out.b))
        let big = [UInt8](repeating: 0x61, count: 200_000)
        let writer = Thread { writeAll(inp.b, big) }
        writer.start()
        var total = 0
        var all: [UInt8] = []
        let end = Date(timeIntervalSinceNow: 5)
        while total < big.count && Date() < end {
            all += readUntil(h.daemonEnd) { !$0.isEmpty }
            total = frames(all, .toGuest).reduce(0) {
                if case .data(let b) = $1 { $0 + b.count } else { $0 }
            }
        }
        let sizes = frames(all, .toGuest).compactMap { f -> Int? in
            if case .data(let b) = f { b.count } else { nil }
        }
        #expect(total == big.count)
        #expect(sizes.allSatisfy { $0 <= GuestLimits.terminalPayloadBytes })
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        closeAll([inp.a, inp.b, out.a, out.b])
        h.close()
    }

    @Test func aClosedStdoutDoesNotStopTheSession() {
        let h = Harness()
        let inp = Pair.pipePair()
        let out = Pair.pipePair()
        Darwin.close(out.a)  // the reader is gone: writes get EPIPE
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: out.b))
        writeAll(h.daemonEnd, encode(.data(Array("x".utf8))))
        writeAll(h.daemonEnd, encode(.data(Array("y".utf8))))
        writeAll(h.daemonEnd, encode(.exit(code: 5, signal: 0)))
        #expect(h.finish() == .exited(status: 5))
        closeAll([inp.a, inp.b, out.b])
        h.close()
    }

    @Test func aWrongDirectionFrameFailsTheSession() {
        let h = Harness()
        let inp = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: out.b))
        writeAll(h.daemonEnd, (try! TerminalFrame.endOfInput.frame(direction: .toGuest)).encoded())
        _ = h.finish()
        #expect(h.failure.withLock { $0 })
        closeAll([inp.a, inp.b, out.a, out.b])
        h.close()
    }

    /// The data bytes of every frame the daemon side got, and whether any other frame came.
    func sentData(_ h: Harness) -> (data: [UInt8], other: [TerminalFrame]) {
        Darwin.close(h.sessionEnd)
        let got = frames(readUntil(h.daemonEnd) { _ in false }, .toGuest)
        var data: [UInt8] = []
        var other: [TerminalFrame] = []
        for frame in got {
            if case .data(let bytes) = frame { data += bytes } else { other.append(frame) }
        }
        return (data, other)
    }

    /// Ctrl-] at a terminal leaves, for an attached terminal and for `run -i` alike. Ctrl-C
    /// before it still goes to the agent as a byte; the key and what follows it are never
    /// sent, nor a signal or the end of input. The terminal is restored and the exit is 0.
    @Test(arguments: [false, true])
    func theDetachKeyLeavesAndSendsNothingForIt(guest: Bool) {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: out.b), guest: guest)
        #expect(waitFor { isRaw(tty.b) })
        writeAll(tty.a, Array("ab".utf8))
        let first = readUntil(h.daemonEnd) {
            frames($0, .toGuest).contains(.data(Array("ab".utf8)))
        }
        #expect(frames(first, .toGuest).contains(.data(Array("ab".utf8))))
        writeAll(tty.a, [0x03, 0x1D, 0x7A])
        let outcome = h.finish()
        #expect(outcome == .detachKey)
        #expect(outcome?.exitStatus == 0)
        #expect(!isRaw(tty.b))
        let sent = sentData(h)
        #expect(sent.data == [0x03])
        #expect(sent.other.filter { if case .resize = $0 { false } else { true } }.isEmpty)
        closeAll([tty.a, tty.b, out.a, out.b, h.daemonEnd])
    }

    /// The enhanced form of the key mixed with other bytes in one read is found too.
    @Test func theEnhancedKeyFormMixedWithOtherBytesLeaves() {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: out.b), guest: true)
        #expect(waitFor { isRaw(tty.b) })
        writeAll(tty.a, Array("hi\u{1B}[A\u{1B}[93;5uzz".utf8))
        #expect(h.finish() == .detachKey)
        #expect(sentData(h).data == Array("hi\u{1B}[A".utf8))
        closeAll([tty.a, tty.b, out.a, out.b, h.daemonEnd])
    }

    /// A held start of a sequence that gets no rest is sent as it is, without a key press.
    @Test func aHeldStartIsSentWhenNoMoreInputComes() {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: out.b))
        #expect(waitFor { isRaw(tty.b) })
        writeAll(tty.a, Array("\u{1B}[9".utf8))
        let got = readUntil(h.daemonEnd) {
            frames($0, .toGuest).contains(.data(Array("\u{1B}[9".utf8)))
        }
        #expect(frames(got, .toGuest).contains(.data(Array("\u{1B}[9".utf8))))
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        closeAll([tty.a, tty.b, out.a, out.b])
        h.close()
    }

    /// Medium 1: a terminal the agent keeps gets its modes reset before the shell has it back,
    /// after the detach key and after a guest's hangup; the bytes come before the cooked mode.
    @Test(arguments: [false, true])
    func leavingWhileTheAgentRunsResetsTheTerminalModes(bySignal: Bool) {
        let h = Harness()
        let tty = Pair.pty()
        h.start(StandardDescriptors(input: tty.b, output: tty.b, error: tty.b), guest: true)
        #expect(waitFor { isRaw(tty.b) })
        // The agent turned on kitty keys, mouse reporting and the alternate screen.
        writeAll(h.daemonEnd, encode(.data(Array("hi\u{1B}[>1u\u{1B}[?1003h\u{1B}[?1049h".utf8))))
        _ = readUntil(tty.a) { holds($0, Array("\u{1B}[?1049h".utf8)) }
        if bySignal { h.signals.send(.hangUp) } else { writeAll(tty.a, [0x1D]) }
        // The pty's master is read before the session is awaited: restoring the settings waits
        // for the output to drain, as a terminal window would read it.
        let shown = drain(tty.a, for: 0.5)
        #expect(h.finish() == (bySignal ? .detached(.hangUp) : .detachKey))
        #expect(holds(shown, TerminalSession.modeReset))
        for part in [
            "\u{1B}[<99u", "\u{1B}[?2004l", "\u{1B}[?1003l", "\u{1B}[?1049l", "\u{1B}[?25h",
        ] {
            #expect(holds(shown, Array(part.utf8)), "\(part.debugDescription)")
        }
        closeAll([tty.a, tty.b])
        h.close()
    }

    /// Medium 1: an agent that exits cleaned up its own modes, so a normal exit writes no reset
    /// (its `CSI ? 1049 l` could disturb the shell's screen for nothing); nor does a pipe.
    @Test func aNormalExitAndAPipeGetNoReset() {
        let h = Harness()
        let tty = Pair.pty()
        h.start(StandardDescriptors(input: tty.b, output: tty.b, error: tty.b))
        #expect(waitFor { isRaw(tty.b) })
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        let shown = drain(tty.a, for: 0.3)
        #expect(h.finish() == .exited(status: 0))
        #expect(!holds(shown, Array("\u{1B}[?1049l".utf8)))
        closeAll([tty.a, tty.b])
        h.close()

        let p = Harness()
        let input = Pair.pty()
        let out = Pair.pipePair()
        p.start(StandardDescriptors(input: input.b, output: out.b, error: out.b), guest: true)
        #expect(waitFor { isRaw(input.b) })
        writeAll(input.a, [0x1D])
        #expect(p.finish() == .detachKey)
        #expect(drain(out.a, for: 0.2).isEmpty)
        closeAll([input.a, input.b, out.a, out.b])
        p.close()
    }

    /// Low 1: a held start is sent 50 ms after it was first held, even while the agent prints
    /// every 10 ms and so wakes the session again and again.
    @Test func aHeldStartIsSentInTimeWhileTheAgentPrints() {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: out.b))
        #expect(waitFor { isRaw(tty.b) })
        let printing = Flag()
        let daemonEnd = h.daemonEnd
        Thread.detachNewThread {
            while printing.on {
                _ = TerminalSession.writeAll(daemonEnd, encode(.data([0x2E])))
                usleep(10_000)
            }
        }
        Thread.detachNewThread {
            while printing.on { _ = drain(out.a, for: 0.05) }
        }
        usleep(50_000)
        writeAll(tty.a, Array("\u{1B}[9".utf8))
        let got = readUntil(h.daemonEnd, seconds: 60) {
            frames($0, .toGuest).contains(.data(Array("\u{1B}[9".utf8)))
        }
        #expect(frames(got, .toGuest).contains(.data(Array("\u{1B}[9".utf8))))
        printing.on = false
        usleep(60_000)
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        closeAll([tty.a, tty.b, out.a, out.b])
        h.close()
    }

    /// Low 2: a paste that holds 0x1D and the text of the key reaches the agent whole, also when
    /// the paste and its markers are split across reads; Ctrl-] after the paste still leaves.
    @Test func aPasteIsNotScannedForTheKey() {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: out.b))
        #expect(waitFor { isRaw(tty.b) })
        let parts = ["\u{1B}[20", "0~a\u{1D}b\u{1B}[93;5u", "c\u{1B}[2", "01~"]
        var sent: [UInt8] = []
        for part in parts {
            sent += Array(part.utf8)
            writeAll(tty.a, Array(part.utf8))
            usleep(100_000)
        }
        writeAll(tty.a, Array("z\u{1D}y".utf8))
        #expect(h.finish() == .detachKey)
        #expect(sentData(h).data == sent + Array("z".utf8))
        closeAll([tty.a, tty.b, out.a, out.b, h.daemonEnd])
    }

    /// Low 3: once a `run -i` session forwarded SIGTERM and waits for the exit, Ctrl-] no longer
    /// leaves; the byte reaches the agent and the session ends with the agent's exit.
    @Test func theKeyDoesNotLeaveWhileAStopIsPending() {
        let h = Harness()
        let tty = Pair.pty()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: tty.b, output: out.b, error: out.b), exitWait: 3)
        #expect(waitFor { isRaw(tty.b) })
        h.signals.send(.terminate)
        let got = readUntil(h.daemonEnd) { frames($0, .toGuest).contains(.signal(.term)) }
        #expect(frames(got, .toGuest).contains(.signal(.term)))
        #expect(waitFor { !isRaw(tty.b) })
        writeAll(tty.a, [0x1D, 0x0A])
        let after = readUntil(h.daemonEnd) {
            frames($0, .toGuest).contains {
                if case .data(let d) = $0 { d.contains(0x1D) } else { false }
            }
        }
        #expect(
            frames(after, .toGuest).contains {
                if case .data(let d) = $0 { d.contains(0x1D) } else { false }
            })
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 15)))
        #expect(h.finish() == .exited(status: 143))
        closeAll([tty.a, tty.b, out.a, out.b])
        h.close()
    }

    /// Security negative test: input that is not a terminal (a script's pipe) is never
    /// scanned, so a 0x1D byte in it reaches the agent unchanged and does not end the session.
    @Test func aPipedDetachByteIsPassedThrough() {
        let h = Harness()
        let inp = Pair.pipePair()
        let out = Pair.pipePair()
        h.start(StandardDescriptors(input: inp.a, output: out.b, error: out.b), guest: true)
        writeAll(inp.b, [0x41, 0x1D, 0x42])
        let got = readUntil(h.daemonEnd) {
            frames($0, .toGuest).flatMap { (f: TerminalFrame) -> [UInt8] in
                if case .data(let d) = f { d } else { [] }
            }.count >= 3
        }
        #expect(
            frames(got, .toGuest).flatMap { (f: TerminalFrame) -> [UInt8] in
                if case .data(let d) = f { d } else { [] }
            }
                == [0x41, 0x1D, 0x42])
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        #expect(h.finish() == .exited(status: 0))
        closeAll([inp.a, inp.b, out.a, out.b])
        h.close()
    }
}
