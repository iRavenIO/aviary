import AviaryKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryTelemetry

/// The fan-out between the guest's terminal and up to 4 host terminals, and the recording tap
/// (M2b task 6, plan rulings T3 and T4).
@Suite struct TerminalFanOutTests {
    private struct Rig {
        let fanOut: TerminalFanOut
        let link: LinkRecorder
        let events: RelayEvents
    }

    private func makeRig(
        lagLimit: Int = TerminalFanOut.lagLimit, recording: TerminalRecording? = nil
    ) -> Rig {
        let link = LinkRecorder()
        let events = RelayEvents()
        let fanOut = TerminalFanOut(
            guest: link, handlers: events.handlers, recording: recording, lagLimit: lagLimit)
        return Rig(fanOut: fanOut, link: link, events: events)
    }

    /// The test's end of a terminal: a duplicate of the client's descriptor, so the handle the
    /// fan-out returned can go.
    private func terminal(_ rig: Rig) throws -> GuestEnd {
        let handle = try rig.fanOut.attach()
        return GuestEnd(descriptor: dup(handle.fileDescriptor), terminal: true)
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-fanout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func theLimitsAreTheRulingsStartingValues() {
        #expect(TerminalFanOut.terminalLimit == 4)
        #expect(TerminalFanOut.lagLimit == 4 * 1_048_576)
    }

    @Test func everyTerminalGetsTheOutputAndMaySendInput() async throws {
        let rig = makeRig()
        defer { rig.fanOut.close() }
        let a = try terminal(rig)
        let b = try terminal(rig)
        rig.fanOut.start()
        rig.fanOut.receive(.data(Array("shared".utf8)))
        rig.fanOut.receive(.stderr(Array("err".utf8)))
        for end in [a, b] {
            #expect(await offPool({ end.readTerminal(.fromGuest) }) == .data(Array("shared".utf8)))
            #expect(await offPool({ end.readTerminal(.fromGuest) }) == .stderr(Array("err".utf8)))
        }
        try a.send(terminal: .data([1]), direction: .toGuest)
        #expect(await eventually { rig.link.sent.count == 1 })
        try b.send(terminal: .signal(.int), direction: .toGuest)
        #expect(await eventually { rig.link.sent.count == 2 })
        try b.send(terminal: .endOfInput, direction: .toGuest)
        #expect(await eventually { rig.link.sent.count == 3 })
        #expect(rig.link.sent == [.data([1]), .signal(.int), .endOfInput])
    }

    @Test func theLastResizeThatArrivesWins() async throws {
        let rig = makeRig()
        defer { rig.fanOut.close() }
        let a = try terminal(rig)
        let b = try terminal(rig)
        rig.fanOut.start()
        try a.send(terminal: .resize(rows: 30, columns: 100), direction: .toGuest)
        #expect(await eventually { rig.link.sent.count == 1 })
        try b.send(terminal: .resize(rows: 50, columns: 132), direction: .toGuest)
        #expect(await eventually { rig.link.sent.count == 2 })
        #expect(rig.link.sent.last == .resize(rows: 50, columns: 132))
    }

    @Test func aLateTerminalSeesOnlyLaterOutput() async throws {
        let rig = makeRig()
        defer { rig.fanOut.close() }
        let a = try terminal(rig)
        rig.fanOut.start()
        rig.fanOut.receive(.data(Array("early".utf8)))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) == .data(Array("early".utf8)))
        let late = try terminal(rig)
        rig.fanOut.receive(.data(Array("late".utf8)))
        #expect(await offPool({ late.readTerminal(.fromGuest) }) == .data(Array("late".utf8)))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) == .data(Array("late".utf8)))
    }

    @Test func theExitGoesToEveryTerminalAndIsReportedOnce() async throws {
        let rig = makeRig()
        let a = try terminal(rig)
        let b = try terminal(rig)
        rig.fanOut.start()
        rig.fanOut.receive(.exit(code: 3, signal: 0))
        for end in [a, b] {
            #expect(await offPool({ end.readTerminal(.fromGuest) }) == .exit(code: 3, signal: 0))
            #expect(await offPool({ end.waitForEndOfStream() }))
        }
        #expect(await eventually { rig.events.exits == [[3, 0]] })
        #expect(rig.events.closed == 0)
        // No terminal joins after the exit.
        #expect(throws: AviaryError.self) { _ = try rig.fanOut.attach() }
    }

    @Test func theRunEndsWhenTheLastTerminalCloses() async throws {
        let rig = makeRig()
        defer { rig.fanOut.close() }
        let a = try terminal(rig)
        let b = try terminal(rig)
        rig.fanOut.start()
        a.shutDown()
        #expect(await eventually { rig.fanOut.terminalCount == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.events.closed == 0)
        b.shutDown()
        #expect(await eventually { rig.events.closed == 1 })
        #expect(rig.events.failures.isEmpty)
        do {
            _ = try rig.fanOut.attach()
            Issue.record("a terminal joined a run whose terminals had all closed")
        } catch {
            #expect(error.code == .invalidState)
        }
    }

    @Test func aTerminalThatClosesBeforeTheStartDoesNotEndTheRun() async throws {
        let rig = makeRig()
        defer { rig.fanOut.close() }
        let a = try terminal(rig)
        a.shutDown()
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.events.closed == 0)
    }

    @Test func aFrameTheRelayRefusesFailsTheRun() async throws {
        let rig = makeRig()
        let a = try terminal(rig)
        _ = try terminal(rig)
        rig.fanOut.start()
        a.send(
            bytes: try TerminalFrame.exit(code: 0, signal: 0).frame(direction: .fromGuest).encoded()
        )
        #expect(await eventually { rig.events.failures.count == 1 })
        #expect(rig.link.sent.isEmpty)
    }

    // MARK: Negative tests: the terminal limit

    @Test func theFifthTerminalIsRefusedWithCapacity() async throws {
        let rig = makeRig()
        defer { rig.fanOut.close() }
        var ends: [GuestEnd] = []
        for _ in 0..<TerminalFanOut.terminalLimit { ends.append(try terminal(rig)) }
        do {
            _ = try rig.fanOut.attach()
            Issue.record("a fifth terminal was attached")
        } catch {
            #expect(error.code == .capacity)
        }
        #expect(rig.fanOut.terminalCount == TerminalFanOut.terminalLimit)
        // A terminal that leaves frees its place.
        rig.fanOut.start()
        ends[0].shutDown()
        #expect(await eventually { rig.fanOut.terminalCount == TerminalFanOut.terminalLimit - 1 })
        _ = try terminal(rig)
    }

    // MARK: Negative tests: a terminal that falls behind is cut alone

    @Test func aTerminalThatFallsBehindIsClosedAloneWithASentence() async throws {
        let limit = 512 * 1024
        let rig = makeRig(lagLimit: limit)
        defer { rig.fanOut.close() }
        let slow = try terminal(rig)
        let fast = try terminal(rig)
        rig.fanOut.start()
        let chunk = [UInt8](repeating: 0x41, count: 16 * 1024)
        let total = 400
        let read = Mutex(0)
        let reader = Task {
            await offPool { () -> Int in
                while read.withLock({ $0 }) < total, fast.readTerminal(.fromGuest) != nil {
                    read.withLock { $0 += 1 }
                }
                return read.withLock { $0 }
            }
        }
        // The fast terminal keeps up; the slow one never reads. 6.25 MiB in all.
        for index in 0..<total {
            while index - read.withLock({ $0 }) >= 8 { try await Task.sleep(for: .milliseconds(1)) }
            rig.fanOut.receive(.data(chunk))
        }
        #expect(await reader.value == total)
        #expect(rig.fanOut.terminalCount == 1)
        #expect(rig.events.failures.isEmpty)
        #expect(rig.events.closed == 0)
        // The slow terminal's stream ends with the sentence after what it had taken.
        var last: TerminalFrame?
        while let frame = await offPool({ slow.readTerminal(.fromGuest, timeout: 3) }) {
            last = frame
        }
        #expect(last == .data(Array(TerminalRelay.cutSentence(bufferLimit: limit).utf8)))
        // The run goes on for the other terminal.
        rig.fanOut.receive(.data(Array("still here".utf8)))
        #expect(await offPool({ fast.readTerminal(.fromGuest) }) == .data(Array("still here".utf8)))
    }

    @Test func whenEveryTerminalFallsBehindTheRunEndsAsAStopDoes() async throws {
        let limit = 256 * 1024
        let rig = makeRig(lagLimit: limit)
        defer { rig.fanOut.close() }
        let slow = try terminal(rig)
        _ = try terminal(rig)
        rig.fanOut.start()
        let chunk = [UInt8](repeating: 0x42, count: 16 * 1024)
        for _ in 0..<200 { rig.fanOut.receive(.data(chunk)) }
        // Both fell behind: both are cut, and then the run ends as a Stop does.
        #expect(await eventually { rig.events.closed == 1 })
        #expect(rig.events.failures.isEmpty)
        #expect(await offPool({ slow.waitForEndOfStream(timeout: 5) }))
    }

    // MARK: The recording tap

    @Test func outputAndResizesAreRecordedAndInputNever() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = ManualClock()
        let rig = makeRig(
            recording: TerminalRecording(
                runFolderPath: folder.path, columns: 80, rows: 24, clock: clock))
        let a = try terminal(rig)
        rig.fanOut.start()
        rig.fanOut.receive(.data(Array("Password: ".utf8)))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) != nil)
        // What the user types is input: it reaches the guest but not the file.
        try a.send(terminal: .data(Array("hunter2-secret\r".utf8)), direction: .toGuest)
        try a.send(terminal: .resize(rows: 40, columns: 120), direction: .toGuest)
        #expect(await eventually { rig.link.sent.count == 2 })
        rig.fanOut.receive(.stderr(Array("pipe error".utf8)))
        rig.fanOut.close()
        await rig.fanOut.recordingClosed()

        let text = try String(
            contentsOf: folder.appendingPathComponent(CastRecorder.fileName), encoding: .utf8)
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.first?.hasPrefix("{\"version\":2,\"width\":80,\"height\":24,") == true)
        #expect(lines.contains { $0.contains("\"o\",\"Password: \"") })
        #expect(lines.contains { $0.contains("\"r\",\"120x40\"") })
        #expect(lines.contains { $0.contains("\"o\",\"pipe error\"") })
        #expect(!text.contains("hunter2"), "input was recorded")
        let mode = try FileManager.default.attributesOfItem(
            atPath: folder.appendingPathComponent(CastRecorder.fileName).path)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o600)
    }

    @Test func aRecordingThatCannotBeWrittenNeverFailsTheRun() async throws {
        let rig = makeRig(
            recording: TerminalRecording(
                runFolderPath: "/nonexistent-aviary-\(UUID().uuidString)", columns: 80, rows: 24))
        let a = try terminal(rig)
        rig.fanOut.start()
        rig.fanOut.receive(.data(Array("hello".utf8)))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) == .data(Array("hello".utf8)))
        rig.fanOut.receive(.exit(code: 0, signal: 0))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) == .exit(code: 0, signal: 0))
        #expect(await eventually { rig.events.exits == [[0, 0]] })
        #expect(rig.events.failures.isEmpty)
    }

    @Test func aRecorderThatFallsBehindStopsAloneAndTheRunGoesOn() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = LinkRecorder()
        let events = RelayEvents()
        // A queue of 1 byte: the second output cannot wait, so the recording stops.
        let fanOut = TerminalFanOut(
            guest: link, handlers: events.handlers,
            recording: TerminalRecording(runFolderPath: folder.path, columns: 80, rows: 24),
            recordingQueueLimit: 1)
        let handle = try fanOut.attach()
        let a = GuestEnd(descriptor: dup(handle.fileDescriptor), terminal: true)
        fanOut.start()
        fanOut.receive(.data([0x61]))
        fanOut.receive(.data([0x62, 0x63]))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) == .data([0x61]))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) == .data([0x62, 0x63]))
        await fanOut.recordingClosed()
        #expect(events.failures.isEmpty)
        fanOut.close()
        let text = try String(
            contentsOf: folder.appendingPathComponent(CastRecorder.fileName), encoding: .utf8)
        #expect(!text.contains("bc"))
    }

    // MARK: The reason a recording stops (ruling T11)

    private func stoppedRig(
        recording: TerminalRecording, reasons: Reasons
    ) -> Rig {
        let link = LinkRecorder()
        let events = RelayEvents()
        let fanOut = TerminalFanOut(
            guest: link, handlers: events.handlers, recording: recording,
            recordingStopped: { reason in reasons.add(reason) })
        return Rig(fanOut: fanOut, link: link, events: events)
    }

    @Test func aFolderThatCannotBeWrittenGivesOneReasonAndTheTerminalStillWorks() async throws {
        let reasons = Reasons()
        let rig = stoppedRig(
            recording: TerminalRecording(
                runFolderPath: "/nonexistent-aviary-\(UUID().uuidString)", columns: 80, rows: 24),
            reasons: reasons)
        let a = try terminal(rig)
        rig.fanOut.start()
        rig.fanOut.receive(.data(Array("hello".utf8)))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) == .data(Array("hello".utf8)))
        rig.fanOut.receive(.data(Array("more".utf8)))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) == .data(Array("more".utf8)))
        rig.fanOut.close()
        await rig.fanOut.recordingClosed()
        let given = reasons.all
        #expect(given.count == 1)
        #expect(given.first?.contains("terminal recording") == true)
        #expect(!(given.first ?? "").contains("hello"))
        #expect(rig.events.failures.isEmpty)
    }

    @Test func aWriteFailureMidRunGivesOneReason() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let reasons = Reasons()
        let calls = Mutex(0)
        let rig = stoppedRig(
            recording: TerminalRecording(
                runFolderPath: folder.path, columns: 80, rows: 24,
                write: { fd, buffer, count in
                    // The header goes through; every later write fails.
                    let call = calls.withLock { n -> Int in
                        n += 1
                        return n
                    }
                    if call == 1 { return Darwin.write(fd, buffer, count) }
                    errno = EIO
                    return -1
                }),
            reasons: reasons)
        let a = try terminal(rig)
        rig.fanOut.start()
        for text in ["one", "two", "three"] {
            rig.fanOut.receive(.data(Array(text.utf8)))
            #expect(await offPool({ a.readTerminal(.fromGuest) }) == .data(Array(text.utf8)))
        }
        rig.fanOut.close()
        await rig.fanOut.recordingClosed()
        #expect(reasons.all.count == 1)
        #expect(rig.events.failures.isEmpty)
    }

    @Test func aCleanCloseGivesNoReason() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let reasons = Reasons()
        let rig = stoppedRig(
            recording: TerminalRecording(runFolderPath: folder.path, columns: 80, rows: 24),
            reasons: reasons)
        let a = try terminal(rig)
        rig.fanOut.start()
        rig.fanOut.receive(.data(Array("fine".utf8)))
        #expect(await offPool({ a.readTerminal(.fromGuest) }) == .data(Array("fine".utf8)))
        rig.fanOut.close()
        await rig.fanOut.recordingClosed()
        #expect(reasons.all.isEmpty)
    }
}

private final class Reasons: Sendable {
    private let list = Mutex<[String]>([])
    func add(_ reason: String) { list.withLock { $0.append(reason) } }
    var all: [String] { list.withLock { $0 } }
}

/// Runs a blocking read on a thread of its own, so the tests that wait on sockets do not take the
/// threads the relays need.
private func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: work()) }
    }
}
