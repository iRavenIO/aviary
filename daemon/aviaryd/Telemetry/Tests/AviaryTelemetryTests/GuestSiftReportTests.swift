import AviaryKit
import Foundation
import Testing

@testable import AviaryTelemetry

/// `siftReport` is not numbered, like a heartbeat, so reports
/// never shift the answer numbers and never push a kept answer out.
@Suite("Guest Sift report") struct GuestSiftReportTests {
    private static let report = GuestControlMessage.siftReport(
        GuestSiftReport(rule: "ls", calls: 1, bytesIn: 10, bytesOut: 1, linesLeftOut: 0))

    private func channels(
        _ connector: TestConnector, _ recorder: Recorder, kind: GuestVMKind = .run
    )
        -> GuestChannels
    {
        GuestChannels(
            connector: connector, settings: Fixture.fastSettings(),
            clock: SuspendingTelemetryClock(), handlers: recorder.handlers, kind: kind)
    }

    @Test func reportsTakeNoAnswerNumber() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = channels(connector, recorder)
        await channels.start()
        var inbound = channels.inbound.makeAsyncIterator()
        let first = try #require(await connector.nextGuest(.control))
        try first.send(.hello(Fixture.hello(nextAnswer: 1)))
        try first.send(.ready)
        for _ in 0..<3 { try first.send(Self.report) }
        #expect(await inbound.next() == .ready)
        for _ in 0..<3 { #expect(await inbound.next() == Self.report) }
        first.shutDown()
        // The guest's next answer is 2: the reports took no number.
        let second = try #require(await connector.nextGuest(.control))
        try second.send(.hello(Fixture.hello(nextAnswer: 2)))
        try second.send(.status(GuestStatus(state: "cleaned")))
        #expect(await inbound.next() == .status(GuestStatus(state: "cleaned")))
        #expect(recorder.notices.isEmpty)
        await channels.close()
    }

    /// A flood of reports while nobody reads leaves room for the answers behind it.
    @Test func reportsLeaveRoomForAnswers() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        var settings = Fixture.fastSettings()
        settings.inboundLimit = 8
        let channels = GuestChannels(
            connector: connector, settings: settings, clock: SuspendingTelemetryClock(),
            handlers: recorder.handlers, kind: .run)
        await channels.start()
        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello(nextAnswer: 1)))
        for _ in 0..<60 { try guest.send(Self.report) }
        for name in ["one", "two", "three"] { try guest.send(.status(GuestStatus(state: name))) }
        var inbound = channels.inbound.makeAsyncIterator()
        var states: [String] = []
        while states.count < 3, let message = await inbound.next() {
            if case .status(let status) = message { states.append(status.state) }
        }
        #expect(states == ["one", "two", "three"])
        #expect(await channels.status().refused[.control] == nil)
        await channels.close()
    }

    @Test func aReportIsLetThroughNowAndThenToLearnOfRoom() {
        var room = SiftReportRoom()
        let first = room.lets()
        #expect(first)
        room.saw(.enqueued(remaining: 4), limit: 8)
        let passed = (0..<SiftReportRoom.probeEvery).filter { _ in room.lets() }
        #expect(passed.count == 1)
        room.saw(.enqueued(remaining: 7), limit: 8)
        let after = [room.lets(), room.lets()]
        #expect(after == [true, true])
    }

    /// Security negative tests: an older guest and a build VM cannot send a report.
    @Test(arguments: [(14, GuestVMKind.run), (15, GuestVMKind.build)])
    func refusedFromAnOlderGuestOrABuildVM(_ number: Int, _ kind: GuestVMKind) async throws {
        let connector = TestConnector()
        let channels = channels(connector, Recorder(), kind: kind)
        await channels.start()
        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello(protocolNumber: number)))
        _ = try await channels.waitForHello()
        try guest.send(Self.report)
        _ = await guest.waitForEndOfStream()
        #expect(await channels.status().refused[.control]?.contains("siftReport") == true)
        await channels.close()
    }
}
