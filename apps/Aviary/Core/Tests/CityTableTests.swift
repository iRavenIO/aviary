import Foundation
import Testing

@testable import AviaryAppCore

/// Builds a city file in the format of `tools/geo/README.md`, from a few places and ranges.
enum TinyCity {
    struct Place {
        var country: String
        var region: String = ""
        var city: String = ""
        var lat: Int32? = nil
        var lon: Int32? = nil
    }

    static func be(_ value: UInt64, _ width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * (width - 1 - $0))) }
    }

    /// Place 0 is unknown. Each range entry is (start, place number).
    static func file(
        places: [Place], v4: [(UInt32, UInt32)], v6: [(UInt64, UInt32)],
        regionOffsetOverride: [Int: UInt32] = [:]
    ) -> Data {
        var pool: [UInt8] = [0]
        var offsets: [String: UInt32] = ["": 0]
        func intern(_ text: String) -> UInt32 {
            if let at = offsets[text] { return at }
            let at = UInt32(pool.count)
            pool.append(UInt8(text.utf8.count))
            pool += Array(text.utf8)
            offsets[text] = at
            return at
        }
        var records: [UInt8] = []
        let all = [Place(country: "ZZ")] + places
        for (i, p) in all.enumerated() {
            let region = regionOffsetOverride[i] ?? intern(p.region)
            records += Array(p.country.utf8) + be(UInt64(region), 4) + be(UInt64(intern(p.city)), 4)
            records += be(UInt64(UInt32(bitPattern: p.lat ?? Int32.min)), 4)
            records += be(UInt64(UInt32(bitPattern: p.lon ?? Int32.min)), 4)
        }
        var out = Array("AVGC".utf8) + [1] + Array("2026-12 ".utf8)
        out += be(UInt64(all.count), 4) + be(UInt64(pool.count), 4)
        out += be(UInt64(v4.count), 4) + be(UInt64(v6.count), 4)
        out += records + pool
        for e in v4 { out += be(UInt64(e.0), 4) }
        for e in v4 { out += be(UInt64(e.1), 4) }
        for e in v6 { out += be(e.0, 8) }
        for e in v6 { out += be(UInt64(e.1), 4) }
        return Data(out)
    }

    static let frankfurt = Place(
        country: "DE", region: "Hesse", city: "Frankfurt am Main", lat: 501_109, lon: 86_821)
    static let sanDiego = Place(
        country: "US", region: "California", city: "San Diego", lat: 327_349, lon: -1_170_970)
    static let noCoordinates = Place(country: "DE", region: "Bavaria")

    /// 8.0.0.0 San Diego, 9.0.0.0 unknown, 20.0.0.0 Frankfurt, 30.0.0.0 Bavaria (no point),
    /// 40.0.0.0 San Diego again. v6: 2001:db8:: Frankfurt, 2001:db9:: unknown.
    static var standard: Data {
        file(
            places: [frankfurt, sanDiego, noCoordinates],
            v4: [
                (0, 0), (0x0800_0000, 2), (0x0900_0000, 0), (0x1400_0000, 1), (0x1E00_0000, 3),
                (0x2800_0000, 2),
            ],
            v6: [(0, 0), (0x2001_0DB8_0000_0000, 1), (0x2001_0DB9_0000_0000, 0)])
    }
}

@Suite struct CityTableTests {
    private func tiny() throws -> CityTable { try #require(CityTable(data: TinyCity.standard)) }

    @Test func readsAndLooksUpCities() throws {
        let table = try tiny()
        #expect(table.label == "2026-12" && table.placeCount == 4)
        let frankfurt = table.place(forAddress: "20.1.2.3")
        #expect(frankfurt?.city == "Frankfurt am Main" && frankfurt?.region == "Hesse")
        #expect(frankfurt?.country == "DE" && frankfurt?.latitude == 50.1109)
        #expect(frankfurt?.longitude == 8.6821)
        let sanDiego = table.place(forAddress: "8.8.8.8")
        #expect(sanDiego?.city == "San Diego" && sanDiego?.longitude == -117.097)
        #expect(table.place(forAddress: "45.0.0.1")?.city == "San Diego")
        #expect(table.place(forAddress: "9.1.1.1") == nil)
        #expect(table.place(forAddress: "2001:db8::5")?.city == "Frankfurt am Main")
        #expect(table.place(forAddress: "2001:db9::5") == nil)
        #expect(table.place(forAddress: "::ffff:20.1.2.3")?.city == "Frankfurt am Main")
    }

    @Test func aPlaceWithNoPointHasNoCoordinates() throws {
        let place = try #require(try tiny().place(forAddress: "30.0.0.9"))
        #expect(place.country == "DE" && place.region == "Bavaria" && place.city == "")
        #expect(place.latitude == nil && place.longitude == nil)
    }

    @Test func addressesNoOneOwnsAndBadTextGiveNothing() throws {
        let table = try tiny()
        for text in [
            "10.0.0.1", "127.0.0.1", "0.0.0.0", "255.255.255.255", "::1", "::", "fe80::1",
            "garbage",
            "", "1.2.3", "８.８.８.８", "8.8.8.8:443",
        ] {
            #expect(table.place(forAddress: text) == nil, "\(text)")
        }
    }

    @Test func aFileThatIsCutShortOrOffInSizeIsRefused() {
        let good = TinyCity.standard
        #expect(CityTable(data: Data()) == nil)
        for cut in 1..<good.count where cut % 7 == 0 || cut < 40 {
            #expect(CityTable(data: good.prefix(cut)) == nil, "kept \(cut)")
        }
        #expect(CityTable(data: good.prefix(good.count - 1)) == nil)
        #expect(CityTable(data: good + [0]) == nil)
    }

    @Test func aWrongHeaderIsRefused() {
        var wrongMagic = TinyCity.standard
        wrongMagic[1] = 0x58
        #expect(CityTable(data: wrongMagic) == nil)
        var wrongVersion = TinyCity.standard
        wrongVersion[4] = 9
        #expect(CityTable(data: wrongVersion) == nil)
        // Counts bigger than the file, in each of the four header fields.
        for field in [13, 17, 21, 25] {
            var big = TinyCity.standard
            for i in 0..<4 { big[field + i] = 0xFF }
            #expect(CityTable(data: big) == nil, "field \(field)")
        }
    }

    @Test func aFileWhoseListsDoNotStartAtZeroIsRefused() {
        let data = TinyCity.file(
            places: [TinyCity.frankfurt], v4: [(5, 1)], v6: [(0, 0)])
        #expect(CityTable(data: data) == nil)
        let noV6 = TinyCity.file(places: [TinyCity.frankfurt], v4: [(0, 0)], v6: [(7, 0)])
        #expect(CityTable(data: noV6) == nil)
    }

    @Test func badOffsetsGiveNothingAndNeverCrash() throws {
        // A place whose region string points past the pool.
        let badString = TinyCity.file(
            places: [TinyCity.frankfurt], v4: [(0, 0), (0x1400_0000, 1)],
            v6: [(0, 0)], regionOffsetOverride: [1: 0x00FF_FFFF])
        let table = try #require(CityTable(data: badString))
        #expect(table.place(forAddress: "20.1.2.3") == nil)
        // A range entry that names a place that does not exist.
        let badPlace = TinyCity.file(
            places: [TinyCity.frankfurt], v4: [(0, 0), (0x1400_0000, 99)], v6: [(0, 0)])
        let other = try #require(CityTable(data: badPlace))
        #expect(other.place(forAddress: "20.1.2.3") == nil)
        #expect(
            other.place(at: 99) == nil && other.place(at: -1) == nil && other.place(at: 0) == nil)
    }

    @Test func damagedFilesNeverCrashALookup() {
        let good = TinyCity.standard
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<400 {
            var data = good
            for _ in 0..<3 {
                data[Int.random(in: 0..<data.count, using: &generator)] = UInt8.random(
                    in: 0...255, using: &generator)
            }
            if let table = CityTable(data: data) {
                for address in ["8.8.8.8", "20.1.2.3", "30.0.0.1", "2001:db8::1", "9.9.9.9"] {
                    _ = table.place(forAddress: address)
                }
            }
        }
    }

    @Test func aSliceOfBiggerDataIsRead() throws {
        let padded = Data([1, 2, 3]) + TinyCity.standard
        let slice = padded.dropFirst(3)
        #expect(CityTable(data: slice)?.place(forAddress: "20.1.2.3")?.city == "Frankfurt am Main")
    }

    // MARK: The real file, when `make geo-data` has made it

    private static var realURL: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("Resources/geocity.bin")
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: CityTableTests.realURL.path)))
    func theRealFileKnowsWellKnownAddresses() throws {
        let data = try Data(contentsOf: Self.realURL, options: .alwaysMapped)
        let table = try #require(CityTable(data: data))
        #expect(table.label.hasPrefix("20") && table.placeCount > 100_000)
        let google = try #require(table.place(forAddress: "8.8.8.8"))
        #expect(google.country == "US" && google.latitude != nil)
        for address in ["0.0.0.0", "10.0.0.1", "::1", "garbage"] {
            #expect(table.place(forAddress: address) == nil)
        }
        #expect(CityTable(data: data.prefix(data.count / 2)) == nil)
    }
}
