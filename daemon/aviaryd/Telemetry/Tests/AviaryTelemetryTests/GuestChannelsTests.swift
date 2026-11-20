import AviaryKit
import Foundation
import Testing

@testable import AviaryTelemetry

/// The guest channels against a fake guest over socket pairs (task 13).
@Suite struct GuestChannelsTests {
    private func makeChannels(
        _ connector: TestConnector, _ recorder: Recorder,
        settings: GuestChannelSettings = Fixture.fastSettings(),
        clock: any TelemetryClock = SuspendingTelemetryClock()
    ) async -> GuestChannels {
        let channels = GuestChannels(
            connector: connector, settings: settings, clock: clock,
            handlers: recorder.handlers)
        await channels.start()
        return channels
    }

    // MARK: Defaults

    @Test func defaultsFollowTheSpecification() {
        let settings = GuestChannelSettings()
        #expect(settings.helloWait == .seconds(60))
        #expect(settings.ackEvery == 64)
        #expect(settings.ackInterval == .milliseconds(100))
        #expect(settings.protocolCurrent == GuestProtocol.current)
        #expect(settings.rateLimit == .perVM)
        #expect(HeartbeatMonitor.interval == .seconds(2))
        #expect(GuestChannels.openedPorts.map(\.rawValue) == [1020, 1022])
        #expect(GuestChannels.noResponseMessage == "No response from the VM.")
    }

    // MARK: Hello and the protocol number

    @Test func helloIsAccepted() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        let hello = try await channels.waitForHello()

        #expect(hello == Fixture.hello())
        let status = await channels.status()
        #expect(status.ready)
        #expect(status.response == .responding)
        #expect(status.hello == Fixture.hello())
        #expect(recorder.contains(.connected(.control)))
        #expect(recorder.contains(.hello(Fixture.hello())))
    }

    @Test func thePreviousProtocolIsAccepted() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(
            connector, recorder, settings: Fixture.fastSettings(protocolCurrent: 3))
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello(protocolNumber: 2)))
        let hello = try await channels.waitForHello()
        #expect(hello.protocolNumber == 2)
        #expect(await channels.status().ready)
    }

    @Test func anOlderProtocolIsRefusedWithTheRebuildMessage() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(
            connector, recorder, settings: Fixture.fastSettings(protocolCurrent: 3))
        defer { Task { await channels.close() } }

        let control = try #require(await connector.nextGuest(.control))
        let events = try #require(await connector.nextGuest(.events))
        try control.send(.hello(Fixture.hello(protocolNumber: 1)))

        await #expect(throws: AviaryError(.invalidState, message: GuestProtocol.olderGuestMessage))
        {
            try await channels.waitForHello()
        }
        #expect(control.waitForEndOfStream())
        #expect(events.waitForEndOfStream())
        #expect(recorder.contains(.incompatibleGuest(GuestProtocol.olderGuestMessage)))
        let status = await channels.status()
        #expect(status.incompatibleGuest == GuestProtocol.olderGuestMessage)
        #expect(!status.ready)

        // The guest waits for an image rebuild: the host does not connect again.
        try await Task.sleep(for: .milliseconds(100))
        #expect(connector.attempts(.control) == 1)
        #expect(connector.attempts(.events) == 1)
    }

    @Test func aNewerProtocolIsRefused() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello(protocolNumber: GuestProtocol.current + 1)))
        await #expect(throws: AviaryError(.invalidState, message: GuestProtocol.newerGuestMessage))
        {
            try await channels.waitForHello()
        }
        #expect(guest.waitForEndOfStream())
    }

    // MARK: Refusals

    @Test func anOversizeFrameClosesTheChannelAndIsRecorded() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()

        // Only the header: the host must refuse the length before it reads any payload.
        let length = UInt32(Frame.maxPayloadLength + 1)
        guest.send(bytes: [
            UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF),
            UInt8(length & 0xFF), MessageFrameType.json,
        ])

        #expect(guest.waitForEndOfStream())
        #expect(await eventually { recorder.refusal(on: .control) != nil })
        #expect(recorder.refusal(on: .control)?.contains("\(Frame.maxPayloadLength + 1)") == true)
        let status = await channels.status()
        #expect(status.refused[.control] != nil)
        #expect(!status.ready)
        // The other channel stays open, and the refused one is not opened again.
        #expect(status.connected.contains(.events))
        try await Task.sleep(for: .milliseconds(100))
        #expect(connector.attempts(.control) == 1)
        await #expect(throws: AviaryError.self) {
            try await channels.send(.collectManifest)
        }
    }

    @Test func anUnknownFrameTypeClosesTheChannelAndIsRecorded() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.events))
        guest.send(bytes: [0, 0, 0, 2, 0x07, 0x7B, 0x7D])

        #expect(guest.waitForEndOfStream())
        #expect(await eventually { recorder.refusal(on: .events) != nil })
        #expect(recorder.refusal(on: .events)?.contains("unknown frame type 0x7") == true)
        #expect(await channels.status().refused[.events] != nil)
    }

    @Test func anUnknownMessageTypeClosesTheChannelAndIsRecorded() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        // A run-VM message of spec 14.3, which is M2 and unknown in M1.
        let payload = Array(#"{"code":0,"signal":0,"type":"agentExited"}"#.utf8)
        guest.send(bytes: try Frame(type: MessageFrameType.json, payload: payload).encoded())

        #expect(guest.waitForEndOfStream())
        #expect(await eventually { recorder.refusal(on: .control) != nil })
        #expect(recorder.refusal(on: .control)?.contains("agentExited") == true)
    }

    @Test func aMessageBeforeHelloIsRefused() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.ready)
        #expect(guest.waitForEndOfStream())
        await #expect(throws: AviaryError.self) {
            try await channels.waitForHello()
        }
        #expect(recorder.refusal(on: .control)?.contains("before hello") == true)
    }

    @Test func aSecondHelloIsRefused() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        try guest.send(.hello(Fixture.hello()))
        #expect(guest.waitForEndOfStream())
        #expect(await eventually { recorder.refusal(on: .control) != nil })
    }

    // MARK: Connecting

    @Test func theHostRetriesUntilTheGuestListens() async throws {
        let connector = TestConnector(listening: [])
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        #expect(await eventually { connector.attempts(.control) >= 3 })
        #expect(connector.connections(.control) == 0)
        connector.listen(.control)
        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        #expect(try await channels.waitForHello() == Fixture.hello())
    }

    @Test func oneConnectionPerChannelAndAReconnectOnlyAfterTheOldOneClosed() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let first = try #require(await connector.nextGuest(.control))
        try first.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        // While the connection is open, no second one is opened.
        try await Task.sleep(for: .milliseconds(100))
        #expect(connector.attempts(.control) == 1)

        // The guest agent restarts: the host connects again and waits for a new hello.
        first.shutDown()
        let second = try #require(await connector.nextGuest(.control))
        #expect(connector.connections(.control) == 2)
        #expect(!connector.overlapped)
        #expect(await eventually { await !channels.status().ready })
        try second.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        #expect(await channels.status().ready)
        #expect(recorder.contains(.disconnected(.control)))
    }

    @Test func closeEndsEveryChannelAndConnectsNoMore() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)

        let control = try #require(await connector.nextGuest(.control))
        let events = try #require(await connector.nextGuest(.events))
        let waiter = Task { try await channels.waitForHello() }
        await channels.close()

        #expect(control.waitForEndOfStream())
        #expect(events.waitForEndOfStream())
        await #expect(throws: AviaryError.self) { try await waiter.value }
        try await Task.sleep(for: .milliseconds(100))
        #expect(connector.attempts(.control) == 1)
    }

    @Test func aCancelledWaitForHelloThrows() async throws {
        let connector = TestConnector()
        let channels = await makeChannels(connector, Recorder())
        defer { Task { await channels.close() } }

        let waiter = Task { try await channels.waitForHello() }
        try await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        await #expect(throws: AviaryError.self) { try await waiter.value }
    }

    // MARK: Control messages

    @Test func sendNeedsHelloAndThenReachesTheGuest() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        let message = HostControlMessage.configureBuild(
            ConfigureBuild(buildId: "build_01", caCertificate: "", environment: ["A": "1"]))
        await #expect(throws: AviaryError.self) { try await channels.send(message) }

        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        try await channels.send(message)
        let frame = try #require(guest.readFrame())
        #expect(frame == (try message.frame()))
        #expect(try HostControlMessage.decode(frame: frame) == message)
    }

    @Test func guestMessagesReachTheInboundStreamAndHeartbeatsDoNot() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        try guest.send(.heartbeat(GuestHeartbeat(sequence: 1, time: 1)))
        let result = StepResult(index: 0, exitCode: 1, durationMs: 12)
        try guest.send(.stepResult(result))

        var iterator = channels.inbound.makeAsyncIterator()
        #expect(await iterator.next() == .stepResult(result))
        #expect(await channels.heartbeatAge() != nil)
    }

    // MARK: No response

    @Test func noHelloReportsNoResponseAndStopsNothing() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let started = ContinuousClock.now
        let channels = await makeChannels(
            connector, recorder, settings: Fixture.fastSettings(helloWait: .milliseconds(300)))
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        #expect(await eventually { recorder.contains(.noResponse(.noHello)) })
        let reportedAt = try #require(recorder.noResponseAt)
        #expect(started.duration(to: reportedAt) >= .milliseconds(300))
        #expect(await channels.status().response == .noResponse(.noHello))

        // Nothing was closed: the guest's connection is still open, and a late hello is taken.
        #expect(guest.staysOpen(for: 0.1))
        #expect(!recorder.records.contains(.disconnected(.control)))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        #expect(await eventually { recorder.contains(.responding) })
        #expect(await channels.status().response == .responding)
    }

    @Test func aSilentHeartbeatReportsNoResponseAndStopsNothing() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(
            connector, recorder,
            settings: Fixture.fastSettings(heartbeatSilence: .milliseconds(300)))
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        let helloAt = ContinuousClock.now

        #expect(await eventually { recorder.contains(.noResponse(.heartbeatSilent)) })
        let reportedAt = try #require(recorder.noResponseAt)
        #expect(helloAt.duration(to: reportedAt) >= .milliseconds(200))
        #expect(guest.staysOpen(for: 0.05))

        try guest.send(.heartbeat(GuestHeartbeat(sequence: 1, time: 2)))
        #expect(await eventually { recorder.contains(.responding) })
        #expect(await channels.status().response == .responding)
        #expect(await channels.status().ready)
    }

    // MARK: Events

    @Test func seventyEventsAreAcknowledgedAsSpecified() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let clock = ManualClock()
        let channels = await makeChannels(connector, recorder, clock: clock)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.events))
        try guest.send((1...70).map { Fixture.output($0) })

        // After 64 messages at once.
        #expect(guest.readAcknowledgement() == EventAcknowledgement(sequence: 64))
        #expect(await eventually { await channels.status().lastEventSequence == 70 })
        // The other six wait for the 100 ms, which have not passed on the host's clock.
        #expect(guest.readFrame(timeout: 0.2) == nil)
        clock.advance(by: .milliseconds(99))
        #expect(guest.readFrame(timeout: 0.1) == nil)
        clock.advance(by: .milliseconds(1))
        #expect(guest.readAcknowledgement() == EventAcknowledgement(sequence: 70))

        #expect(
            recorder.outputs
                == (1...70).map { sequence in
                    StepOutput(index: 0, stream: .stdout, data: Array("line \(sequence)\n".utf8))
                })
    }

    @Test func aResendAfterAReconnectIsDeduplicated() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let first = try #require(await connector.nextGuest(.events))
        try first.send((1...5).map { Fixture.output($0) })
        #expect(await eventually { await channels.status().lastEventSequence == 5 })
        first.shutDown()

        // The guest had no acknowledgement for 3 to 5 and sends them again, then new ones.
        let second = try #require(await connector.nextGuest(.events))
        try second.send((3...8).map { Fixture.output($0) })
        #expect(await eventually { await channels.status().lastEventSequence == 8 })
        // A timed acknowledgement may come between the frames; the last one confirms 8.
        var acknowledged = 0
        while acknowledged < 8, let acknowledgement = second.readAcknowledgement() {
            acknowledged = acknowledgement.sequence
        }
        #expect(acknowledged == 8)

        #expect(
            recorder.outputs.map { String(decoding: $0.data, as: UTF8.self) }
                == (1...8).map { "line \($0)\n" })
        #expect(recorder.gaps.isEmpty)
        #expect(!connector.overlapped)
    }

    @Test func aGapCallsTheGapHook() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.events))
        try guest.send([1, 2, 5].map { Fixture.output($0) })
        #expect(await eventually { await channels.status().lastEventSequence == 5 })
        #expect(recorder.gaps == [3...4])
        #expect(recorder.contains(.eventGap(3...4)))
        #expect(recorder.outputs.count == 3)
    }

    // MARK: Rate limit

    @Test func aFloodIsLimited() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let limit = RateLimit(
            messagesPerSecond: 100, messageBurst: 5, bytesPerSecond: 1e9, byteBurst: 1e9)
        let channels = await makeChannels(
            connector, recorder, settings: Fixture.fastSettings(rateLimit: limit))
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.events))
        let started = ContinuousClock.now
        try guest.send((1...30).map { Fixture.output($0) })
        #expect(await eventually { await channels.status().lastEventSequence == 30 })
        let elapsed = started.duration(to: .now)

        // 25 frames over the burst at 100 a second: at least 250 ms, nothing lost.
        #expect(elapsed >= .milliseconds(240))
        #expect(recorder.outputs.count == 30)
        #expect(recorder.records.filter { $0 == .rateLimited(.events) }.count == 1)
        #expect(await channels.status().refused.isEmpty)
    }
}

/// The socket connection itself.
@Suite struct FileDescriptorConnectionTests {
    @Test func bytesTravelBothWays() async throws {
        let (host, guest) = makeSocketPair()
        defer { host.close() }
        try await host.write([1, 2, 3])
        #expect(guest.readFrame(timeout: 0.05) == nil)  // three bytes are not a frame
        guest.send(bytes: [9, 8])
        #expect(try await host.read(maxLength: 10) == [9, 8])
    }

    @Test func closeEndsABlockedRead() async throws {
        let (host, guest) = makeSocketPair()
        let reader = Task { try await host.read(maxLength: 10) }
        try await Task.sleep(for: .milliseconds(20))
        host.close()
        #expect(try await reader.value == [])
        #expect(guest.waitForEndOfStream())
        #expect(try await host.read(maxLength: 10) == [])
    }

    @Test func aWriteToAGoneGuestFailsWithoutASignal() async throws {
        let host: FileDescriptorConnection
        do {
            // The guest's end is closed when `pair` goes out of scope.
            let pair = makeSocketPair()
            host = pair.host
        }
        defer { host.close() }
        await #expect(throws: AviaryError.self) {
            for _ in 0..<64 { try await host.write([UInt8](repeating: 0, count: 65_536)) }
        }
    }

    @Test func theEndOfStreamReadsEmpty() async throws {
        let (host, guest) = makeSocketPair()
        defer { host.close() }
        guest.shutDown()
        #expect(try await host.read(maxLength: 10) == [])
    }
}
