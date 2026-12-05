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

    @Test func aPlaceRingsAtMostOnceEveryFourSecondsAndTheRingGrowsAndFades() {
        var births: [Double] = []
        var wasRinging = false
        for step in 0..<1600 {
            let t = Double(step) * 0.01
            let ring = WorldMapMotion.ring(key: "DE", radius: 5, at: start.addingTimeInterval(t))
            if let ring {
                #expect(ring.radius >= 5 && ring.radius <= 15 + 1e-9)
                #expect(ring.opacity >= 0 && ring.opacity <= WorldMapMotion.ringStartOpacity)
                if !wasRinging { births.append(t) }
            }
            wasRinging = ring != nil
        }
        #expect(!births.isEmpty)
        for (a, b) in zip(births, births.dropFirst()) {
            #expect(b - a >= WorldMapMotion.ringEvery - 0.02)
        }
        #expect(WorldMapMotion.ring(key: "DE", radius: 0, at: start) == nil)
    }
}
