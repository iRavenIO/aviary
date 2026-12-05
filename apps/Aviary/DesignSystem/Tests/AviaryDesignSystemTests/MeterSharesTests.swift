import Foundation
import Testing

@testable import AviaryDesignSystem

@Suite struct MeterSharesTests {
    private func close(_ a: [Double], _ b: [Double]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 1e-9 }
    }

    @Test func partsUnderTheLimitKeepTheirShare() {
        #expect(close(MeterShares.fractions([20, 40], limit: 200), [0.1, 0.2]))
        #expect(close(MeterShares.fractions([], limit: 200), []))
    }

    @Test func partsThatSumExactlyToTheLimitFillTheBar() {
        #expect(close(MeterShares.fractions([50, 150], limit: 200), [0.25, 0.75]))
    }

    @Test func partsOverTheLimitAreScaledDownTogether() {
        let shares = MeterShares.fractions([300, 100], limit: 200)
        #expect(close(shares, [0.75, 0.25]))
        #expect(abs(shares.reduce(0, +) - 1) < 1e-9)
        // Just over the limit: still full and never more.
        let tight = MeterShares.fractions([100, 100.5], limit: 200)
        #expect(tight.reduce(0, +) <= 1 + 1e-12)
    }

    @Test func aZeroOrBadLimitDrawsNothing() {
        #expect(close(MeterShares.fractions([10, 20], limit: 0), [0, 0]))
        #expect(close(MeterShares.fractions([10, 20], limit: -5), [0, 0]))
        #expect(close(MeterShares.fractions([10], limit: .nan), [0]))
        #expect(close(MeterShares.fractions([10], limit: .infinity), [0]))
    }

    @Test func negativeAndBadValuesTakeNoPart() {
        #expect(close(MeterShares.fractions([-10, 50], limit: 100), [0, 0.5]))
        #expect(close(MeterShares.fractions([.nan, .infinity, 25], limit: 100), [0, 0, 0.25]))
        // A negative part does not make room for the others when they are over the limit.
        #expect(close(MeterShares.fractions([-100, 150, 50], limit: 100), [0, 0.75, 0.25]))
    }
}

@Suite struct WorldMapMotionTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000_000)

    @Test func breathStaysBetweenZeroAndOneAndDiffersByPlace() {
        var differs = false
        for step in 0..<200 {
            let at = start.addingTimeInterval(Double(step) * 0.1)
            let a = WorldMapMotion.breath(key: "DE", at: at)
            let b = WorldMapMotion.breath(key: "US", at: at)
            #expect(a >= 0 && a <= 1 && b >= 0 && b <= 1)
            if abs(a - b) > 0.01 { differs = true }
        }
        #expect(differs)
        #expect(WorldMapMotion.stableHash("DE") == WorldMapMotion.stableHash("DE"))
    }

    @Test func theDrawnRadiusFollowsTheBreath() {
        #expect(WorldMapMotion.drawnRadius(10, breath: 1) == 10)
        #expect(abs(WorldMapMotion.drawnRadius(10, breath: 0) - 4.5) < 1e-9)
        #expect(WorldMapMotion.drawnRadius(10, breath: 7) == 10)
    }

    @Test func noTimeGivesNoRing() {
        #expect(WorldMapMotion.ring(since: nil, radius: 5, at: start, key: "DE") == nil)
        #expect(WorldMapMotion.ring(since: start, radius: 0, at: start, key: "DE") == nil)
    }

    @Test func theLifeComesFromTheKeyAndStaysInRange() {
        for key in ["DE", "US", "FR", "JP", "BR", "city:1"] {
            let life = WorldMapMotion.ringLife(key: key)
            #expect(WorldMapMotion.ringDurations.contains(life))
            #expect(life == WorldMapMotion.ringLife(key: key))
        }
    }

    @Test func aRingLivesFromItsStartToTheEndOfItsLife() {
        let life = WorldMapMotion.ringLife(key: "DE")
        // A start at the reference date, so that start plus the life is exact in a Double.
        let zero = Date(timeIntervalSinceReferenceDate: 0)
        func ring(_ t: Double) -> (radius: Double, opacity: Double)? {
            WorldMapMotion.ring(since: zero, radius: 5, at: zero.addingTimeInterval(t), key: "DE")
        }
        #expect(ring(-0.001) == nil)
        let first = ring(0)
        #expect(first?.radius == 5)
        #expect(first?.opacity == WorldMapMotion.ringStartOpacity)
        #expect(ring(life / 2) != nil)
        #expect(ring(life - 0.001) != nil)
        #expect(ring(life) == nil)
        #expect(ring(life + 1) == nil)
    }

    @Test func theRingGrowsAndFades() {
        let life = WorldMapMotion.ringLife(key: "US")
        var last: (radius: Double, opacity: Double)?
        for step in 0..<20 {
            let at = start.addingTimeInterval(life * Double(step) / 20)
            guard let ring = WorldMapMotion.ring(since: start, radius: 4, at: at, key: "US")
            else {
                Issue.record("no ring at step \(step)")
                return
            }
            #expect(ring.radius >= 4 && ring.radius < 12)
            #expect(ring.opacity > 0 && ring.opacity <= WorldMapMotion.ringStartOpacity)
            if let last {
                #expect(ring.radius > last.radius)
                #expect(ring.opacity < last.opacity)
            }
            last = ring
        }
        let half = WorldMapMotion.ring(
            since: start, radius: 4, at: start.addingTimeInterval(life / 2), key: "US")
        #expect(abs((half?.radius ?? 0) - 8) < 1e-9)
        #expect(abs((half?.opacity ?? 0) - WorldMapMotion.ringStartOpacity / 2) < 1e-9)
    }

    @Test func theFirstLookStartsNoRing() {
        let rings = WorldMapMotion.ringStarts(
            seen: nil, newest: ["DE": 10], rings: [:], now: start)
        #expect(rings.isEmpty)
    }

    @Test func aNewerRequestStartsARingAndAnOlderOrEqualOneDoesNot() {
        let rings = WorldMapMotion.ringStarts(
            seen: ["DE": 10, "US": 10], newest: ["DE": 11, "US": 10, "FR": 1], rings: [:],
            now: start)
        #expect(rings == ["DE": start, "FR": start])
    }

    @Test func aPlaceRingsAtMostOnceEveryFourSeconds() {
        let every = WorldMapMotion.ringEvery
        let soon = start.addingTimeInterval(every - 0.001)
        let kept = WorldMapMotion.ringStarts(
            seen: ["DE": 10], newest: ["DE": 11], rings: ["DE": start], now: soon)
        #expect(kept == ["DE": start])
        let later = start.addingTimeInterval(every)
        let again = WorldMapMotion.ringStarts(
            seen: ["DE": 10], newest: ["DE": 11], rings: ["DE": start], now: later)
        #expect(again == ["DE": later])
        let quiet = WorldMapMotion.ringStarts(
            seen: ["DE": 11], newest: ["DE": 11], rings: ["DE": start], now: later)
        #expect(quiet.isEmpty)
    }
}
