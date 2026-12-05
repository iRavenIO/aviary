import AviaryKit
import Foundation

/// A place the city file knows: where the addresses of a range are, as DB-IP says.
public struct CityPlace: Equatable, Sendable {
    /// The place's number in the file.
    public let index: Int
    public let country: String
    public let region: String
    public let city: String
    /// Nil when the file has no coordinates for the place.
    public let latitude: Double?
    public let longitude: Double?
}

/// Cities by IP address, from the city file that `make geo-data` builds (`tools/geo/README.md`).
/// The file is large, so it is read through a memory map and never copied. Every read is
/// bounds-checked: a file that is cut short, has a size that does not match its header, or has an
/// offset that points outside it is refused at load or gives nothing at lookup, and never
/// crashes.
public struct CityTable: Sendable {
    /// The DB-IP month the file was made from.
    public let label: String
    public let placeCount: Int
    public let count4: Int
    public let count6: Int

    private let data: Data
    private let placesAt: Int
    private let poolAt: Int
    private let poolSize: Int
    private let starts4: Int
    private let places4: Int
    private let starts6: Int
    private let places6: Int

    static let headerSize = 29
    static let placeSize = 18

    /// Reads a file. Nil when the data is not a city file of this format or its size does not
    /// match its header. Pass a memory-mapped `Data` (`.alwaysMapped`) for the real file.
    public init?(data input: Data) {
        let data = input.startIndex == 0 ? input : Data(input)
        let total = data.count
        guard total >= Self.headerSize else { return nil }
        func read(_ offset: Int, _ width: Int) -> UInt64? {
            Self.read(data, offset, width)
        }
        guard data.prefix(4).elementsEqual("AVGC".utf8), read(4, 1) == 1 else { return nil }
        let labelBytes = data[5..<13]
        guard let nPlaces = read(13, 4), let poolBytes = read(17, 4), let n4 = read(21, 4),
            let n6 = read(25, 4)
        else { return nil }
        // Every count is bounded by the file's size first, so the sums below cannot overflow.
        let limit = UInt64(total)
        guard nPlaces <= limit, poolBytes <= limit, n4 <= limit, n6 <= limit,
            nPlaces >= 1, n4 >= 1, n6 >= 1, poolBytes >= 1
        else { return nil }
        let placesAt = Self.headerSize
        let poolAt = placesAt + Int(nPlaces) * Self.placeSize
        let starts4 = poolAt + Int(poolBytes)
        let places4 = starts4 + Int(n4) * 4
        let starts6 = places4 + Int(n4) * 4
        let places6 = starts6 + Int(n6) * 8
        let end = places6 + Int(n6) * 4
        guard end == total else { return nil }
        self.data = data
        self.label = String(decoding: labelBytes, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        self.placeCount = Int(nPlaces)
        self.count4 = Int(n4)
        self.count6 = Int(n6)
        self.placesAt = placesAt
        self.poolAt = poolAt
        self.poolSize = Int(poolBytes)
        self.starts4 = starts4
        self.places4 = places4
        self.starts6 = starts6
        self.places6 = places6
        // The pool starts with the empty string, and each list starts at 0.
        guard read(poolAt, 1) == 0, read(starts4, 4) == 0, read(starts6, 8) == 0 else {
            return nil
        }
    }

    /// A big-endian number of `width` bytes at `offset`; nil when it is not all inside the data.
    private static func read(_ data: Data, _ offset: Int, _ width: Int) -> UInt64? {
        guard offset >= 0, width >= 1, width <= 8, offset <= data.count - width else { return nil }
        var value: UInt64 = 0
        for i in 0..<width { value = value << 8 | UInt64(data[offset + i]) }
        return value
    }

    private func u(_ offset: Int, _ width: Int) -> UInt64? { Self.read(data, offset, width) }

    // MARK: Places

    /// The string at `offset` of the pool: a length byte and that many bytes of UTF-8.
    private func string(at offset: UInt64) -> String? {
        guard offset < UInt64(poolSize) else { return nil }
        let at = poolAt + Int(offset)
        guard let length = u(at, 1) else { return nil }
        let start = at + 1
        let end = start + Int(length)
        guard end <= poolAt + poolSize, end <= data.count else { return nil }
        return String(decoding: data[start..<end], as: UTF8.self)
    }

    /// The place with this number; nil for number 0 (unknown) or when anything in its record
    /// points outside the file.
    public func place(at index: Int) -> CityPlace? {
        guard index > 0, index < placeCount else { return nil }
        let at = placesAt + index * Self.placeSize
        guard let c0 = u(at, 1), let c1 = u(at + 1, 1), let region = u(at + 2, 4),
            let city = u(at + 6, 4), let lat = u(at + 10, 4), let lon = u(at + 14, 4),
            let regionText = string(at: region), let cityText = string(at: city)
        else { return nil }
        guard let country = String(bytes: [UInt8(c0), UInt8(c1)], encoding: .ascii) else {
            return nil
        }
        func degrees(_ raw: UInt64, limit: Double) -> Double? {
            let value = Int32(truncatingIfNeeded: raw)
            guard value != Int32.min else { return nil }
            let d = Double(value) / 10_000
            return abs(d) <= limit ? d : nil
        }
        return CityPlace(
            index: index, country: country.trimmingCharacters(in: .whitespaces),
            region: regionText, city: cityText, latitude: degrees(lat, limit: 90),
            longitude: degrees(lon, limit: 180))
    }

    // MARK: Lookup

    /// The place of an address in text; nil when it is not a public address or the file has no
    /// place for it.
    public func place(forAddress text: String) -> CityPlace? {
        GeoAddress.parse(text).flatMap { place(for: $0) }
    }

    public func place(for address: GeoAddress) -> CityPlace? {
        switch address {
        case .v4(let a):
            return search(count: count4, starts: starts4, width: 4, places: places4, key: UInt64(a))
        case .v6(let prefix):
            return search(count: count6, starts: starts6, width: 8, places: places6, key: prefix)
        }
    }

    private func search(count: Int, starts: Int, width: Int, places: Int, key: UInt64) -> CityPlace?
    {
        var lo = 0
        var hi = count - 1
        var found = -1
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            guard let start = u(starts + mid * width, width) else { return nil }
            if start <= key {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard found >= 0, let index = u(places + found * 4, 4), index <= UInt64(placeCount) else {
            return nil
        }
        return place(at: Int(index))
    }
}

/// A place for the map: a city when the city file knows the address, else a country.
public struct ResolvedPlace: Equatable, Sendable {
    /// What the map groups by and the table filters by: a country code, or `c` and the city
    /// file's place number.
    public let id: String
    public let countryCode: String
    public let countryName: String
    public let region: String
    public let city: String
    public let longitude: Double
    public let latitude: Double
    public let isCity: Bool

    /// "Frankfurt am Main, Hesse, Germany", or just "Germany".
    public var title: String {
        [city, region, countryName].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
