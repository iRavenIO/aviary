import Foundation

/// What part of the world the map shows: an equirectangular view from 60 degrees south to 85
/// north, zoomed and moved. Zoom and pan change only the view; they never filter connections.
public struct MapViewport: Equatable, Sendable {
    public static let minLatitude = -60.0
    public static let maxLatitude = 85.0
    public static let minZoom = 1.0
    public static let maxZoom = 64.0

    public var zoom = 1.0
    public var centerLongitude = 0.0
    public var centerLatitude = (minLatitude + maxLatitude) / 2

    public init() {}

    /// Degrees of longitude and latitude one point covers at zoom 1: the whole world fits.
    public static func baseScale(in size: CGSize) -> Double {
        guard size.width > 0, size.height > 0 else { return 0 }
        return min(size.width / 360, size.height / (maxLatitude - minLatitude))
    }

    public func scale(in size: CGSize) -> Double { Self.baseScale(in: size) * zoom }

    /// The place of a point on the map, in the frame `size`.
    public func project(longitude: Double, latitude: Double, in size: CGSize) -> CGPoint {
        let s = scale(in: size)
        return CGPoint(
            x: size.width / 2 + (longitude - centerLongitude) * s,
            y: size.height / 2 - (latitude - centerLatitude) * s)
    }

    /// The point on the globe under a place of the frame.
    public func unproject(_ point: CGPoint, in size: CGSize) -> (
        longitude: Double, latitude: Double
    )? {
        let s = scale(in: size)
        guard s > 0 else { return nil }
        return (
            centerLongitude + (point.x - size.width / 2) / s,
            centerLatitude - (point.y - size.height / 2) / s
        )
    }

    public var isWorld: Bool { zoom == Self.minZoom }

    /// Zooms around the middle of the view; a factor over 1 zooms in.
    public func zoomed(by factor: Double, in size: CGSize) -> MapViewport {
        guard factor.isFinite, factor > 0 else { return self }
        var next = self
        next.zoom = min(Self.maxZoom, max(Self.minZoom, zoom * factor))
        return next.clamped(in: size)
    }

    /// Zooms to `zoom` with `longitude` and `latitude` in the middle.
    public func centred(
        longitude: Double, latitude: Double, zoom: Double, in size: CGSize
    ) -> MapViewport {
        var next = self
        next.zoom = min(Self.maxZoom, max(Self.minZoom, zoom))
        next.centerLongitude = longitude
        next.centerLatitude = latitude
        return next.clamped(in: size)
    }

    /// Moves the view by a drag of `dx`, `dy` points.
    public func panned(dx: Double, dy: Double, in size: CGSize) -> MapViewport {
        let s = scale(in: size)
        guard s > 0, dx.isFinite, dy.isFinite else { return self }
        var next = self
        next.centerLongitude -= dx / s
        next.centerLatitude += dy / s
        return next.clamped(in: size)
    }

    /// Keeps the view inside the world: no empty space beyond the edges once zoomed in.
    public func clamped(in size: CGSize) -> MapViewport {
        var next = self
        let s = scale(in: size)
        guard s > 0 else { return next }
        let halfLon = size.width / 2 / s
        let halfLat = size.height / 2 / s
        next.centerLongitude =
            halfLon >= 180 ? 0 : min(180 - halfLon, max(-180 + halfLon, centerLongitude))
        let mid = (Self.minLatitude + Self.maxLatitude) / 2
        next.centerLatitude =
            halfLat >= (Self.maxLatitude - Self.minLatitude) / 2
            ? mid
            : min(Self.maxLatitude - halfLat, max(Self.minLatitude + halfLat, centerLatitude))
        return next
    }
}

/// Dots that lie close together at the current zoom, merged into one. Zoom in and they split.
public struct MapCluster: Identifiable, Equatable, Sendable {
    public let id: String
    public let dots: [MapDot]
    public let longitude: Double
    public let latitude: Double
    public let connections: Int
    public let bytes: Int64
    public let blocked: Int
    public let weight: Double

    public var isSingle: Bool { dots.count == 1 }

    /// "3 places: Frankfurt, Berlin, Paris: 12 connections".
    public var summary: String {
        if let only = dots.first, isSingle { return only.summary }
        let names = dots.prefix(3).map {
            $0.name.split(separator: ",").first.map(String.init) ?? $0.name
        }
        let more = dots.count > 3 ? " and \(dots.count - 3) more" : ""
        return
            "\(dots.count) places (\(names.joined(separator: ", "))\(more)): \(connections) connections"
    }
}

public enum MapClustering {
    /// The distance, in points, under which two dots are one at the current zoom.
    public static let mergeDistance = 14.0

    /// Greedy: the biggest dot first; each later dot joins the first cluster within the merge
    /// distance of that cluster's lead dot, else it starts one.
    public static func clusters(
        dots: [MapDot], viewport: MapViewport, size: CGSize, distance: Double = mergeDistance
    ) -> [MapCluster] {
        var groups: [(lead: CGPoint, dots: [MapDot])] = []
        for dot in dots.sorted(by: { ($0.weight, $1.code) > ($1.weight, $0.code) }) {
            let point = viewport.project(longitude: dot.longitude, latitude: dot.latitude, in: size)
            if let at = groups.firstIndex(where: {
                hypot($0.lead.x - point.x, $0.lead.y - point.y) <= distance
            }) {
                groups[at].dots.append(dot)
            } else {
                groups.append((point, [dot]))
            }
        }
        return groups.map { group in
            let lead = group.dots[0]
            let ids = group.dots.map(\.id).sorted()
            return MapCluster(
                id: ids.count == 1 ? ids[0] : "cluster:" + ids.joined(separator: "+"),
                dots: group.dots, longitude: lead.longitude, latitude: lead.latitude,
                connections: group.dots.reduce(0) { $0 + $1.connections },
                bytes: group.dots.reduce(Int64(0)) {
                    $0.addingReportingOverflow($1.bytes).overflow ? Int64.max : $0 + $1.bytes
                },
                blocked: group.dots.reduce(0) { $0 + $1.blocked },
                weight: min(1, group.dots.reduce(0) { $0 + $1.weight }))
        }
    }

    /// The viewport that fits a cluster's dots with some room, for a click on a cluster.
    public static func fit(
        _ cluster: MapCluster, viewport: MapViewport, size: CGSize
    ) -> MapViewport {
        let lons = cluster.dots.map(\.longitude)
        let lats = cluster.dots.map(\.latitude)
        guard let lo = lons.min(), let hi = lons.max(), let la = lats.min(), let lb = lats.max()
        else { return viewport }
        let base = MapViewport.baseScale(in: size)
        guard base > 0 else { return viewport }
        let spanLon = max(hi - lo, 1)
        let spanLat = max(lb - la, 1)
        let zoom = min(size.width * 0.6 / spanLon, size.height * 0.6 / spanLat) / base
        return viewport.centred(
            longitude: (lo + hi) / 2, latitude: (la + lb) / 2, zoom: zoom, in: size)
    }
}
