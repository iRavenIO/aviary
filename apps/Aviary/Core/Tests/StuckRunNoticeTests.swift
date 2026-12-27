import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The run page's notice of a run whose requests the gateway keeps blocking.
@Suite struct StuckRunNoticeTests {
    static let host = "api.anthropic.com"
    static let reason = "placeholder sent outside the credential field of its rule"

    static func blocked(
        _ id: Int, host: String = host, reason: String = reason, at seconds: Int? = nil
    ) -> Event {
        EventFixtures.event(
            id, kind: .blocked, status: .blocked,
            attrs: ["host": .string(host), "reason": .string(reason)], at: seconds ?? id)
    }

    /// A request to `host` that went through, at `id` seconds.
    static func good(_ id: Int, host: String = host) -> Event {
        EventFixtures.event(
            id, kind: .net,
            attrs: ["host": .string(host), "method": .string("POST"), "status": .int(200)],
            at: id)
    }

    static func blocks(_ count: Int, from first: Int = 1) -> [Event] {
        (first..<(first + count)).map { blocked($0) }
    }

    @Test func underTheThresholdIsNil() {
        #expect(StuckRunNotice.latest(in: []) == nil)
        #expect(StuckRunNotice.latest(in: Self.blocks(StuckRunNotice.threshold - 1)) == nil)
    }

    @Test func atTheThresholdNamesHostReasonAndCount() {
        let stuck = StuckRunNotice.latest(in: Self.blocks(StuckRunNotice.threshold))
        #expect(stuck == StuckRun(host: Self.host, reason: Self.reason, count: 4))
        let more = StuckRunNotice.latest(in: Self.blocks(7))
        #expect(more?.count == 7)
    }

    @Test func aGoodRequestToTheSameHostClearsIt() {
        let events = Self.blocks(4) + [Self.good(5)]
        #expect(StuckRunNotice.latest(in: events) == nil)
        // A good request between the blocks breaks the streak.
        let between = Self.blocks(2) + [Self.good(3)] + Self.blocks(2, from: 4)
        #expect(StuckRunNotice.latest(in: between) == nil)
        // The streak after the good request counts alone.
        let after = Self.blocks(2) + [Self.good(3)] + Self.blocks(5, from: 4)
        #expect(StuckRunNotice.latest(in: after)?.count == 5)
    }

    @Test func aGoodRequestToAnotherHostDoesNotClearIt() {
        let events =
            Self.blocks(2) + [Self.good(3, host: "registry.npmjs.org")]
            + Self.blocks(2, from: 4) + [Self.good(6, host: "github.com")]
        #expect(StuckRunNotice.latest(in: events)?.count == 4)
    }

    @Test func anErrorThatIsNotBlockedDoesNotClearIt() {
        let failed = EventFixtures.event(
            3, kind: .net, status: .error, attrs: ["host": .string(Self.host)], at: 3)
        let events = Self.blocks(2) + [failed] + Self.blocks(2, from: 4)
        #expect(StuckRunNotice.latest(in: events)?.count == 4)
    }

    @Test func mixedReasonsWithinTheNewestFourIsNil() {
        let events =
            Self.blocks(3) + [Self.blocked(4, reason: "not on the allowlist")]
            + Self.blocks(3, from: 5)
        #expect(StuckRunNotice.latest(in: events) == nil)
        let newestOther = Self.blocks(4) + [Self.blocked(5, reason: "not on the allowlist")]
        #expect(StuckRunNotice.latest(in: newestOther) == nil)
    }

    @Test func blocksToAnotherHostDoNotCount() {
        let events = Self.blocks(3) + [Self.blocked(4, host: "evil.test")]
        #expect(StuckRunNotice.latest(in: events) == nil)
        let interleaved = Self.blocks(4) + [Self.blocked(10, host: "evil.test", at: 2)]
        #expect(StuckRunNotice.latest(in: interleaved)?.host == Self.host)
    }

    @Test func shuffledOrderGivesTheSameAnswer() {
        let events =
            Self.blocks(2) + [Self.good(3)] + Self.blocks(4, from: 4)
            + [Self.good(8, host: "github.com")]
        let expected = StuckRunNotice.latest(in: events)
        #expect(expected?.count == 4)
        #expect(StuckRunNotice.latest(in: events.reversed()) == expected)
        var generator = SeededGenerator(seed: 7)
        for _ in 0..<20 {
            #expect(StuckRunNotice.latest(in: events.shuffled(using: &generator)) == expected)
        }
        // Equal times: the id decides.
        let sameTime = (1...4).map { Self.blocked($0, at: 0) } + [Self.good(5)]
        #expect(StuckRunNotice.latest(in: sameTime.reversed()) == nil)
    }

    @Test func dnsEventsAreIgnored() {
        let dns = (1...6).map {
            EventFixtures.event(
                $0, kind: .dns, status: .blocked,
                attrs: ["host": .string(Self.host), "reason": .string(Self.reason)], at: $0)
        }
        #expect(StuckRunNotice.latest(in: dns) == nil)
        let mixed =
            Self.blocks(3)
            + dns.map {
                Event(
                    runId: $0.runId, id: $0.id + 10, ts: $0.ts, kind: .dns, source: $0.source,
                    trust: $0.trust, summary: $0.summary, status: .blocked, attrs: $0.attrs)
            }
        #expect(StuckRunNotice.latest(in: mixed) == nil)
    }

    @Test func textWithAndWithoutAReason() {
        let run = StuckRun(host: Self.host, reason: Self.reason, count: 4)
        #expect(
            StuckRunNotice.text(run)
                == "The agent's requests to api.anthropic.com are blocked: placeholder sent "
                + "outside the credential field of its rule. It keeps retrying and cannot go on. "
                + "Stop the run and start a new one.")
        let empty = (1...4).map { Self.blocked($0, reason: "") }
        let stuck = StuckRunNotice.latest(in: empty)
        #expect(stuck == StuckRun(host: Self.host, reason: "", count: 4))
        #expect(
            stuck.map(StuckRunNotice.text)
                == "The agent's requests to api.anthropic.com are blocked. It keeps retrying and "
                + "cannot go on. Stop the run and start a new one.")
    }
}

/// A small fixed generator, so a shuffle is the same on every run.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}
