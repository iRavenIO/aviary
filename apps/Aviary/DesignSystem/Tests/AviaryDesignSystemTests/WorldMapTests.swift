import SwiftUI
import Testing

@testable import AviaryDesignSystem

@Suite struct WorldMapTests {
    private let size = CGSize(width: 800, height: 220)

    @Test func theResourcesAreInTheBundle() throws {
        let ip = try #require(GeoResources.ipTable())
        let map = try #require(GeoResources.mapData())
        #expect(ip.count > 1_000_000 && ip.starts(with: Array("AVGI".utf8)))
        #expect(map.count > 1_000 && map.starts(with: Array("AVGM".utf8)))
    }

    @Test func theWorldFitsTheFrameWithSquareDegrees() {
        let west = WorldMapGeometry.point(longitude: -180, latitude: 85, in: size)
        let east = WorldMapGeometry.point(longitude: 180, latitude: -60, in: size)
        #expect(west.x >= 0 && east.x <= size.width)
        #expect(west.y >= -0.001 && east.y <= size.height + 0.001)
        // A degree is as long across as it is high.
        let a = WorldMapGeometry.point(longitude: 0, latitude: 0, in: size)
        let b = WorldMapGeometry.point(longitude: 1, latitude: -1, in: size)
        #expect(abs((b.x - a.x) - (b.y - a.y)) < 0.0001)
        #expect(WorldMapGeometry.scale(in: .zero) == 0)
    }

    @Test func aDotsAreaGrowsWithItsWeight() {
        let small = WorldMapGeometry.radius(weight: 0)
        let big = WorldMapGeometry.radius(weight: 1)
        #expect(
            small == WorldMapGeometry.minRadius && abs(big - WorldMapGeometry.maxRadius) < 0.0001)
        // Area is linear in the weight.
        let half = WorldMapGeometry.radius(weight: 0.5)
        let area: (Double) -> Double = { $0 * $0 }
        #expect(abs(area(half) - (area(small) + area(big)) / 2) < 0.0001)
        #expect(WorldMapGeometry.radius(weight: .nan) == small)
        #expect(WorldMapGeometry.radius(weight: 7) == big)
    }

    @Test func aClickHitsTheNearestDotInReach() {
        let dots = [
            WorldMapDot(
                id: "A", longitude: 0, latitude: 0, weight: 0.2, hasBlocked: false, label: "A"),
            WorldMapDot(
                id: "B", longitude: 40, latitude: 30, weight: 1, hasBlocked: true, label: "B"),
        ]
        let a = WorldMapGeometry.point(longitude: 0, latitude: 0, in: size)
        let b = WorldMapGeometry.point(longitude: 40, latitude: 30, in: size)
        #expect(WorldMapGeometry.hit(a, dots: dots, in: size)?.id == "A")
        #expect(WorldMapGeometry.hit(CGPoint(x: b.x + 10, y: b.y), dots: dots, in: size)?.id == "B")
        #expect(
            WorldMapGeometry.hit(CGPoint(x: a.x + 100, y: a.y + 80), dots: dots, in: size) == nil)
        #expect(WorldMapGeometry.hit(a, dots: [], in: size) == nil)
    }
}
