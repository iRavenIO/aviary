import AviaryKit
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

/// The relay over a socket pair standing in for the client (M2 task 10).
@Suite struct TerminalRelayTests {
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
            if let frame = rig.client.readTerminal(.fromGuest) { got.append(frame) }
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
        #expect(rig.client.readTerminal(.fromGuest) == .data(Array("bye\n".utf8)))
        #expect(rig.client.readTerminal(.fromGuest) == .exit(code: 5, signal: 0))
        #expect(rig.client.waitForEndOfStream())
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
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(await eventually { rig.events.failures.count == 1 })
        #expect(rig.events.failures[0].contains("too slow"))
        #expect(rig.events.failures[0].contains("\(limit)"))
        #expect(rig.events.exits.isEmpty)
        #expect(rig.client.waitForEndOfStream())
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
        let reader = Task.detached { () -> Int in
            defer { readerEnded.withLock { $0 = true } }
            while read.withLock({ $0 }) < total, rig.client.readTerminal(.fromGuest) != nil {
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
        #expect(rig.client.waitForEndOfStream())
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
        #expect(rig.client.waitForEndOfStream())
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
        #expect(rig.client.waitForEndOfStream())
    }
}
