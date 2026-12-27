import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct MapViewTests {
    private let size = CGSize(width: 800, height: 220)

    private func dot(_ code: String, _ lon: Double, _ lat: Double, weight: Double = 0.5, n: Int = 1)
        -> MapDot
    {
        MapDot(
            code: code, name: code, countryCode: code, isCity: false, longitude: lon, latitude: lat,
            connections: n, bytes: Int64(n) * 10, blocked: 0, hosts: [], hostCount: 0,
            hostNames: [], weight: weight)
    }

    @Test func theWorldFitsAndZoomOnlyChangesTheView() {
        let world = MapViewport()
        let a = world.project(longitude: -180, latitude: 85, in: size)
        let b = world.project(longitude: 180, latitude: -60, in: size)
        #expect(
            a.x >= -0.001 && b.x <= size.width + 0.001 && a.y >= -0.001
                && b.y <= size.height + 0.001)
        #expect(world.isWorld)
        let zoomed = world.zoomed(by: 4, in: size)
        #expect(zoomed.zoom == 4 && !zoomed.isWorld)
        #expect(world.zoomed(by: 0.1, in: size) == world)
        #expect(world.zoomed(by: 1_000, in: size).zoom == MapViewport.maxZoom)
        #expect(world.zoomed(by: .nan, in: size) == world)
    }

    @Test func projectAndUnprojectAgree() throws {
        let view = MapViewport().centred(longitude: 10, latitude: 50, zoom: 6, in: size)
        let p = view.project(longitude: 12, latitude: 48, in: size)
        let back = try #require(view.unproject(p, in: size))
        #expect(abs(back.longitude - 12) < 1e-9 && abs(back.latitude - 48) < 1e-9)
    }

    @Test func aPanStaysInsideTheWorld() {
        var view = MapViewport().zoomed(by: 8, in: size)
        view = view.panned(dx: 1_000_000, dy: 1_000_000, in: size)
        #expect(view.centerLongitude <= 180 && view.centerLongitude >= -180)
        #expect(view.centerLatitude <= 85 && view.centerLatitude >= -60)
        let corner = view.project(longitude: -180, latitude: 85, in: size)
        #expect(corner.x <= 0.001 && corner.y <= 0.001)
        // At world zoom a pan changes nothing.
        #expect(MapViewport().panned(dx: 50, dy: 50, in: size) == MapViewport())
    }

    @Test func closeDotsMergeAtWorldZoomAndSplitWhenZoomedIn() {
        let dots = [
            dot("A", 8.6, 50.1, weight: 0.9, n: 3), dot("B", 13.4, 52.5, weight: 0.4, n: 2),
            dot("C", -118, 34, weight: 0.5),
        ]
        let world = MapClustering.clusters(dots: dots, viewport: MapViewport(), size: size)
        #expect(world.count == 2)
        let merged = world.first { !$0.isSingle }
        #expect(merged?.dots.map(\.id) == ["A", "B"] && merged?.connections == 5)
        #expect(merged?.id == "cluster:A+B" && merged?.longitude == 8.6)
        #expect((merged?.weight ?? 0) <= 1 && merged?.summary.hasPrefix("2 places") == true)
        let zoomed = MapViewport().centred(longitude: 10, latitude: 51, zoom: 20, in: size)
        let split = MapClustering.clusters(dots: dots, viewport: zoomed, size: size)
        #expect(split.filter(\.isSingle).count == 3)
        // Selecting a place goes by its own id, so a single dot keeps its id.
        #expect(split.contains { $0.id == "A" })
    }

    @Test func aClusterClickFitsItsDots() {
        let dots = [dot("A", 8.6, 50.1), dot("B", 13.4, 52.5)]
        let cluster = MapClustering.clusters(dots: dots, viewport: MapViewport(), size: size)[0]
        let view = MapClustering.fit(cluster, viewport: MapViewport(), size: size)
        #expect(view.zoom > 1)
        for d in dots {
            let p = view.project(longitude: d.longitude, latitude: d.latitude, in: size)
            #expect(p.x >= 0 && p.x <= size.width && p.y >= 0 && p.y <= size.height)
        }
    }

    @Test func noDotsNoClusters() {
        #expect(MapClustering.clusters(dots: [], viewport: MapViewport(), size: size).isEmpty)
    }
}
