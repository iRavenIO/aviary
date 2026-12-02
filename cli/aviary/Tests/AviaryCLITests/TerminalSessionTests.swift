import AviaryKit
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

/// Reads from `fd` until `done` is true for what has come in, or 5 seconds pass.
func readUntil(_ fd: Int32, _ done: ([UInt8]) -> Bool) -> [UInt8] {
    var all: [UInt8] = []
    let end = Date(timeIntervalSinceNow: 5)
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

func waitFor(_ condition: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: 5)
    while !condition() && Date() < end { usleep(5_000) }
    return condition()
}

/// One session on its own thread, with a fake daemon end on a socketpair.
final class Harness: @unchecked Sendable {
    let daemonEnd: Int32
    let sessionEnd: Int32
    let signals = FakeSignalSource()
    let result = Mutex<TerminalSessionResult?>(nil)
    let failure = Mutex<Bool>(false)
    let done = DispatchSemaphore(value: 0)

    init() {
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

@Suite(.serialized) struct TerminalSessionTests {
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
}
