import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryTelemetry

/// Records what the relay forwards to the guest.
final class LinkRecorder: TerminalGuestLink {
    private let frames = Mutex<[TerminalFrame]>([])
    private let failure = Mutex<AviaryError?>(nil)

    func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError) {
        if let error = failure.withLock({ $0 }) { throw error }
        frames.withLock { $0.append(frame) }
    }

    var sent: [TerminalFrame] { frames.withLock { $0 } }

    func failFrom(now error: AviaryError) { failure.withLock { $0 = error } }
}

/// Counts the relay's callbacks.
final class RelayEvents: Sendable {
    private struct State {
        var closed = 0
        var failures: [String] = []
        var exits: [[Int]] = []
    }

    private let state = Mutex(State())

    var handlers: TerminalRelayHandlers {
        TerminalRelayHandlers(
            clientClosed: { self.state.withLock { $0.closed += 1 } },
            failed: { reason in self.state.withLock { $0.failures.append(reason) } },
            exitDelivered: { code, signal in
                self.state.withLock { $0.exits.append([code, signal]) }
            }
        )
    }

    var closed: Int { state.withLock { $0.closed } }
    var failures: [String] { state.withLock { $0.failures } }
    var exits: [[Int]] { state.withLock { $0.exits } }
}

/// The relay over a socket pair standing in for the client.
@Suite(.ownThreads) struct TerminalRelayTests {
    private struct Rig {
        let relay: TerminalRelay
        let client: GuestEnd
        let link: LinkRecorder
        let events: RelayEvents
    }

    private func makeRig(bufferLimit: Int = TerminalRelay.defaultBufferLimit) -> Rig {
        var descriptors: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let link = LinkRecorder()
        let events = RelayEvents()
        let relay = TerminalRelay(
            clientDescriptor: descriptors[0], guest: link, handlers: events.handlers,
            bufferLimit: bufferLimit)
        relay.start()
        return Rig(
            relay: relay, client: GuestEnd(descriptor: descriptors[1], terminal: true),
            link: link, events: events)
    }

    @Test func theBufferIsFourMiB() {
        #expect(TerminalRelay.defaultBufferLimit == 4 * 1_048_576)
    }

    @Test func guestFramesReachTheClientInOrder() async throws {
        let rig = makeRig()
        defer { rig.relay.close() }
        let expected: [TerminalFrame] = (0..<40).map {
            $0 % 4 == 3 ? .stderr([UInt8($0)]) : .data([UInt8($0)])
        }
        for frame in expected { rig.relay.receive(frame) }
        var got: [TerminalFrame] = []
        for _ in expected {
            if let frame = await rig.client.readTerminal(.fromGuest) { got.append(frame) }
        }
        #expect(got == expected)
    }

    @Test func clientFramesReachTheGuestInOrder() async throws {
        let rig = makeRig()
        defer { rig.relay.close() }
        let sent: [TerminalFrame] = [
            .data(Array("echo hi\n".utf8)), .resize(rows: 50, columns: 132), .signal(.hup),
            .data([9]), .endOfInput,
        ]
        for frame in sent { try rig.client.send(terminal: frame, direction: .toGuest) }
        #expect(await eventually { rig.link.sent.count == sent.count })
        #expect(rig.link.sent == sent)
    }

    @Test func exitIsDeliveredBeforeTheSocketCloses() async throws {
        let rig = makeRig()
        rig.relay.receive(.data(Array("bye\n".utf8)))
        rig.relay.receive(.exit(code: 5, signal: 0))
        // Frames after the exit are never passed on.
        rig.relay.receive(.data([1]))
        #expect(await rig.client.readTerminal(.fromGuest) == .data(Array("bye\n".utf8)))
        #expect(await rig.client.readTerminal(.fromGuest) == .exit(code: 5, signal: 0))
        #expect(await rig.client.waitForEndOfStream())
        #expect(await eventually { rig.events.exits == [[5, 0]] })
        #expect(rig.events.closed == 0)
        #expect(rig.events.failures.isEmpty)
    }

    @Test func theClientsCloseBecomesACallback() async throws {
        let rig = makeRig()
        defer { rig.relay.close() }
        rig.client.shutDown()
        #expect(await eventually { rig.events.closed == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.events.closed == 1)
        #expect(rig.events.failures.isEmpty)
    }

    @Test func aSlowClientFailsTheRunAtTheBufferLimit() async throws {
        // The relay counts a batch until its write returns, so up to 9 frames in a write plus
        // 8 queued behind it (about 279 KiB) can be counted at once. The limit sits above that.
        let limit = 512 * 1024
        let rig = makeRig(bufferLimit: limit)
        // The client never reads. The relay takes frames without blocking until the buffer is
        // full, then reports the reason once and closes the client's socket.
        let chunk = [UInt8](repeating: 0x41, count: 16 * 1024)
        let started = ContinuousClock.now
        for _ in 0..<2_000 { rig.relay.receive(.data(chunk)) }
        #expect(ContinuousClock.now - started < .seconds(testWait))
        #expect(await eventually { rig.events.failures.count == 1 })
        #expect(rig.events.failures[0].contains("too slow"))
        #expect(rig.events.failures[0].contains("\(limit)"))
        #expect(rig.events.exits.isEmpty)
        #expect(await rig.client.waitForEndOfStream())
    }

    @Test func aClientThatKeepsUpIsNeverFailed() async throws {
        // The relay counts a batch until its write returns, so up to 9 frames in a write plus
        // 8 queued behind it (about 279 KiB) can be counted at once. The limit sits above that.
        let limit = 512 * 1024
        let rig = makeRig(bufferLimit: limit)
        defer { rig.relay.close() }
        let chunk = [UInt8](repeating: 0x42, count: 16 * 1024)
        // 8 MiB in all, far above the buffer, but the client reads as it goes and the guest
        // never runs more than 8 frames ahead of it.
        let total = 512
        let read = Mutex(0)
        let readerEnded = Mutex(false)
        let reader = Task.detached(executorPreference: OwnThreads.executor) { () -> Int in
            defer { readerEnded.withLock { $0 = true } }
            while read.withLock({ $0 }) < total, rig.client.blockingReadTerminal(.fromGuest) != nil
            {
                read.withLock { $0 += 1 }
            }
            return read.withLock { $0 }
        }
        // A reader that gave up early fails the test below; it must not leave this loop waiting.
        for index in 0..<total where !readerEnded.withLock({ $0 }) {
            while index - read.withLock({ $0 }) >= 8, !readerEnded.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(1))
            }
            rig.relay.receive(.data(chunk))
        }
        #expect(await reader.value == total)
        #expect(rig.events.failures == [])
    }

    // MARK: Negative tests: the client's frames are checked too

    @Test func aClientFrameInTheWrongDirectionFailsTheRelay() async throws {
        let rig = makeRig()
        let bytes =
            try TerminalFrame.exit(code: 0, signal: 0).frame(direction: .fromGuest).encoded()
        rig.client.send(bytes: bytes)
        #expect(await eventually { rig.events.failures.count == 1 })
        #expect(rig.link.sent.isEmpty)
        #expect(await rig.client.waitForEndOfStream())
        #expect(rig.events.closed == 0)
    }

    @Test func aClientFrameOfAnUnknownTypeFailsTheRelay() async throws {
        let rig = makeRig()
        rig.client.send(bytes: try Frame(type: 0x55, payload: [1]).encoded())
        #expect(await eventually { rig.events.failures.count == 1 })
        #expect(rig.link.sent.isEmpty)
    }

    @Test func anOversizedClientFrameFailsTheRelay() async throws {
        let rig = makeRig()
        let length = GuestLimits.terminalPayloadBytes + 1
        rig.client.send(bytes: [
            UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF),
            UInt8(length & 0xFF), TerminalFrameType.data,
        ])
        #expect(await eventually { rig.events.failures.count == 1 })
        #expect(rig.link.sent.isEmpty)
    }

    @Test func aGuestFrameInTheWrongDirectionNeverReachesTheClient() async throws {
        let rig = makeRig()
        rig.relay.receive(.resize(rows: 1, columns: 1))
        #expect(await eventually { rig.events.failures.count == 1 })
        #expect(await rig.client.waitForEndOfStream())
    }

    @Test func aFailingGuestLinkFailsTheRelay() async throws {
        let rig = makeRig()
        rig.link.failFrom(now: AviaryError(.invalidState, message: "gone"))
        try rig.client.send(terminal: .data([1]), direction: .toGuest)
        #expect(await eventually { rig.events.failures.count == 1 })
        #expect(rig.events.failures[0].contains("gone"))
    }

    @Test func failFromOutsideReportsTheReasonOnce() async throws {
        let rig = makeRig()
        rig.relay.fail("the guest channel was refused")
        rig.relay.fail("again")
        #expect(rig.events.failures == ["the guest channel was refused"])
        #expect(await rig.client.waitForEndOfStream())
    }
}

/// A guest link whose first send waits until the test lets it go.
final class GatedLink: TerminalGuestLink {
    private let frames = Mutex<[TerminalFrame]>([])
    private let entered = Mutex(false)
    private let gate: AsyncStream<Void>
    private let opener: AsyncStream<Void>.Continuation

    init() {
        (gate, opener) = AsyncStream.makeStream(of: Void.self)
    }

    func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError) {
        let first = entered.withLock { entered -> Bool in
            defer { entered = true }
            return !entered
        }
        if first {
            for await _ in gate { break }
        }
        frames.withLock { $0.append(frame) }
    }

    var waiting: Bool { entered.withLock { $0 } }
    var sent: [TerminalFrame] { frames.withLock { $0 } }
    func open() { opener.yield() }
}

/// The relay: cut and failed clients.
@Suite(.ownThreads) struct TerminalRelayReviewTests {
    // MARK: A finished leg forwards nothing more

    @Test func aFinishedLegForwardsNothingMoreFromItsRead() async throws {
        var descriptors: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let link = GatedLink()
        let relay = TerminalRelay(clientDescriptor: descriptors[0], guest: link)
        let client = GuestEnd(descriptor: descriptors[1], terminal: true)
        relay.start()
        // One write: the relay reads all four frames in one chunk.
        var bytes: [UInt8] = []
        let frames: [TerminalFrame] = [
            .data(Array("first".utf8)), .resize(rows: 9, columns: 9), .signal(.int),
            .data(Array("late".utf8)),
        ]
        for frame in frames { bytes += try frame.frame(direction: .toGuest).encoded() }
        #expect(client.send(bytes: bytes))
        #expect(await eventually { link.waiting })
        // The leg ends (as `legGone` or the run's end closes it) while its first frame is in
        // the guest's send.
        relay.close()
        link.open()
        try await Task.sleep(for: .milliseconds(200))
        #expect(link.sent == [.data(Array("first".utf8))])
    }

    // MARK: The exit frame never cuts a slow leg

    private final class Lag: Sendable {
        let lagged = Mutex<[String]>([])
        let exits = Mutex<[[Int]]>([])
        let failures = Mutex<[String]>([])
    }

    /// A relay in fan-out mode whose client has not read anything yet, with output waiting for
    /// it and `room` bytes left under the limit.
    private func slowLeg(room: Int) throws -> (TerminalRelay, GuestEnd, Lag) {
        var descriptors: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let lag = Lag()
        // Four frames of 64 KiB: far more than the socket pair holds, so the writer's batch is
        // still counted while the client does not read.
        let payload = [UInt8](repeating: 0x43, count: GuestLimits.terminalPayloadBytes)
        let frameSize = try TerminalFrame.data(payload).frame(direction: .fromGuest).encoded().count
        let queued = 4 * frameSize
        let relay = TerminalRelay(
            clientDescriptor: descriptors[0], guest: LinkRecorder(),
            handlers: TerminalRelayHandlers(
                failed: { reason in lag.failures.withLock { $0.append(reason) } },
                exitDelivered: { code, signal in lag.exits.withLock { $0.append([code, signal]) } },
                lagged: { reason in lag.lagged.withLock { $0.append(reason) } }),
            bufferLimit: queued + room)
        relay.start()
        for _ in 0..<4 { relay.receive(.data(payload)) }
        return (relay, GuestEnd(descriptor: descriptors[1], terminal: true), lag)
    }

    @Test func theExitFrameReachesALegJustUnderTheLimit() async throws {
        let (relay, client, lag) = try slowLeg(room: 1)
        defer { relay.close() }
        relay.receive(.exit(code: 7, signal: 0))
        #expect(lag.lagged.withLock { $0 }.isEmpty, "the exit frame cut the leg")
        // The client catches up and gets every frame, the exit last.
        for _ in 0..<4 { #expect(await client.readTerminal(.fromGuest) != nil) }
        #expect(await client.readTerminal(.fromGuest) == .exit(code: 7, signal: 0))
        #expect(await client.waitForEndOfStream())
        #expect(await eventually { lag.exits.withLock { $0 } == [[7, 0]] })
        #expect(lag.failures.withLock { $0 }.isEmpty)
    }

    @Test func aDataFrameStillCutsALegJustUnderTheLimit() async throws {
        let (relay, client, lag) = try slowLeg(room: 1)
        defer { relay.close() }
        relay.receive(.data([1, 2]))
        #expect(lag.lagged.withLock { $0 }.count == 1)
        // A later exit frame is not passed to a leg that was cut.
        relay.receive(.exit(code: 7, signal: 0))
        var frames: [TerminalFrame] = []
        while let frame = await client.readTerminal(.fromGuest, timeout: 3) { frames.append(frame) }
        #expect(!frames.contains(.exit(code: 7, signal: 0)))
        #expect(lag.exits.withLock { $0 }.isEmpty)
    }
}
