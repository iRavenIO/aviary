import AviaryKit
import Foundation
import Testing

@testable import AviaryTelemetry

/// Premium plan, phase E, 1.11: `sessionCleaned` is the answer of an image session, which runs
/// on a build VM. A run VM that sends it is refused and its control channel closes.
@Suite("Guest session answers") struct GuestSessionAnswerTests {
    static let cleaned = GuestControlMessage.sessionCleaned(
        SessionCleaned(foundFiles: ["/root/.npmrc"], privilegeFault: nil))

    private func send(_ answer: GuestControlMessage, kind: GuestVMKind) async throws
        -> (closed: Bool, refusal: String?, inbound: GuestControlMessage?)
    {
        let connector = TestConnector()
        let recorder = Recorder()
        let channels = GuestChannels(
            connector: connector, settings: Fixture.fastSettings(),
            clock: SuspendingTelemetryClock(), handlers: recorder.handlers, kind: kind)
        await channels.start()
        let guest = try #require(await connector.nextGuest(.control))
        try guest.send(.hello(Fixture.hello()))
        _ = try await channels.waitForHello()
        try guest.send(answer)
        if kind == .run {
            let closed = await guest.waitForEndOfStream()
            let refusal = await channels.status().refused[.control]
            await channels.close()
            return (closed, refusal, nil)
        }
        var iterator = channels.inbound.makeAsyncIterator()
        let first = await iterator.next()
        let refusal = await channels.status().refused[.control]
        await channels.close()
        return (false, refusal, first)
    }

    /// Security negative test: a run VM never sends `sessionCleaned`.
    @Test func aRunVMsSessionAnswerIsRefused() async throws {
        let outcome = try await send(Self.cleaned, kind: .run)
        #expect(outcome.closed)
        #expect(outcome.refusal?.contains("sessionCleaned from a run VM") == true)
    }

    /// A build VM (an image session) passes it on as an answer.
    @Test func aSessionVMsAnswerIsPassedOn() async throws {
        let outcome = try await send(Self.cleaned, kind: .build)
        #expect(outcome.refusal == nil)
        #expect(outcome.inbound == Self.cleaned)
    }
}
