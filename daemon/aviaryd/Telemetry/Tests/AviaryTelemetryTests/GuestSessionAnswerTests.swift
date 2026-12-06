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

    @Test func anImageSessionVMsAnswerIsPassedOn() async throws {
        let outcome = try await send(Self.cleaned, kind: .session)
        #expect(outcome.refusal == nil)
        #expect(outcome.inbound == Self.cleaned)
    }

    private func shellRefusal(kind: GuestVMKind) async -> String? {
        let channels = GuestChannels(
            connector: TestConnector(), settings: Fixture.fastSettings(),
            clock: SuspendingTelemetryClock(), handlers: Recorder().handlers, kind: kind)
        defer { Task { await channels.close() } }
        do {
            // A size outside the limits: a kind that may open shells fails on the size, after
            // the kind check, and nothing is connected.
            _ = try await channels.openShell(rows: 0, columns: 0)
            return nil
        } catch {
            return error.message
        }
    }

    /// Security negative test: a golden or base build VM opens no shell; an image session VM
    /// and a run VM pass the kind check.
    @Test func onlyRunAndSessionVMsOpenShells() async {
        #expect(await shellRefusal(kind: .build) == "A build VM has no shell terminals.")
        #expect(await shellRefusal(kind: .session) == ShellLimits.sizeMessage)
        #expect(await shellRefusal(kind: .run) == ShellLimits.sizeMessage)
    }
}
