import Foundation
import Testing

@testable import AviaryKit

/// The country ranges the daemon's firewall takes from the country table (plan wave 13).
struct GeoRangeTests {
    private static func be(_ value: UInt64, _ width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * (width - 1 - $0))) }
    }

    private static func table(
        codes: [String] = ["ZZ", "US", "DE"], v4: [(UInt32, UInt8)], v6: [(UInt64, UInt8)]
    ) -> GeoTable? {
        var out = Array("AVGI".utf8) + [1] + Array("2026-12 ".utf8)
        out += be(UInt64(codes.count), 2)
        for code in codes { out += Array(code.utf8) }
        out += be(UInt64(v4.count), 4) + be(UInt64(v6.count), 4)
        for entry in v4 { out += be(UInt64(entry.0), 4) }
        out += v4.map { $0.1 }
        for entry in v6 { out += be(entry.0, 8) }
        out += v6.map { $0.1 }
        return GeoTable(data: Data(out))
    }

    /// 0.0.0.0 unknown; 8.0.0.0 US; 9.0.0.0 US; 10.0.0.0 unknown; 20.0.0.0 DE.
    /// :: unknown; 2001:db8:: US; 2001:db9:: unknown; 2a00:: DE.
    private func tiny() throws -> GeoTable {
        try #require(
            Self.table(
                v4: [
                    (0, 0), (0x0800_0000, 1), (0x0900_0000, 1), (0x0A00_0000, 0), (0x1400_0000, 2),
                ],
                v6: [
                    (0, 0), (0x2001_0DB8_0000_0000, 1), (0x2001_0DB9_0000_0000, 0),
                    (0x2A00_0000_0000_0000, 2),
                ]))
    }

    /// A table whose starts do not strictly ascend is refused as corrupt, in either list
    /// (review 2, L-3); the same entries in order load.
    @Test func refusesStartsOutOfOrder() {
        let v4: [(UInt32, UInt8)] = [(0, 0), (0x0800_0000, 1), (0x1400_0000, 2)]
        let v6: [(UInt64, UInt8)] = [
            (0, 0), (0x2001_0DB8_0000_0000, 1), (0x2A00_0000_0000_0000, 2),
        ]
        #expect(Self.table(v4: v4, v6: v6) != nil)
        #expect(Self.table(v4: [v4[0], v4[2], v4[1]], v6: v6) == nil)
        #expect(Self.table(v4: v4, v6: [v6[0], v6[2], v6[1]]) == nil)
        #expect(Self.table(v4: [v4[0], v4[1], v4[1], v4[2]], v6: v6) == nil)
        #expect(Self.table(v4: v4, v6: [v6[0], v6[1], v6[1], v6[2]]) == nil)
    }

    @Test func knowsOnlyRealCodes() throws {
        let table = try tiny()
        #expect(table.isKnown(code: "US") && table.isKnown(code: "DE"))
        #expect(
            !table.isKnown(code: "ZZ") && !table.isKnown(code: "FR") && !table.isKnown(code: ""))
        #expect(!table.isKnown(code: "us"))
    }

    @Test func rangesJoinNeighboursAndRunToTheEnd() throws {
        let table = try tiny()
        let us = table.ranges(for: ["US"]).map { "\($0.firstText)-\($0.lastText) \($0.code)" }
        #expect(
            us == [
                "8.0.0.0-9.255.255.255 US",
                "2001:db8::-2001:db8:ffff:ffff:ffff:ffff:ffff:ffff US",
            ])
        let both = table.ranges(for: ["US", "DE"]).map { "\($0.firstText)-\($0.lastText)" }
        #expect(
            both == [
                "8.0.0.0-9.255.255.255", "20.0.0.0-255.255.255.255",
                "2001:db8::-2001:db8:ffff:ffff:ffff:ffff:ffff:ffff",
                "2a00::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff",
            ])
        #expect(table.ranges(for: []).isEmpty)
        #expect(table.ranges(for: ["ZZ"]).isEmpty)
        #expect(table.ranges(for: ["FR"]).isEmpty)
    }

    /// The text is the one Go's net/netip writes, which the av-injector side requires.
    @Test func textIsGoCanonical() {
        let v6: [(UInt128, String)] = [
            (0, "::"),
            (1, "::1"),
            (UInt128(1) << 112, "1::"),
            ((UInt128(0x2001_0DB8) << 96) | 1, "2001:db8::1"),
            ((UInt128(1) << 112) | (UInt128(1) << 64) | 1, "1:0:0:1::1"),
            ((UInt128(1) << 112) | (UInt128(1) << 64) | (UInt128(1) << 48) | 1, "1::1:1:0:0:1"),
            (
                (UInt128(1) << 112) | (UInt128(1) << 80) | (UInt128(1) << 48) | (UInt128(1) << 16),
                "1:0:1:0:1:0:1:0"
            ),
            ((UInt128(0xFFFF) << 32) | 0x0102_0304, "::ffff:1.2.3.4"),
            (0x0102_0304, "::102:304"),
            (.max, "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"),
        ]
        for (value, text) in v6 {
            #expect(GeoRange.text(.v6, value) == text)
        }
        #expect(GeoRange.text(.v4, 0) == "0.0.0.0")
        #expect(GeoRange.text(.v4, 0xFFFF_FFFF) == "255.255.255.255")
        #expect(GeoRange.text(.v4, 0xAF2D_B209) == "175.45.178.9")
    }

    /// The table the app ships: North Korea's ranges hold its known address block.
    @Test func realTableHoldsNorthKorea() throws {
        var url = URL(fileURLWithPath: #filePath)
        // Up five: the file, AviaryKitTests, Tests, AviaryKit, shared.
        for _ in 0..<5 { url.deleteLastPathComponent() }
        url.appendPathComponent("apps/Aviary/DesignSystem/Colors.xcassets/GeoIP.dataset/geoip.bin")
        let table = try #require(GeoTable(data: try Data(contentsOf: url)))
        #expect(table.isKnown(code: "KP"))
        let ranges = table.ranges(for: ["KP"])
        #expect(!ranges.isEmpty && ranges.allSatisfy { $0.code == "KP" })
        // Every range's ends look up as KP, and the address after a range's end does not.
        for range in ranges {
            #expect(table.country(forAddress: range.firstText) == "KP", "\(range.firstText)")
            #expect(table.country(forAddress: range.lastText) == "KP", "\(range.lastText)")
            if range.family == .v4, range.last < 0xFFFF_FFFF {
                #expect(table.country(forAddress: GeoRange.text(.v4, range.last + 1)) != "KP")
            }
        }
        for (a, b) in zip(ranges, ranges.dropFirst()) where a.family == b.family {
            #expect(a.last < b.first)
        }
    }
}
