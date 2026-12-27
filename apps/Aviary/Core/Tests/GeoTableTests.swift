import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Builds a table in the format of `tools/geo/README.md`, from a few entries.
enum TinyGeo {
    static func be(_ value: UInt64, _ width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * (width - 1 - $0))) }
    }

    static func table(
        codes: [String] = ["ZZ", "US", "DE"], v4: [(UInt32, UInt8)], v6: [(UInt64, UInt8)]
    ) -> Data {
        var out = Array("AVGI".utf8) + [1] + Array("2026-12 ".utf8)
        out += be(UInt64(codes.count), 2)
        for code in codes { out += Array(code.utf8) }
        out += be(UInt64(v4.count), 4) + be(UInt64(v6.count), 4)
        for entry in v4 { out += be(UInt64(entry.0), 4) }
        out += v4.map { $0.1 }
        for entry in v6 { out += be(entry.0, 8) }
        out += v6.map { $0.1 }
        return Data(out)
    }

    /// 0.0.0.0 unknown; 8.0.0.0 US; 9.0.0.0 unknown; 20.0.0.0 DE.
    /// ::/0 unknown; 2001:db8:: US; 2001:db9:: unknown; 2a00:: DE.
    static var standard: Data {
        table(
            v4: [(0, 0), (0x0800_0000, 1), (0x0900_0000, 0), (0x1400_0000, 2)],
            v6: [
                (0, 0), (0x2001_0DB8_0000_0000, 1), (0x2001_0DB9_0000_0000, 0),
                (0x2A00_0000_0000_0000, 2),
            ])
    }

    static func resource(_ path: String) throws -> Data {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }  // Tests, Core, Aviary
        url.appendPathComponent("DesignSystem/Colors.xcassets/\(path)")
        return try Data(contentsOf: url)
    }
}

@Suite struct GeoTableTests {
    private func tiny() throws -> GeoTable { try #require(GeoTable(data: TinyGeo.standard)) }

    @Test func readsATinyTable() throws {
        let table = try tiny()
        #expect(table.codes == ["ZZ", "US", "DE"] && table.label == "2026-12")
        #expect(table.country(forAddress: "8.8.8.8") == "US")
        #expect(table.country(forAddress: "8.255.255.255") == "US")
        #expect(table.country(forAddress: "9.0.0.1") == nil)
        #expect(table.country(forAddress: "20.1.2.3") == "DE")
        #expect(table.country(forAddress: "200.1.2.3") == "DE")
        #expect(table.country(forAddress: "2001:db8::1") == "US")
        #expect(table.country(forAddress: "2001:db8:0:1::1") == "US")
        #expect(table.country(forAddress: "2001:db9::1") == nil)
        #expect(table.country(forAddress: "2a00:1450::1") == "DE")
    }

    @Test func addressesNoCountryOwnsGiveNothing() throws {
        let table = try tiny()
        for address in [
            "0.0.0.0", "255.255.255.255", "10.0.0.1", "127.0.0.1", "169.254.1.1", "172.16.0.1",
            "172.31.255.255", "192.168.1.1", "100.64.0.1", "224.0.0.1", "::", "::1", "fe80::1",
            "fc00::1", "fd12::1", "ff02::1",
        ] {
            #expect(table.country(forAddress: address) == nil, "\(address)")
        }
        // Just outside a private range is a public address.
        #expect(table.country(forAddress: "172.32.0.1") == "DE")
        #expect(table.country(forAddress: "100.128.0.1") == "DE")
    }

    @Test func anIPv4AddressInsideIPv6IsLookedUpAsIPv4() throws {
        let table = try tiny()
        #expect(table.country(forAddress: "::ffff:8.8.8.8") == "US")
        #expect(table.country(forAddress: "::ffff:10.0.0.1") == nil)
    }

    @Test func badTextIsRefusedWithoutCrashing() throws {
        let table = try tiny()
        let bad = [
            "", " ", "garbage", "8.8.8", "8.8.8.8.8", "256.1.1.1", "8.8.8.8/24", "8.8.8.8:443",
            "1.2.3.4 ", "[::1]", "fe80::1%en0", "2001:db8:::1", "1::2::3", "\u{0}", "８.８.８.８",
            String(repeating: "1", count: 1000), "0x8.0x8.0x8.0x8", "-1.1.1.1",
        ]
        for text in bad { #expect(table.country(forAddress: text) == nil, "\(text)") }
    }

    @Test func aTableThatIsCutShortOrWrongIsRefused() {
        let good = TinyGeo.standard
        #expect(GeoTable(data: Data()) == nil)
        for cut in [1, 3, 5, 13, 20, 40, good.count - 1] {
            #expect(GeoTable(data: good.prefix(good.count - cut)) == nil, "cut \(cut)")
        }
        #expect(GeoTable(data: good + [0]) == nil)
        var wrongMagic = good
        wrongMagic[0] = 0x58
        #expect(GeoTable(data: wrongMagic) == nil)
        var wrongVersion = good
        wrongVersion[4] = 2
        #expect(GeoTable(data: wrongVersion) == nil)
        // A count that is bigger than the data.
        var bigCount = good
        for i in 0..<4 { bigCount[Int(15 + 2 * 3 + 2 - 4) + i] = 0xFF }
        #expect(GeoTable(data: bigCount) == nil)
    }

    @Test func aTableThatDoesNotStartAtZeroIsRefused() {
        let data = TinyGeo.table(v4: [(5, 0)], v6: [(0, 0)])
        #expect(GeoTable(data: data) == nil)
    }

    @Test func damagedTablesNeverCrashALookup() throws {
        let good = TinyGeo.standard
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var data = good
            for _ in 0..<3 {
                data[Int.random(in: 0..<data.count, using: &generator)] = UInt8.random(
                    in: 0...255, using: &generator)
            }
            if let table = GeoTable(data: data) {
                for address in ["8.8.8.8", "1.2.3.4", "2001:db8::1", "2a00::1", "9.9.9.9"] {
                    _ = table.country(forAddress: address)
                }
            }
        }
    }

    // MARK: The real resources

    @Test func theRealTableKnowsWellKnownAddresses() throws {
        let table = try #require(GeoTable(data: TinyGeo.resource("GeoIP.dataset/geoip.bin")))
        #expect(table.country(forAddress: "8.8.8.8") == "US")
        #expect(table.country(forAddress: "1.1.1.1") != nil)
        #expect(table.country(forAddress: "2620:fe::fe") == "US")
        #expect(table.country(forAddress: "::ffff:8.8.8.8") == "US")
        for address in [
            "0.0.0.0", "255.255.255.255", "::", "::1", "10.0.0.1", "192.168.0.10", "not an address",
        ] {
            #expect(table.country(forAddress: address) == nil, "\(address)")
        }
        #expect(table.codes.count > 200 && table.label.hasPrefix("20"))
    }

    @Test func theRealTableCutShortIsRefused() throws {
        let data = try TinyGeo.resource("GeoIP.dataset/geoip.bin")
        #expect(GeoTable(data: data.prefix(data.count / 2)) == nil)
        #expect(GeoTable(data: data.prefix(data.count - 1)) == nil)
    }

    @Test func theRealMapNamesEveryCountryTheTableCanGive() throws {
        let table = try #require(GeoTable(data: TinyGeo.resource("GeoIP.dataset/geoip.bin")))
        let map = try #require(GeoMap(data: TinyGeo.resource("GeoMap.dataset/geomap.bin")))
        #expect(map.places["US"]?.name == "United States of America")
        #expect(map.rings.count > 50)
        for code in table.codes where code != "ZZ" {
            #expect(map.places[code] != nil, "no place for \(code)")
        }
        for place in map.places.values {
            #expect(abs(place.longitude) <= 180 && abs(place.latitude) <= 90)
        }
        let sizes = [
            try TinyGeo.resource("GeoIP.dataset/geoip.bin").count,
            try TinyGeo.resource("GeoMap.dataset/geomap.bin").count,
        ]
        #expect(sizes.reduce(0, +) < 5_000_000)
    }

    @Test func aMapThatIsCutShortIsRefused() throws {
        let data = try TinyGeo.resource("GeoMap.dataset/geomap.bin")
        #expect(GeoMap(data: Data()) == nil)
        #expect(GeoMap(data: data.prefix(data.count - 1)) == nil)
        #expect(GeoMap(data: data.prefix(100)) == nil)
        #expect(GeoMap(data: data + [0]) == nil)
    }
}
