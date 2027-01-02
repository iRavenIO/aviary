import AviaryKit
import AviaryTestSupport
import Foundation
import Synchronization
import Testing

@testable import AviaryTelemetry

/// Shell terminals: the channels open one connection on port 1019 per
/// shell, and `ShellRelay` relays it to the app's socket, bounded, recording nothing.
@Suite(.serialized, .ownThreads) struct ShellRelayTests {
    // MARK: Helpers

    /// Channels whose guest said hello with `protocolNumber`, and the control guest end.
    private func helloChannels(
        _ connector: TestConnector, _ recorder: Recorder,
        protocolNumber: Int = GuestProtocol.current
    ) async throws -> (GuestChannels, GuestEnd) {
        // An older guest is accepted by a host one protocol ahead of it.
        let channels = GuestChannels(
            connector: connector,
            settings: Fixture.fastSettings(
                protocolCurrent: min(GuestProtocol.current, protocolNumber + 1)),
            clock: SuspendingTelemetryClock(),
            handlers: recorder.handlers, kind: .run)
        await channels.start()
        let control = try #require(await connector.nextGuest(.control))
        try control.send(.hello(Fixture.hello(protocolNumber: protocolNumber)))
        _ = try await channels.waitForHello()
        return (channels, control)
    }

    /// The client's socket as a frame reader. The handle is closed; the reader owns a copy.
    private func clientEnd(_ handle: FileHandle) -> GuestEnd {
        let copy = dup(handle.fileDescriptor)
        try? handle.close()
        return GuestEnd(descriptor: copy, terminal: true)
    }

    private func frame(_ value: TerminalFrame, _ direction: TerminalDirection) throws -> [UInt8] {
        try value.frame(direction: direction).encoded()
    }

    /// A relay over a plain socket pair, with a counter of `closed` calls.
    private func pairRelay(clock: any TelemetryClock = SuspendingTelemetryClock()) throws -> (
        ShellRelay, client: GuestEnd, guest: GuestEnd, closes: ShellBox<Int>
    ) {
        let (relay, handle, guest, closes) = try rawRelay(clock: clock)
        return (relay, clientEnd(handle), guest, closes)
    }

    /// As `pairRelay`, with the client's own handle.
    private func rawRelay(clock: any TelemetryClock = SuspendingTelemetryClock()) throws -> (
        ShellRelay, client: FileHandle, guest: GuestEnd, closes: ShellBox<Int>
    ) {
        let (host, guest) = makeSocketPair(terminal: true)
        let closes = ShellBox(0)
        let opened = try ShellRelay.open(
            guest: host, clock: clock, closed: { closes.withLock { $0 += 1 } })
        return (opened.relay, opened.client, guest, closes)
    }

    // MARK: Opening

    @Test func aShellSendsTheResizeFirstAndRelaysBothWays() async throws {
        let connector = TestConnector(listening: [.control, .events, .shell])
        let recorder = Recorder()
        let (channels, control) = try await helloChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let connection = try await channels.openShell(rows: 30, columns: 100)
        let guest = try #require(await connector.nextGuest(.shell))
        let first = try #require(await guest.readFrame())
        #expect(
            try TerminalFrame.decode(frame: first, direction: .toGuest)
                == .resize(rows: 30, columns: 100))

        let opened = try ShellRelay.open(guest: connection)
        let client = clientEnd(opened.client)
        guest.send(bytes: try frame(.data(Array("hi".utf8)), .fromGuest))
        let out = try #require(await client.readFrame())
        #expect(
            try TerminalFrame.decode(frame: out, direction: .fromGuest) == .data(Array("hi".utf8)))
        client.send(bytes: try frame(.data(Array("ls\n".utf8)), .toGuest))
        let input = try #require(await guest.readFrame())
        #expect(
            try TerminalFrame.decode(frame: input, direction: .toGuest) == .data(Array("ls\n".utf8))
        )
        // A later resize past the bound is clamped, not refused.
        client.send(bytes: try frame(.resize(rows: 5000, columns: 2000), .toGuest))
        let resize = try #require(await guest.readFrame())
        #expect(
            try TerminalFrame.decode(frame: resize, direction: .toGuest)
                == .resize(rows: 1000, columns: 1000))
        // Nothing of the shell is recorded.
        #expect(!recorder.contains(.connected(.shell)))
        opened.relay.close()
        _ = control
    }

    /// Negative: a guest on protocol 2 gets the exact message and port 1019 is never touched.
    @Test func aProtocolTwoGuestIsRefusedWithoutConnecting() async throws {
        let connector = TestConnector(listening: [.control, .events, .shell])
        let (channels, _) = try await helloChannels(connector, Recorder(), protocolNumber: 2)
        defer { Task { await channels.close() } }
        await #expect(throws: AviaryError(.invalidState, message: GuestProtocol.noShellsMessage)) {
            _ = try await channels.openShell(rows: 24, columns: 80)
        }
        #expect(connector.attempts(.shell) == 0)
        #expect(
            GuestProtocol.noShellsMessage
                == "This run's image is older than shell terminals. Start the run again to rebuild it."
        )
    }

    /// Negative: no shell before hello, and none with a size outside 1 to 1000.
    @Test func noShellBeforeHelloOrWithABadSize() async throws {
        let connector = TestConnector(listening: [.control, .events, .shell])
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(),
            clock: SuspendingTelemetryClock(),
            handlers: Recorder().handlers, kind: .run)
        await channels.start()
        defer { Task { await channels.close() } }
        await #expect(throws: AviaryError.self) {
            _ = try await channels.openShell(rows: 24, columns: 80)
        }
        let control = try #require(await connector.nextGuest(.control))
        try control.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        for (rows, columns) in [(0, 80), (24, 0), (1001, 80), (24, 1001), (-5, 80)] {
            await #expect(throws: AviaryError(.invalidState, message: ShellLimits.sizeMessage)) {
                _ = try await channels.openShell(rows: rows, columns: columns)
            }
        }
        #expect(connector.attempts(.shell) == 0)
    }

    /// Negative: the ninth shell is refused; closing one lets a new one open; the channels'
    /// close closes every shell.
    @Test func atMostEightShellsAndCloseClosesThemAll() async throws {
        let connector = TestConnector(listening: [.control, .events, .shell])
        let (channels, control) = try await helloChannels(connector, Recorder())
        defer { _ = control }
        var open: [any GuestConnection] = []
        var guests: [GuestEnd] = []
        for _ in 0..<ShellLimits.perRun {
            open.append(try await channels.openShell(rows: 24, columns: 80))
            guests.append(try #require(await connector.nextGuest(.shell)))
        }
        #expect(await channels.shellCount == 8)
        await #expect(throws: AviaryError.self) {
            _ = try await channels.openShell(rows: 24, columns: 80)
        }
        #expect(connector.attempts(.shell) == 8)
        open[0].close()
        #expect(await guests[0].waitForEndOfStream())
        #expect(await channels.shellCount == 7)
        open[0] = try await channels.openShell(rows: 24, columns: 80)
        guests[0] = try #require(await connector.nextGuest(.shell))

        await channels.close()
        for guest in guests { #expect(await guest.waitForEndOfStream()) }
        #expect(await channels.shellCount == 0)
        await #expect(throws: AviaryError.self) {
            _ = try await channels.openShell(rows: 24, columns: 80)
        }
    }

    // MARK: The relay

    /// Negative: the guest closing at once closes the app's socket.
    @Test func theGuestClosingClosesTheClient() async throws {
        let (_, client, guest, closes) = try pairRelay()
        guest.shutDown()
        #expect(await client.waitForEndOfStream())
        #expect(await eventually { closes.withLock { $0 } == 1 })
    }

    /// Negative: the app closing its socket closes the guest connection, once.
    @Test func theClientClosingClosesTheGuest() async throws {
        let (relay, client, guest, closes) = try pairRelay()
        client.shutDown()
        #expect(await guest.waitForEndOfStream())
        #expect(await eventually { closes.withLock { $0 } == 1 })
        #expect(relay.hasEnded)
        relay.close()
        #expect(closes.withLock { $0 } == 1)
    }

    /// Negative: garbage or an over-long frame from the guest ends that shell only.
    @Test(arguments: [0, 1, 2])
    func aBadGuestFrameEndsThatShellOnly(_ kind: Int) async throws {
        let (_, client, guest, _) = try pairRelay()
        let (other, otherClient, otherGuest, otherCloses) = try pairRelay()
        switch kind {
        case 0:
            // An unknown frame type.
            guest.send(bytes: [0x7f, 0, 0, 0, 1, 0x41])
        case 1:
            // A length past the 64 KiB terminal limit.
            guest.send(bytes: [TerminalFrameType.data, 0x00, 0x10, 0x00, 0x01])
        default:
            // A frame of the wrong direction: a resize from the guest.
            guest.send(bytes: try frame(.resize(rows: 1, columns: 1), .toGuest))
        }
        #expect(await client.waitForEndOfStream())
        #expect(await guest.waitForEndOfStream())
        // The other shell goes on.
        otherGuest.send(bytes: try frame(.data([0x41]), .fromGuest))
        let out = try #require(await otherClient.readFrame())
        #expect(try TerminalFrame.decode(frame: out, direction: .fromGuest) == .data([0x41]))
        #expect(otherCloses.withLock { $0 } == 0)
        other.close()
    }

    /// Negative: a frame after the exit frame ends the shell.
    @Test func aFrameAfterExitEndsTheShell() async throws {
        let (_, client, guest, closes) = try pairRelay()
        guest.send(
            bytes: try frame(.exit(code: 0, signal: 0), .fromGuest)
                + frame(.data([0x41]), .fromGuest))
        #expect(await guest.waitForEndOfStream())
        #expect(await eventually { closes.withLock { $0 } == 1 })
        withExtendedLifetime(client) {}
    }

    /// Fast output to a client that reads reaches it whole; the guest is held back,
    /// the shell is not closed (a `cat` of a large file).
    @Test func bigOutputReachesAClientThatReads() async throws {
        let (relay, client, guest, closes) = try pairRelay()
        let piece = [UInt8](repeating: 0x41, count: 60_000)
        let chunk = try frame(.data(piece), .fromGuest)
        let rounds = 140  // about 8 MiB, eight times the old 1 MiB limit
        let writer = Task.detached(executorPreference: OwnThreads.executor) {
            for _ in 0..<rounds where guest.send(bytes: chunk) {}
        }
        var received = 0
        while received < rounds * piece.count {
            let next = try #require(await client.readFrame())
            guard
                case .data(let bytes) = try TerminalFrame.decode(frame: next, direction: .fromGuest)
            else {
                Issue.record("not data")
                break
            }
            received += bytes.count
            if received % (piece.count * 10) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        }
        await writer.value
        #expect(received == rounds * piece.count)
        #expect(!relay.hasEnded)
        #expect(closes.withLock { $0 } == 0)
        relay.close()
    }

    /// Negative: a client that reads nothing holds the guest back, and the shell ends
    /// only after 30 seconds of that; another shell goes on.
    @Test func aClientThatReadsNothingHoldsTheGuestBackThenEnds() async throws {
        let clock = ManualClock()
        let (relay, client, guest, closes) = try pairRelay(clock: clock)
        let (other, otherClient, otherGuest, _) = try pairRelay()
        let chunk = try frame(.data([UInt8](repeating: 0x41, count: 60_000)), .fromGuest)
        let sent = ShellBox(0)
        let writer = Task.detached(executorPreference: OwnThreads.executor) {
            for _ in 0..<1000 {
                guard guest.send(bytes: chunk) else { return }
                sent.withLock { $0 += 1 }
            }
        }
        #expect(await eventually { clock.sleeperCount == 1 })
        try await Task.sleep(for: .milliseconds(500))
        // Held back: socket buffers take a few frames, far from 1000.
        let held = sent.withLock { $0 }
        #expect(held < 100)
        clock.advance(by: .seconds(29))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!relay.hasEnded)
        #expect(sent.withLock { $0 } == held)
        clock.advance(by: .seconds(2))
        #expect(await eventually { closes.withLock { $0 } == 1 })
        #expect(await guest.waitForEndOfStream())
        await writer.value
        otherGuest.send(bytes: try frame(.data([0x42]), .fromGuest))
        let out = try #require(await otherClient.readFrame())
        #expect(try TerminalFrame.decode(frame: out, direction: .fromGuest) == .data([0x42]))
        other.close()
        withExtendedLifetime(client) {}
    }

    /// Negative: the client closing its socket is seen at once while a write to a
    /// guest that does not read waits; the guest connection closes and `closed` is called.
    @Test func aClosedClientIsSeenWhileAWriteToTheGuestWaits() async throws {
        let (relay, handle, guest, closes) = try rawRelay()
        let descriptor = handle.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        // Small frames: the socket buffers hold 8 KiB, and the relay must get whole frames to
        // reach its write to the guest.
        let chunk = try frame(.data([UInt8](repeating: 0x41, count: 2_000)), .toGuest)
        // Fill the client's socket twice, so the relay surely waits in a write to the guest. The
        // stream stays whole: a frame cut by a full socket goes on from where it stopped, so
        // only the close can end the shell.
        var stream: [UInt8] = []
        for _ in 0..<2_000 { stream += chunk }
        var offset = 0
        for _ in 0..<2 {
            while offset < stream.count {
                let count = stream.withUnsafeBytes {
                    Darwin.write(descriptor, $0.baseAddress! + offset, stream.count - offset)
                }
                guard count > 0 else { break }
                offset += count
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(offset > 0)
        #expect(offset < stream.count)
        #expect(!relay.hasEnded)
        try handle.close()
        // The guest is not read before the end is seen: reading it would let the relay's write
        // go on and reach the client's end of stream without the close watch.
        #expect(await eventually(timeout: 2) { closes.withLock { $0 } == 1 })
        #expect(relay.hasEnded)
        #expect(await guest.waitForEndOfStream(timeout: 2))
    }

    /// The guest's refusal sentence (one stderr frame, then close) reaches the client.
    @Test func aRefusalSentenceReachesTheClientBeforeTheEnd() async throws {
        let (_, client, guest, closes) = try pairRelay()
        let sentence = Array("Too many shell terminals.".utf8)
        guest.send(bytes: try frame(.stderr(sentence), .fromGuest))
        guest.shutDown()
        let out = try #require(await client.readFrame())
        #expect(try TerminalFrame.decode(frame: out, direction: .fromGuest) == .stderr(sentence))
        #expect(await client.waitForEndOfStream())
        #expect(await eventually { closes.withLock { $0 } == 1 })
    }

    /// The exit frame reaches the client when the guest closes right after it.
    @Test func theExitFrameReachesTheClientWhenTheGuestClosesAtOnce() async throws {
        let (_, client, guest, closes) = try pairRelay()
        guest.send(bytes: try frame(.exit(code: 3, signal: 0), .fromGuest))
        guest.shutDown()
        let out = try #require(await client.readFrame())
        #expect(
            try TerminalFrame.decode(frame: out, direction: .fromGuest) == .exit(code: 3, signal: 0)
        )
        #expect(await client.waitForEndOfStream())
        #expect(await eventually { closes.withLock { $0 } == 1 })
    }

    // MARK: Slots

    @Test func slotsAreCountedAndFreedOnce() throws {
        let changes = ShellBox<[Bool]>([])
        let closed = ShellBox(0)
        let slots = ShellSlots<Int>(
            limit: 2, closeItem: { _ in closed.withLock { $0 += 1 } },
            changed: { busy in changes.withLock { $0.append(busy) } })
        let a = try slots.take()
        let b = try slots.take()
        #expect(throws: AviaryError.self) { _ = try slots.take() }
        slots.giveBack(a)
        slots.giveBack(a)
        #expect(slots.count == 1)
        _ = try slots.take()
        #expect(slots.fill(b, with: 7))
        slots.closeAll()
        #expect(slots.count == 0)
        #expect(closed.withLock { $0 } == 1)
        #expect(throws: AviaryError.self) { _ = try slots.take() }
        #expect(changes.withLock { $0.first } == true)
        #expect(changes.withLock { $0.last } == false)
    }
}

/// A locked value that escaping closures can share.
final class ShellBox<Value: Sendable>: Sendable {
    private let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
    func withLock<R: Sendable>(_ body: (inout Value) -> R) -> R { value.withLock { body(&$0) } }
}
