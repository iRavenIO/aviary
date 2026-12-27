import AviaryKit
import Foundation
import Testing

@testable import AviaryVM

/// of the local log: while the log is failed, a new run VM of a fail-closed
/// project is refused; a VM of a fail-open project is exempt from the first moment.
@Suite(.timeLimit(.minutes(1))) struct LogHoldTests {
    @Test func aRunStartedWhileTheLogIsFailedIsRefusedUntilTheResume() async throws {
        let h = try Harness()
        _ = await h.manager.pauseAll(reason: .log, message: "the log failed")
        do {
            _ = try await h.manager.start(h.request())
            Issue.record("a run VM started while the log was failed")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("the log failed"))
        }
        #expect(h.factory.drivers.isEmpty)
        // A build is not a run; it is not held.
        // The log's resume lifts the hold.
        _ = await h.manager.resumeAll(reason: .log)
        let vm = try await h.manager.start(h.request())
        try await h.manager.stop(vm.id)
        await h.remove()
    }

    @Test func aFailOpenVMIsExemptFromTheFirstMoment() async throws {
        let h = try Harness()
        _ = await h.manager.pauseAll(reason: .log, message: "the log failed")
        var request = h.request()
        request.logExempt = true
        let exempt = try await h.manager.start(request)
        #expect(await h.manager.pauseReasons(of: exempt.id).isEmpty)
        // A later failure does not pause it either, and a fail-closed VM beside it is paused.
        _ = await h.manager.resumeAll(reason: .log)
        let closed = try await h.manager.start(h.request())
        _ = await h.manager.pauseAll(reason: .log, message: "the log failed again")
        #expect(await h.manager.pauseReasons(of: exempt.id).isEmpty)
        #expect(await h.manager.pauseReasons(of: closed.id) == [.log])
        _ = await h.manager.resumeAll(reason: .log)
        try await h.manager.stop(exempt.id)
        try await h.manager.stop(closed.id)
        await h.remove()
    }
}
