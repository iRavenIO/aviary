import AviaryKit
import Foundation

// The country table reader, `GeoTable` and `GeoAddress`, lives in AviaryKit so the daemon
// uses the same one (plan wave 13, ruling M4). The app's views name both through this module,
// as before the move.
@_exported import enum AviaryKit.GeoAddress
@_exported import struct AviaryKit.GeoTable

/// A place on the map: a country's name and its label point, in degrees.
public struct GeoPlace: Sendable, Equatable {
    public let code: String
    public let name: String
    public let longitude: Double
    public let latitude: Double
}

/// The map's data: the land outline as rings of (longitude, latitude), and a label point for
/// every country the table can name. Made offline by `tools/geo/build.py`.
public struct GeoMap: Sendable {
    public let places: [String: GeoPlace]
    /// Rings of the land outline, in degrees. Fill them with the even-odd rule.
    public let rings: [[GeoPoint]]

    public struct GeoPoint: Sendable, Equatable {
        public let longitude: Double
        public let latitude: Double
    }

    /// Reads the map data. Nil when it is not of this format or is cut short.
    public init?(data: Data) {
        let b = [UInt8](data)
        var at = 0
        func take(_ n: Int) -> Range<Int>? {
            guard n >= 0, at <= b.count, b.count - at >= n else { return nil }
            defer { at += n }
            return at..<(at + n)
        }
        func u(_ n: Int) -> Int? {
            guard let r = take(n) else { return nil }
            return r.reduce(0) { $0 << 8 | Int(b[$1]) }
        }
        func i16() -> Double? {
            guard let v = u(2) else { return nil }
            return Double(Int16(truncatingIfNeeded: v)) / 100
        }
        guard let magic = take(4), Array(b[magic]) == Array("AVGM".utf8), u(1) == 1,
            let n = u(2)
        else { return nil }
        var places: [String: GeoPlace] = [:]
        for _ in 0..<n {
            guard let codeRange = take(2), let code = String(bytes: b[codeRange], encoding: .ascii),
                let length = u(1), let nameRange = take(length),
                let lon = i16(), let lat = i16()
            else { return nil }
            places[code] = GeoPlace(
                code: code, name: String(decoding: b[nameRange], as: UTF8.self), longitude: lon,
                latitude: lat)
        }
        guard let ringCount = u(4), ringCount <= b.count else { return nil }
        var rings: [[GeoPoint]] = []
        for _ in 0..<ringCount {
            guard let points = u(2), points * 4 <= b.count - at else { return nil }
            var ring: [GeoPoint] = []
            for _ in 0..<points {
                guard let lon = i16(), let lat = i16() else { return nil }
                ring.append(GeoPoint(longitude: lon, latitude: lat))
            }
            rings.append(ring)
        }
        guard at == b.count else { return nil }
        self.places = places
        self.rings = rings
    }
}

/// What the Network tab needs to place connections: the country table and the map, and the city
/// file when the app has it. Without the city file the places are countries.
public struct GeoData: Sendable {
    public let table: GeoTable
    public let map: GeoMap
    public let cities: CityTable?

    public init(table: GeoTable, map: GeoMap, cities: CityTable? = nil) {
        self.table = table
        self.map = map
        self.cities = cities
    }

    /// Whether the places are cities.
    public var hasCities: Bool { cities != nil }

    /// The place of an address: its city when the city file has one with coordinates, else its
    /// country (by the city file's country, or by the country table), else nil.
    public func resolve(address text: String) -> ResolvedPlace? {
        guard let address = GeoAddress.parse(text) else { return nil }
        if let city = cities?.place(for: address),
            let lat = city.latitude, let lon = city.longitude
        {
            return ResolvedPlace(
                id: "c\(city.index)", countryCode: city.country,
                countryName: map.places[city.country]?.name ?? city.country, region: city.region,
                city: city.city, longitude: lon, latitude: lat, isCity: true)
        }
        let code = cities?.place(for: address)?.country ?? table.country(for: address)
        guard let code, let place = map.places[code] else { return nil }
        return ResolvedPlace(
            id: code, countryCode: code, countryName: place.name, region: "", city: "",
            longitude: place.longitude, latitude: place.latitude, isCity: false)
    }
}
