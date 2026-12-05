import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryTelemetry

/// Collects the frames the channels pass to the terminal receiver.
final class FrameCollector: TerminalReceiver {
    private let frames = Mutex<[TerminalFrame]>([])

    func receive(_ frame: TerminalFrame) {
        frames.withLock { $0.append(frame) }
    }

    var received: [TerminalFrame] { frames.withLock { $0 } }
}

extension GuestEnd {
    /// The next terminal frame the host sent, read in the direction `direction`.
    func readTerminal(
        _ direction: TerminalDirection = .toGuest, timeout: Double = testWait
    ) async -> TerminalFrame? {
        await onOwnThread { self.blockingReadTerminal(direction, timeout: timeout) }
    }

    /// `readTerminal` for a caller that already runs on a thread of its own.
    func blockingReadTerminal(
        _ direction: TerminalDirection = .toGuest, timeout: Double = testWait
    ) -> TerminalFrame? {
        guard let frame = blockingReadFrame(timeout: timeout) else { return nil }
        return try? TerminalFrame.decode(frame: frame, direction: direction)
    }

    /// Sends one terminal frame, as the guest would.
    @discardableResult
    func send(terminal frame: TerminalFrame, direction: TerminalDirection = .fromGuest) throws
        -> Bool
    {
        send(bytes: try frame.frame(direction: direction).encoded())
    }
}

/// The terminal channel of a run VM against the fake guest (M2 task 10).
@Suite struct TerminalChannelTests {
    private func makeChannels(
        _ connector: TestConnector, _ recorder: Recorder, kind: GuestVMKind = .run
    ) async -> GuestChannels {
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(), handlers: recorder.handlers,
            kind: kind)
        await channels.start()
        return channels
    }

    private func terminalGuest(
        _ channels: GuestChannels, _ connector: TestConnector, collector: FrameCollector
    ) async throws -> GuestEnd {
        await channels.attachTerminal(collector)
        return try #require(await connector.nextGuest(.terminal))
    }

    @Test func portsOfRunAndBuildVMs() {
        #expect(GuestChannels.openedPorts.map(\.rawValue) == [1020, 1022])
        #expect(GuestChannels.runPorts.map(\.rawValue) == [1020, 1021, 1022])
    }

    @Test func aRunVMPassesOnAgentExitedAndStaysUsable() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }
        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        let payload = Array(#"{"code":3,"signal":0,"type":"agentExited"}"#.utf8)
        guest.send(bytes: try Frame(type: MessageFrameType.json, payload: payload).encoded())

        var iterator = channels.inbound.makeAsyncIterator()
        let message = await iterator.next()
        guard case .agentExited = message else {
            Issue.record("expected agentExited, got \(String(describing: message))")
            return
        }
        #expect(recorder.refusal(on: .control) == nil)
        #expect(await channels.status().connected.contains(.control))
    }

    @Test func aRefusedTerminalChannelTellsTheRelay() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let channels = await makeChannels(connector, Recorder())
        defer { Task { await channels.close() } }
        var descriptors: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        let failures = Mutex<[String]>([])
        let handlers = TerminalRelayHandlers(failed: { reason in
            failures.withLock { $0.append(reason) }
        })
        let relay = TerminalRelay(
            clientDescriptor: descriptors[0], guest: channels, handlers: handlers)
        relay.start()
        let client = GuestEnd(descriptor: descriptors[1], terminal: true)
        await channels.attachTerminal(relay)
        let guest = try #require(await connector.nextGuest(.terminal))
        // A frame type the guest may not send.
        guest.send(bytes: try TerminalFrame.endOfInput.frame(direction: .toGuest).encoded())

        #expect(await eventually { failures.withLock { $0.count } == 1 })
        #expect(await client.waitForEndOfStream())
    }

    @Test func aRunVMOpensThePort() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let channels = await makeChannels(connector, Recorder())
        defer { Task { await channels.close() } }
        #expect(await connector.nextGuest(.terminal) != nil)
        #expect(await eventually { await channels.status().connected.contains(.terminal) })
    }

    @Test func aBuildVMNeverOpensThePort() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let channels = await makeChannels(connector, Recorder(), kind: .build)
        defer { Task { await channels.close() } }
        #expect(await connector.nextGuest(.control) != nil)
        try await Task.sleep(for: .milliseconds(150))
        #expect(connector.attempts(.terminal) == 0)
        #expect(await !channels.status().connected.contains(.terminal))
        // And a build VM cannot send on it.
        await #expect(throws: AviaryError.self) {
            try await channels.sendTerminal(.data([1]))
        }
    }

    @Test func aFrameSentBeforeTheChannelOpensWaitsForIt() async throws {
        // The guest refuses port 1021 until it is configured; the client may type before that.
        let connector = TestConnector(listening: [.control, .events])
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(terminalOpenWait: .seconds(5)),
            handlers: Recorder().handlers, kind: .run)
        await channels.start()
        defer { Task { await channels.close() } }
        await channels.attachTerminal(FrameCollector())
        let sending = Task { try await channels.sendTerminal(.data([7, 8])) }
        try await Task.sleep(for: .milliseconds(100))
        connector.listen(.terminal)
        let guest = try #require(await connector.nextGuest(.terminal))
        try await sending.value
        #expect(await guest.readTerminal() == .data([7, 8]))
    }

    @Test func aFrameForAChannelThatNeverOpensFailsAfterTheWait() async throws {
        let connector = TestConnector(listening: [.control, .events])
        let channels = await makeChannels(connector, Recorder())
        defer { Task { await channels.close() } }
        let began = ContinuousClock.now
        await #expect(throws: AviaryError.self) {
            try await channels.sendTerminal(.data([1]))
        }
        #expect(ContinuousClock.now - began >= .milliseconds(200))
    }

    @Test func dataComesFromTheGuestInOrder() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let channels = await makeChannels(connector, Recorder())
        defer { Task { await channels.close() } }
        let collector = FrameCollector()
        let guest = try await terminalGuest(channels, connector, collector: collector)

        var expected: [TerminalFrame] = []
        for index in 0..<50 {
            let frame: TerminalFrame =
                index % 5 == 4 ? .stderr([UInt8(index)]) : .data([UInt8(index)])
            expected.append(frame)
            try guest.send(terminal: frame)
        }
        #expect(await eventually { collector.received.count == 50 })
        #expect(collector.received == expected)
    }

    @Test func framesReachTheGuestInOrder() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let channels = await makeChannels(connector, Recorder())
        defer { Task { await channels.close() } }
        let collector = FrameCollector()
        let guest = try await terminalGuest(channels, connector, collector: collector)
        #expect(await eventually { await channels.status().connected.contains(.terminal) })

        let sent: [TerminalFrame] = [
            .data(Array("ls\n".utf8)), .resize(rows: 40, columns: 120), .signal(.int),
            .data([0x00, 0xFF]), .signal(.term), .endOfInput,
        ]
        for frame in sent { try await channels.sendTerminal(frame) }
        var got: [TerminalFrame] = []
        for _ in sent { if let frame = await guest.readTerminal() { got.append(frame) } }
        #expect(got == sent)
    }

    @Test func aFrameToTheGuestInTheWrongDirectionIsNotSent() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let channels = await makeChannels(connector, Recorder())
        defer { Task { await channels.close() } }
        let guest = try await terminalGuest(channels, connector, collector: FrameCollector())
        #expect(await eventually { await channels.status().connected.contains(.terminal) })
        await #expect(throws: AviaryError.self) {
            try await channels.sendTerminal(.exit(code: 0, signal: 0))
        }
        #expect(await guest.staysOpen(for: 0.1))
    }

    // MARK: Negative tests: the guest's bytes are untrusted

    /// The guest's bytes end the channel with a refusal and reach nobody.
    private func expectRefused(_ bytes: [UInt8], mentions: String) async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }
        let collector = FrameCollector()
        let guest = try await terminalGuest(channels, connector, collector: collector)

        // A good frame first, so the refusal comes in the middle of a live stream.
        try guest.send(terminal: .data([7]))
        guest.send(bytes: bytes)
        try guest.send(terminal: .data([8]))

        #expect(await eventually { recorder.refusal(on: .terminal) != nil })
        let message = try #require(recorder.refusal(on: .terminal))
        #expect(message.contains(mentions), "message: \(message)")
        #expect(await guest.waitForEndOfStream())
        #expect(collector.received == [.data([7])])
        let status = await channels.status()
        #expect(status.refused[.terminal] != nil)
        // The channel is not opened again on this boot.
        try await Task.sleep(for: .milliseconds(100))
        #expect(connector.connections(.terminal) == 1)
    }

    @Test func aFrameInTheWrongDirectionFromTheGuestEndsTheChannel() async throws {
        // resize, signal and end of input travel to the guest only.
        try await expectRefused(
            Frame(type: 0x02, payload: [0, 24, 0, 80]).encoded(), mentions: "resize")
    }

    @Test func aSignalFrameFromTheGuestEndsTheChannel() async throws {
        try await expectRefused(Frame(type: 0x03, payload: [15]).encoded(), mentions: "signal")
    }

    @Test func anEndOfInputFrameFromTheGuestEndsTheChannel() async throws {
        try await expectRefused(Frame(type: 0x05, payload: []).encoded(), mentions: "end of input")
    }

    @Test func aFrameOfAnUnknownTypeEndsTheChannel() async throws {
        try await expectRefused(Frame(type: 0x7F, payload: [1, 2]).encoded(), mentions: "0x7f")
    }

    @Test func aFrameOverTheSizeLimitEndsTheChannel() async throws {
        // Only the header: the host refuses on the length, before it reads any payload.
        let length = GuestLimits.terminalPayloadBytes + 1
        let header: [UInt8] = [
            UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF),
            UInt8(length & 0xFF), TerminalFrameType.data,
        ]
        try await expectRefused(header, mentions: "\(length)")
    }

    @Test func anExitFrameWithABadLengthEndsTheChannel() async throws {
        try await expectRefused(
            Frame(type: 0x04, payload: [0, 0, 0, 1]).encoded(), mentions: "exit")
    }

    @Test func aFrameWithNoTerminalAttachedEndsTheChannel() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }
        let guest = try #require(await connector.nextGuest(.terminal))
        try guest.send(terminal: .data([1]))
        #expect(await eventually { recorder.refusal(on: .terminal) != nil })
    }

    // MARK: Exit and the rate limit

    @Test func exitIsPassedOnAndTheChannelIsNotOpenedAgain() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }
        let collector = FrameCollector()
        let guest = try await terminalGuest(channels, connector, collector: collector)
        try guest.send(terminal: .data([1]))
        try guest.send(terminal: .exit(code: 3, signal: 0))
        #expect(await eventually { collector.received.count == 2 })
        #expect(collector.received.last == .exit(code: 3, signal: 0))
        #expect(await guest.waitForEndOfStream())
        try await Task.sleep(for: .milliseconds(100))
        #expect(connector.connections(.terminal) == 1)
        #expect(recorder.refusal(on: .terminal) == nil)
    }

    @Test func theRateLimitSlowsTheTerminalChannel() async throws {
        let connector = TestConnector(listening: [.control, .events, .terminal])
        let recorder = Recorder()
        let limit = RateLimit(
            messagesPerSecond: 1, messageBurst: 3, bytesPerSecond: 1_000_000, byteBurst: 1)
        let clock = ManualClock()
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(rateLimit: limit), clock: clock,
            handlers: recorder.handlers, kind: .run)
        await channels.start()
        defer { Task { await channels.close() } }
        let collector = FrameCollector()
        let guest = try await terminalGuest(channels, connector, collector: collector)
        for index in 0..<6 { try guest.send(terminal: .data([UInt8(index)])) }

        // Three frames fit the burst; the fourth waits for the clock, which stands still.
        #expect(await eventually { recorder.contains(.rateLimited(.terminal)) })
        try await Task.sleep(for: .milliseconds(100))
        #expect(collector.received.count <= 4)
        clock.advance(by: .seconds(10))
        #expect(await eventually { collector.received.count == 6 })
        #expect(collector.received.map { $0 } == (0..<6).map { .data([UInt8($0)]) })
    }
}
