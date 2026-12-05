import AviaryKit
import Foundation
import Testing

@testable import AviaryTelemetry

/// Rulings S6, S9 of the context plan: the channels pass a run VM's context answers on, in
/// the answer numbering, and refuse them from a build VM.
@Suite("Guest context answers") struct GuestContextAnswerTests {
    private func makeChannels(
        _ connector: TestConnector, _ recorder: Recorder, kind: GuestVMKind
    ) async -> GuestChannels {
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(),
            clock: SuspendingTelemetryClock(), handlers: recorder.handlers, kind: kind)
        await channels.start()
        return channels
    }

    static let listed = GuestControlMessage.contextListed(
        ContextListed(request: 1, status: .ok, files: [ContextListedFile(name: "a.md", size: 3)]))
    static let data = GuestControlMessage.contextData(
        ContextData(request: 2, status: .ok, size: 3, data: Array("abc".utf8), truncated: false))

    /// Security negative test: a build VM has no context entries, so an answer is refused and
    /// the channel closes.
    @Test(arguments: [listed, data])
    func aBuildVMsContextAnswerIsRefused(_ answer: GuestControlMessage) async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder, kind: .build)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        try guest.send(answer)

        #expect(await guest.waitForEndOfStream())
        #expect(await eventually { recorder.refusal(on: .control) != nil })
        #expect(recorder.refusal(on: .control)?.contains("from a build VM") == true)
    }

    /// Today's outcome, pinned so a change is seen (stage 3 review, item 14): a context answer
    /// from a run VM that the decode refuses closes the control channel; it is not dropped
    /// alone. The payload is built by hand, as the writer would refuse it.
    @Test func aRefusedContextAnswerClosesTheControlChannel() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder, kind: .run)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        let json =
            #"{"files":[{"name":"../a","size":1}],"request":1,"status":"ok","#
            + #""type":"contextListed"}"#
        guest.send(
            bytes: try Frame(type: MessageFrameType.json, payload: Array(json.utf8)).encoded())

        #expect(await guest.waitForEndOfStream())
        #expect(await eventually { recorder.refusal(on: .control) != nil })
    }

    @Test func aRunVMsContextAnswersReachTheReaderInOrder() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder, kind: .run)
        defer { Task { await channels.close() } }

        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        try guest.send(Self.listed)
        try guest.send(Self.data)
        try guest.send(.ready)

        var seen: [GuestControlMessage] = []
        for await message in channels.inbound {
            seen.append(message)
            if seen.count == 3 { break }
        }
        #expect(seen == [Self.listed, Self.data, .ready])
        #expect(recorder.refusal(on: .control) == nil)
    }

    /// Security negative test: an answer the host already passed on is dropped when a new
    /// connection sends it again, so a context answer cannot be counted twice.
    @Test func aContextAnswerSentAgainAfterAReconnectIsDropped() async throws {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = await makeChannels(connector, recorder, kind: .run)
        defer { Task { await channels.close() } }

        let inbound = Inbound(channels)

        let first = try #require(await connector.nextGuest(.control))
        try first.send(.hello(Fixture.hello(nextAnswer: 1)))
        try first.send(Self.listed)
        #expect(await inbound.next() == Self.listed)
        first.shutDown()

        let second = try #require(await connector.nextGuest(.control))
        try second.send(.hello(Fixture.hello(nextAnswer: 1)))
        try second.send(Self.listed)
        try second.send(Self.data)
        #expect(await inbound.next() == Self.data)
        #expect(recorder.notices.isEmpty)
    }
}
