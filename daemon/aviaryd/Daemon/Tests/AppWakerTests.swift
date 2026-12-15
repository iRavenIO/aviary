import AviaryTelemetry
import Foundation
import Synchronization
import Testing

@testable import aviaryd

// Shared folder plan, W7: the daemon opens the app in the background when a request is raised
// and no client listed the requests in the last 5 seconds, at most once per 30 seconds.

private final class StepClock: TelemetryClock, Sendable {
    private let at = Mutex(Duration.zero)
    func now() -> Duration { at.withLock { $0 } }
    func sleep(for duration: Duration) async throws {}
    func advance(_ by: Duration) { at.withLock { $0 += by } }
}

private final class FakeOpener: AppOpening, Sendable {
    private let urls = Mutex<[URL]>([])
    func openInBackground(appAt url: URL) { urls.withLock { $0.append(url) } }
    var opened: [URL] { urls.withLock { $0 } }
}

private let contents = URL(fileURLWithPath: "/Applications/Aviary.app/Contents", isDirectory: true)

@Suite("AppWaker")
struct AppWakerTests {
    @Test func opensTheAppWhenNobodyListed() {
        let (clock, opener) = (StepClock(), FakeOpener())
        let waker = AppWaker(appContents: contents, opener: opener, clock: clock)
        #expect(waker.raised())
        #expect(opener.opened.map(\.path) == ["/Applications/Aviary.app"])
    }

    @Test func staysClosedWhileAClientListsRequests() {
        let (clock, opener) = (StepClock(), FakeOpener())
        let waker = AppWaker(appContents: contents, opener: opener, clock: clock)
        waker.listed()
        clock.advance(.seconds(4))
        #expect(!waker.raised())
        clock.advance(.seconds(2))
        #expect(waker.raised())
        #expect(opener.opened.count == 1)
    }

    @Test func opensAtMostOncePerThirtySeconds() {
        let (clock, opener) = (StepClock(), FakeOpener())
        let waker = AppWaker(appContents: contents, opener: opener, clock: clock)
        #expect(waker.raised())
        clock.advance(.seconds(29))
        #expect(!waker.raised())
        clock.advance(.seconds(1))
        #expect(waker.raised())
        #expect(opener.opened.count == 2)
    }

    @Test func doesNothingWithoutAppContents() {
        let (clock, opener) = (StepClock(), FakeOpener())
        #expect(!AppWaker(appContents: nil, opener: opener, clock: clock).raised())
        let odd = URL(fileURLWithPath: "/tmp/debug", isDirectory: true)
        #expect(!AppWaker(appContents: odd, opener: opener, clock: clock).raised())
        #expect(opener.opened.isEmpty)
    }
}
