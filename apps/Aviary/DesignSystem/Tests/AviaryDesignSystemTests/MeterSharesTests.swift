import Foundation
import Testing

@testable import AviaryDesignSystem

/// The colours of a meter with many parts: the three largest have one each, the rest shares one.
@Suite struct MeterPartsTests {
    private func segment(_ name: String, _ value: Double, free: Bool = false) -> MeterSegment {
        MeterSegment(
            id: name, name: name, value: value, part: free ? nil : .rest, figure: "\(value)")
    }

    @Test func theThreeLargestHaveAColourEach() {
        let ranked = MeterParts.ranked([
            segment("a", 5), segment("b", 40), segment("c", 10), segment("d", 20),
            segment("e", 1), segment("free", 90, free: true),
        ])
        #expect(ranked.map(\.name) == ["a", "b", "c", "d", "e", "free"])
        #expect(ranked.map(\.part) == [.rest, .first, .third, .second, .rest, nil])
    }

    @Test func aLegendHasTheStrongestFirstAndTheFreeSpaceLast() {
        let rows = MeterParts.strongestFirst(
            MeterParts.ranked([
                segment("free", 90, free: true), segment("a", 5), segment("b", 40),
                segment("c", 10), segment("d", 20), segment("e", 1),
            ]))
        #expect(rows.map(\.name) == ["b", "d", "c", "a", "e", "free"])
        #expect(rows.map(\.part) == [.first, .second, .third, .rest, .rest, nil])
    }

    @MainActor @Test func theSmallPartsStandUnderOther() {
        let ranked = MeterParts.ranked([
            segment("a", 5), segment("b", 40), segment("c", 10), segment("d", 20),
            segment("e", 1), segment("free", 90, free: true),
        ])
        let legend = MeterLegend(segments: ranked, limit: 100)
        #expect(legend.large.map(\.name) == ["b", "d", "c"])
        #expect(legend.rest.map(\.name) == ["a", "e"])
        #expect(legend.free.map(\.name) == ["free"])
        #expect(legend.otherFigure == "6%")
        #expect(MeterLegend(segments: ranked).otherFigure == "2 parts")
        let four = MeterLegend(segments: MeterParts.ranked(Array(ranked.prefix(4))))
        #expect(four.large.count == 4 && four.rest.isEmpty)
    }

    @Test func aSmallShareIsNotCalledZero() {
        #expect(MeterShares.percent(0) == "0%")
        #expect(MeterShares.percent(0.004) == "under 1%")
        #expect(MeterShares.percent(0.01) == "1%")
        #expect(MeterShares.percent(0.256) == "26%")
        #expect(MeterShares.percent(3) == "100%")
    }

    @Test func theBarDrawsTheRestAsOnePart() {
        let bar = MeterParts.grouped(
            MeterParts.ranked([
                segment("a", 5), segment("b", 40), segment("c", 10), segment("d", 20),
                segment("e", 1), segment("free", 90, free: true),
            ]))
        #expect(bar.map(\.name) == ["b", "d", "c", MeterParts.otherName])
        #expect(bar.map(\.value) == [40, 20, 10, 6])
        #expect(bar.map(\.part) == [.first, .second, .third, .rest])
    }

    @Test func fourPartsNeedNoOther() {
        let bar = MeterParts.grouped(
            MeterParts.ranked([
                segment("a", 1), segment("b", 1), segment("c", 1), segment("d", 1),
            ]))
        #expect(bar.map(\.name) == ["a", "b", "c", "d"])
        #expect(MeterParts.grouped([]).isEmpty)
    }

    @Test func aUsageBarHasAStateOnlyNearItsLimit() {
        #expect(UsageBar.token(0) == "data1")
        #expect(UsageBar.token(0.79) == "data1")
        #expect(UsageBar.token(0.8) == "relaxed")
        #expect(UsageBar.token(0.89) == "relaxed")
        #expect(UsageBar.token(0.9) == "degraded")
        #expect(UsageBar.token(1.4) == "degraded")
    }
}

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
