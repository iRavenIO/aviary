import Darwin
import Foundation

/// Which country an IP address belongs to, from a table made offline (`tools/geo/README.md`):
/// the DB-IP Lite country data, as sorted start addresses with one country index each. It never
/// calls the network. Every read is bounds-checked, so a table that is cut short or wrong is
/// refused at load and a lookup can never read outside it.
public struct GeoTable: Sendable {
    /// The DB-IP month the table was made from, such as `2026-12`.
    public let label: String
    /// Two-letter country codes; index 0 is `ZZ`, "unknown".
    public let codes: [String]

    private let bytes: [UInt8]
    private let count4: Int
    private let count6: Int
    private let starts4: Int
    private let idx4: Int
    private let starts6: Int
    private let idx6: Int

    /// Reads a table. Nil when the data is not a table of this format or is shorter or longer
    /// than its header says.
    public init?(data: Data) {
        let b = [UInt8](data)
        var at = 0
        func take(_ n: Int) -> Range<Int>? {
            guard n >= 0, at <= b.count, b.count - at >= n else { return nil }
            defer { at += n }
            return at..<(at + n)
        }
        guard let magic = take(4), Array(b[magic]) == Array("AVGI".utf8),
            let version = take(1), b[version.lowerBound] == 1,
            let labelRange = take(8), let nRange = take(2)
        else { return nil }
        let n = Int(b[nRange.lowerBound]) << 8 | Int(b[nRange.lowerBound + 1])
        guard n >= 1, n <= 256, let codeRange = take(n * 2) else { return nil }
        var codes: [String] = []
        for i in 0..<n {
            let pair = b[(codeRange.lowerBound + i * 2)..<(codeRange.lowerBound + i * 2 + 2)]
            guard let text = String(bytes: pair, encoding: .ascii) else { return nil }
            codes.append(text)
        }
        guard let c4 = take(4), let c6 = take(4) else { return nil }
        func u32(_ r: Range<Int>) -> Int {
            r.reduce(0) { $0 << 8 | Int(b[$1]) }
        }
        let n4 = u32(c4)
        let n6 = u32(c6)
        // Both counts are bounded by what could fit, so the size sums below cannot overflow.
        guard n4 <= b.count, n6 <= b.count else { return nil }
        let s4 = at
        guard take(n4 * 4) != nil else { return nil }
        let i4 = at
        guard take(n4) != nil else { return nil }
        let s6 = at
        guard take(n6 * 8) != nil else { return nil }
        let i6 = at
        guard take(n6) != nil, at == b.count else { return nil }
        guard n4 > 0, n6 > 0 else { return nil }
        self.label =
            String(bytes: b[labelRange], encoding: .ascii)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        self.codes = codes
        self.bytes = b
        self.count4 = n4
        self.count6 = n6
        self.starts4 = s4
        self.idx4 = i4
        self.starts6 = s6
        self.idx6 = i6
        // The first entry of each list starts at 0 (a lookup needs one that is not above).
        guard value4(at: 0) == 0, value6(at: 0) == 0 else { return nil }
    }

    // MARK: Reads, all bounds-checked

    private func value4(at i: Int) -> UInt32? {
        guard i >= 0, i < count4 else { return nil }
        let o = starts4 + i * 4
        guard o >= 0, o + 4 <= bytes.count else { return nil }
        return bytes[o...(o + 3)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    private func value6(at i: Int) -> UInt64? {
        guard i >= 0, i < count6 else { return nil }
        let o = starts6 + i * 8
        guard o >= 0, o + 8 <= bytes.count else { return nil }
        return bytes[o...(o + 7)].reduce(0) { $0 << 8 | UInt64($1) }
    }

    private func country(index base: Int, entry i: Int) -> String? {
        let o = base + i
        guard i >= 0, o >= 0, o < bytes.count else { return nil }
        let code = Int(bytes[o])
        guard code > 0, code < codes.count else { return nil }  // 0 is "unknown"
        return codes[code]
    }

    // MARK: Lookup

    /// The country code of an address in text, or nil when the text is not an address, the
    /// address is not a public one (private, loopback, link-local, multicast, unspecified) or the
    /// table has no country for it. An IPv4 address inside an IPv6 one is looked up as IPv4.
    public func country(forAddress text: String) -> String? {
        GeoAddress.parse(text).flatMap { country(for: $0) }
    }

    public func country(for address: GeoAddress) -> String? {
        switch address {
        case .v4(let a): lookup4(a)
        case .v6(let prefix): lookup6(prefix)
        }
    }

    private func lookup4(_ a: UInt32) -> String? {
        var lo = 0
        var hi = count4 - 1
        var found = -1
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            guard let start = value4(at: mid) else { return nil }
            if start <= a {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return found < 0 ? nil : country(index: idx4, entry: found)
    }

    private func lookup6(_ prefix: UInt64) -> String? {
        var lo = 0
        var hi = count6 - 1
        var found = -1
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            guard let start = value6(at: mid) else { return nil }
            if start <= prefix {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return found < 0 ? nil : country(index: idx6, entry: found)
    }
}

/// A public IP address, ready to look up: an IPv4 address, or the top 64 bits of an IPv6 one.
/// Text that is not an address, and addresses no country owns (private, loopback, link-local,
/// multicast, unspecified), give nil.
public enum GeoAddress: Equatable, Sendable {
    case v4(UInt32)
    case v6(UInt64)

    public static func parse(_ text: String) -> GeoAddress? {
        guard text.utf8.count <= 64, !text.utf8.contains(0) else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let a = UInt32(bigEndian: v4.s_addr)
            return isSpecial4(a) ? nil : .v4(a)
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { return nil }
        let raw = withUnsafeBytes(of: &v6) { Array($0) }
        guard raw.count == 16 else { return nil }
        if raw[0..<10].allSatisfy({ $0 == 0 }) && raw[10] == 0xFF && raw[11] == 0xFF {
            let mapped = raw[12...15].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return isSpecial4(mapped) ? nil : .v4(mapped)
        }
        let first = raw[0]
        // ::, ::1 and the rest of ::/8, unique local fc00::/7, link-local fe80::/10, multicast.
        if first == 0 || first & 0xFE == 0xFC || first == 0xFF { return nil }
        if first == 0xFE && raw[1] & 0xC0 == 0x80 { return nil }
        return .v6(raw[0..<8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
    }

    /// Whether an IPv4 address is one that no country owns.
    static func isSpecial4(_ a: UInt32) -> Bool {
        let top = a >> 24
        if top == 0 || top == 10 || top == 127 || top >= 224 { return true }
        if top == 100 && (a >> 22) & 0x3 == 1 { return true }  // 100.64.0.0/10
        if top == 169 && (a >> 16) & 0xFF == 254 { return true }
        if top == 172 && (a >> 20) & 0xF == 1 { return true }  // 172.16.0.0/12
        if top == 192 && (a >> 16) & 0xFF == 168 { return true }
        // 198.18.0.0/15 is the gateway's DNS pool: an address the guest was given, not a place.
        if top == 198 && (a >> 17) & 0x7F == 9 { return true }
        return false
    }
}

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
