import Foundation
import Testing

@testable import AviaryAppCore

/// The two waits of C64 (the Review window's close and the main window's notice) go through an
/// injected sleeper, so no test waits on the clock.
@MainActor
@Suite("AppliedNotices")
struct AppliedNoticesTests {
    private let notice = AppliedNotice(runId: "r1", project: "notes", count: 2, applyId: "ap1")
    private let newer = AppliedNotice(runId: "r2", project: nil, count: 1, applyId: "ap2")

    @Test func theNoticeIsClearedAfterThirtySeconds() async {
        let sleeper = RecordingSleeper()
        let notices = AppliedNotices(sleep: sleeper.sleep)
        notices.show(notice)
        #expect(await notices.expire(notice))
        #expect(notices.current == nil)
        #expect(sleeper.waits == [.seconds(30)])
    }

    @Test func aNewerNoticeIsNotClearedByTheOldWait() async {
        let notices = AppliedNotices(sleep: RecordingSleeper().sleep)
        notices.show(notice)
        notices.show(newer)
        #expect(!(await notices.expire(notice)))
        #expect(notices.current == newer)
    }

    @Test func aCancelledWaitClearsNothing() async {
        let notices = AppliedNotices(sleep: { _ in throw CancellationError() })
        notices.show(notice)
        #expect(!(await notices.expire(notice)))
        #expect(notices.current == notice)
    }

    @Test func theReviewWindowHandsOverAfterOneAndAHalfSeconds() async {
        let sleeper = RecordingSleeper()
        let notices = AppliedNotices(sleep: sleeper.sleep)
        #expect(await notices.handOver(notice, stillHeld: { notice }))
        #expect(notices.current == notice)
        #expect(sleeper.waits == [.milliseconds(1500)])
    }

    @Test func anUndoBeforeTheDelayKeepsTheWindowOpen() async {
        let notices = AppliedNotices(sleep: RecordingSleeper().sleep)
        #expect(!(await notices.handOver(notice, stillHeld: { nil })))
        #expect(notices.current == nil)
        let cancelled = AppliedNotices(sleep: { _ in throw CancellationError() })
        #expect(!(await cancelled.handOver(notice, stillHeld: { notice })))
        #expect(cancelled.current == nil)
    }
}

/// Returns at once and keeps each asked wait.
private final class RecordingSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [Duration] = []
    var waits: [Duration] { lock.withLock { asked } }
    var sleep: SignInSleeper { { [self] duration in lock.withLock { asked.append(duration) } } }
}
