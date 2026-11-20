import AviaryKit
import Testing

@testable import AviaryTelemetry

/// True when two durations differ by less than a nanosecond.
private func nearly(_ left: Duration, _ right: Duration) -> Bool {
    abs((left - right).seconds) < 1e-9
}

/// The per-VM rate limit (spec 7.7) as a pure value.
@Suite struct RateLimitTests {
    private let now: Duration = .seconds(100)

    @Test func theBurstPassesAndEachFrameAfterItWaitsLonger() {
        let limit = RateLimit(
            messagesPerSecond: 10, messageBurst: 3, bytesPerSecond: 1e12, byteBurst: 1e12)
        var limiter = RateLimiter(limit: limit)
        let waits = (0..<6).map { _ in limiter.reserve(bytes: 1, now: now) }
        #expect(waits[0...2].allSatisfy { $0 == .zero })
        #expect(nearly(waits[3], .milliseconds(100)))
        #expect(nearly(waits[4], .milliseconds(200)))
        #expect(nearly(waits[5], .milliseconds(300)))
    }

    @Test func headroomComesBackAtHalfTheBurst() {
        let limit = RateLimit(
            messagesPerSecond: 10, messageBurst: 4, bytesPerSecond: 1e12, byteBurst: 1e12)
        var limiter = RateLimiter(limit: limit)
        #expect(limiter.hasHeadroom)
        for _ in 0..<5 { _ = limiter.reserve(bytes: 0, now: now) }
        #expect(!limiter.hasHeadroom)
        // From -1 tokens, half the burst (2) is 3 tokens away: 300 ms.
        _ = limiter.reserve(bytes: 0, now: now + .milliseconds(300))
        #expect(!limiter.hasHeadroom)
        _ = limiter.reserve(bytes: 0, now: now + .milliseconds(500))
        #expect(limiter.hasHeadroom)
    }

    @Test func tokensComeBackWithTime() {
        let limit = RateLimit(
            messagesPerSecond: 10, messageBurst: 2, bytesPerSecond: 1e12, byteBurst: 1e12)
        var limiter = RateLimiter(limit: limit)
        _ = limiter.reserve(bytes: 0, now: now)
        _ = limiter.reserve(bytes: 0, now: now)
        #expect(limiter.reserve(bytes: 0, now: now) > .zero)
        // One second later the bucket is full again, and never fuller than the burst.
        #expect(limiter.reserve(bytes: 0, now: now + .seconds(1)) == .zero)
        #expect(limiter.reserve(bytes: 0, now: now + .seconds(1)) == .zero)
        #expect(limiter.reserve(bytes: 0, now: now + .seconds(1)) > .zero)
    }

    @Test func bytesAreLimitedToo() {
        let megabyte = Double(Frame.maxPayloadLength)
        let limit = RateLimit(
            messagesPerSecond: 1e6, messageBurst: 1e6, bytesPerSecond: megabyte,
            byteBurst: megabyte)
        var limiter = RateLimiter(limit: limit)
        #expect(limiter.reserve(bytes: Frame.maxPayloadLength, now: now) == .zero)
        #expect(
            nearly(limiter.reserve(bytes: Frame.maxPayloadLength / 2, now: now), .milliseconds(500))
        )
    }

    @Test func theByteBurstAlwaysHoldsOneFullFrame() {
        let limit = RateLimit(
            messagesPerSecond: 1, messageBurst: 1, bytesPerSecond: 1, byteBurst: 1)
        #expect(limit.byteBurst == Double(Frame.maxPayloadLength))
        var limiter = RateLimiter(limit: limit)
        #expect(limiter.reserve(bytes: Frame.maxPayloadLength, now: now) == .zero)
    }

    @Test func thePerVMLimitLetsABusyBuildThrough() {
        var limiter = RateLimiter(limit: .perVM)
        // 1,000 full step output events of 64 KiB in one burst.
        let waits = (0..<1_000).map { _ in
            limiter.reserve(bytes: GuestLimits.stepOutputBytes, now: now)
        }
        #expect(waits.filter { $0 > .zero }.count < 1_000)
        #expect(waits.prefix(200).allSatisfy { $0 == .zero })
    }
}
