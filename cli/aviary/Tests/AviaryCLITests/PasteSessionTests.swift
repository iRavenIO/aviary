import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviary

/// Pastes of files at a real terminal (a pty), in the terminal session.
@Suite(.serialized, .ownThreads) struct PasteSessionTests {
    let start = PasteFilter.pasteStart
    let end = PasteFilter.pasteEnd

    final class Bytes: Sendable { let value = Mutex<[UInt8]>([]) }
    let raw = Bytes()

    func run(_ h: Harness, _ standard: StandardDescriptors, _ paste: PasteImport?) {
        let session = TerminalSession(
            daemon: h.sessionEnd, standard: standard, filterOn: true, signals: h.signals,
            exitWait: 2, guest: true, pasteImport: paste)
        Thread.detachNewThread {
            let outcome = try? session.run()
            h.result.withLock { $0 = outcome }
            h.done.signal()
        }
    }

    func received() -> [UInt8] {
        let bytes = raw.value.withLock { $0 }
        return frames(bytes, .toGuest).flatMap { frame -> [UInt8] in
            if case .data(let b) = frame { return b }
            return []
        }
    }

    /// All data the daemon end got so far, read until it holds `part`, or `seconds`.
    @discardableResult
    func data(_ h: Harness, until part: [UInt8], seconds: TimeInterval = 60) -> [UInt8] {
        var data = received()
        let end = Date(timeIntervalSinceNow: seconds)
        while !(part.isEmpty ? false : holds(data, part)) && Date() < end {
            var p = pollfd(fd: h.daemonEnd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, 20) > 0 {
                var buf = [UInt8](repeating: 0, count: 65_536)
                let n = read(h.daemonEnd, &buf, buf.count)
                if n <= 0 { break }
                raw.value.withLock { $0 += buf[0..<n] }
            }
            data = received()
        }
        return data
    }

    func waitRaw(_ fd: Int32) {
        #expect(
            waitFor {
                var t = termios()
                tcgetattr(fd, &t)
                return t.c_lflag & tcflag_t(ICANON) == 0
            })
    }

    func finish(_ h: Harness, _ fds: [Int32]) {
        writeAll(h.daemonEnd, encode(.exit(code: 0, signal: 0)))
        _ = h.finish()
        closeAll(fds + [h.daemonEnd, h.sessionEnd])
    }

    /// A session at a pty, with `paste`; the pty, the output pipe and the error pipe.
    func begin(_ h: Harness, _ paste: PasteImport?) -> (tty: Pair, out: Pair, err: Pair) {
        let tty = Pair.pty()
        let out = Pair.pipePair()
        let err = Pair.pipePair()
        run(h, StandardDescriptors(input: tty.b, output: out.b, error: err.b), paste)
        waitRaw(tty.b)
        return (tty, out, err)
    }

    func all(_ p: (tty: Pair, out: Pair, err: Pair)) -> [Int32] {
        [p.tty.a, p.tty.b, p.out.a, p.out.b, p.err.a, p.err.b]
    }

    func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    @Test func aDroppedFileGoesInAndItsGuestPathIsSent() {
        let box = PasteSandbox()
        let file = box.file("out/a b.txt")
        let record = ImportRecord()
        let h = Harness()
        let p = begin(h, fakeImport(folder: box.root + "/proj", record: record))
        let typed = file.replacingOccurrences(of: " ", with: "\\ ") + " "
        // The marks and the text in separate writes; then input behind the paste.
        writeAll(p.tty.a, bytes("x") + Array(start.prefix(3)))
        writeAll(p.tty.a, Array(start.dropFirst(3)) + bytes(typed))
        writeAll(p.tty.a, end + bytes("zz"))
        let expected = bytes("x") + start + bytes("/mnt/share/inbox/1-a_b.txt") + end + bytes("zz")
        #expect(data(h, until: expected) == expected)
        #expect(record.calls.withLock { $0 } == [["a b.txt"]])
        // A stderr that is not a terminal is told, in one line.
        let line = String(decoding: readUntil(p.err.a) { $0.last == 0x0A }, as: UTF8.self)
        #expect(line == "aviary: 1 pasted file handed to the run\n")
        finish(h, all(p))
    }

    /// Negative: ordinary text with a path in it, a folder, a FIFO, a hidden file, a link: byte
    /// for byte, and the daemon is not asked.
    @Test func otherPastesPassByteForByte() {
        let box = PasteSandbox()
        let record = ImportRecord()
        let h = Harness()
        let p = begin(h, fakeImport(folder: "/elsewhere", record: record))
        var sent: [UInt8] = []
        let file = box.file("a.txt")
        for text in [
            "read " + file, box.folder("d"), box.fifo("p"), box.file(".netrc"),
            box.link("l", to: file), "hello",
        ] {
            sent += start + bytes(text) + end
        }
        writeAll(p.tty.a, sent)
        #expect(data(h, until: sent) == sent)
        #expect(record.calls.withLock { $0 }.isEmpty)
        finish(h, all(p))
    }

    /// Negative: with the option off (no `PasteImport`), a file's path passes as text.
    @Test func turnedOffAFilePathPassesAsText() {
        let box = PasteSandbox()
        let h = Harness()
        let p = begin(h, nil)
        let sent = start + bytes(box.file("a.txt")) + end
        writeAll(p.tty.a, sent)
        #expect(data(h, until: sent) == sent)
        finish(h, all(p))
    }

    /// Negative: input from a pipe is a script's and is never looked at.
    @Test func pipedInputIsNotFiltered() {
        let box = PasteSandbox()
        let record = ImportRecord()
        let h = Harness()
        let input = Pair.pipePair()
        let out = Pair.pipePair()
        run(
            h, StandardDescriptors(input: input.a, output: out.b, error: out.b),
            fakeImport(folder: "/elsewhere", record: record))
        let sent = start + bytes(box.file("a.txt")) + end
        writeAll(input.b, sent)
        #expect(data(h, until: sent) == sent)
        #expect(record.calls.withLock { $0 }.isEmpty)
        finish(h, [input.a, input.b, out.a, out.b])
    }

    /// A refusal sends the paste as it was and writes one line to a stderr that is not a
    /// terminal.
    @Test func aRefusalSendsTheOriginalAndOneLine() {
        let box = PasteSandbox()
        let h = Harness()
        let p = begin(
            h,
            fakeImport(folder: "/elsewhere", record: ImportRecord()) { _ in
                .failure(PasteImportFailure(text: "Too large."))
            })
        let sent = start + bytes(box.file("a.txt")) + end + bytes("k")
        writeAll(p.tty.a, sent)
        #expect(data(h, until: sent) == sent)
        let line = String(decoding: readUntil(p.err.a) { $0.last == 0x0A }, as: UTF8.self)
        #expect(line == "aviary: the pasted files did not go into the run: Too large.\n")
        finish(h, all(p))
    }

    /// Negative: a daemon that does not answer in time does not hold the input.
    @Test func aSlowDaemonDoesNotHoldTheInput() {
        let box = PasteSandbox()
        let h = Harness()
        let p = begin(
            h, fakeImport(folder: "/elsewhere", record: ImportRecord(), delay: 300, timeout: 0.3))
        let sent = start + bytes(box.file("a.txt")) + end + bytes("q")
        let began = Date()
        writeAll(p.tty.a, sent)
        #expect(data(h, until: sent) == sent)
        #expect(Date().timeIntervalSince(began) < 60)
        finish(h, all(p))
    }

    /// Negative: a paste start with no end holds the input only for the wait.
    @Test func aPasteWithNoEndIsSentAfterTheWait() {
        let h = Harness()
        let p = begin(h, fakeImport(folder: "/elsewhere", record: ImportRecord(), heldWait: 200))
        let began = Date()
        let first = start + bytes("/etc/hosts")
        writeAll(p.tty.a, first)
        #expect(data(h, until: first) == first)
        #expect(Date().timeIntervalSince(began) < 60)
        writeAll(p.tty.a, end + bytes("z"))
        #expect(data(h, until: first + end + bytes("z")) == first + end + bytes("z"))
        finish(h, all(p))
    }

    /// Waits until the fake daemon was asked: the hand-over is pending.
    func waitCalled(_ record: ImportRecord) {
        #expect(waitFor { !record.calls.withLock { $0 }.isEmpty })
    }

    /// Keys typed during a hand-over are kept and sent after the paste.
    @Test func keysTypedDuringAHandOverFollowThePaste() {
        let box = PasteSandbox()
        let record = ImportRecord()
        let h = Harness()
        let p = begin(h, fakeImport(folder: "/elsewhere", record: record, delay: 0.5))
        writeAll(p.tty.a, start + bytes(box.file("a.txt")) + end)
        waitCalled(record)
        writeAll(p.tty.a, bytes("zz"))
        let expected = start + bytes("/mnt/share/inbox/1-a.txt") + end + bytes("zz")
        #expect(data(h, until: expected) == expected)
        finish(h, all(p))
    }

    /// Negative: Ctrl-C during a hand-over cancels it at once: the paste's text is
    /// dropped, its end mark is sent, then Ctrl-C; a late answer is not sent.
    @Test(arguments: [0.8, 300]) func ctrlCCancelsAHandOver(answersAfter: TimeInterval) {
        let box = PasteSandbox()
        let record = ImportRecord()
        let h = Harness()
        let p = begin(h, fakeImport(folder: "/elsewhere", record: record, delay: answersAfter))
        writeAll(p.tty.a, start + bytes(box.file("a.txt")) + end)
        waitCalled(record)
        let began = Date()
        writeAll(p.tty.a, [0x03])
        let expected = start + end + [0x03]
        #expect(data(h, until: expected) == expected)
        #expect(Date().timeIntervalSince(began) < 60)
        // After the fake's late answer, where it comes: still nothing more.
        #expect(data(h, until: [], seconds: 1) == expected)
        finish(h, all(p))
    }

    /// Negative: the detach key during a hand-over cancels it and leaves.
    @Test func theDetachKeyCancelsAHandOverAndLeaves() {
        let box = PasteSandbox()
        let record = ImportRecord()
        let h = Harness()
        let p = begin(h, fakeImport(folder: "/elsewhere", record: record, delay: 3))
        writeAll(p.tty.a, start + bytes(box.file("a.txt")) + end)
        waitCalled(record)
        writeAll(p.tty.a, [0x1D])
        #expect(h.finish() == .detachKey)
        #expect(data(h, until: start + end) == start + end)
        closeAll(all(p) + [h.daemonEnd, h.sessionEnd])
    }

    /// Negative: a guest that leaves on a signal during a hand-over ends the paste
    /// with its text as it was, so the run's other terminals are not left inside a paste.
    @Test func aSignalDuringAHandOverEndsThePaste() {
        let box = PasteSandbox()
        let record = ImportRecord()
        let h = Harness()
        let p = begin(h, fakeImport(folder: "/elsewhere", record: record, delay: 3))
        let sent = start + bytes(box.file("a.txt")) + end
        writeAll(p.tty.a, sent)
        waitCalled(record)
        h.signals.send(.terminate)
        #expect(h.finish() == .detached(.terminate))
        #expect(data(h, until: sent) == sent)
        closeAll(all(p) + [h.daemonEnd, h.sessionEnd])
    }

    /// Negative: more than 64 KB typed behind a hand-over gives it up; nothing is lost.
    @Test func tooMuchInputBehindAHandOverGivesItUp() {
        let box = PasteSandbox()
        let record = ImportRecord()
        let h = Harness()
        let p = begin(h, fakeImport(folder: "/elsewhere", record: record, delay: 3))
        let pasted = start + bytes(box.file("a.txt")) + end
        writeAll(p.tty.a, pasted)
        waitCalled(record)
        let typed = [UInt8](repeating: 0x61, count: TerminalSession.maxQueuedBytes + 4096)
        // On another thread: the session's frames fill the socket until this test reads them.
        let master = p.tty.a
        Thread.detachNewThread {
            for offset in stride(from: 0, to: typed.count, by: 512) {
                _ = TerminalSession.writeAll(
                    master, Array(typed[offset..<min(typed.count, offset + 512)]))
            }
        }
        #expect(data(h, until: pasted + typed) == pasted + typed)
        finish(h, all(p))
    }
}
