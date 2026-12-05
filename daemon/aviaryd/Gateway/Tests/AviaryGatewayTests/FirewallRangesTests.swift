import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryGateway

/// The firewall ranges of a run (plan wave 13): how they are made, framed and sent.
@Suite(.serialized) struct FirewallRangesTests {
    private static func be(_ value: UInt64, _ width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> UInt64(8 * (width - 1 - $0))) }
    }

    /// 8.0.0.0/8 US, 20.0.0.0 and up DE; 2001:db8::/32 US. Every other address unknown.
    static var tinyTable: GeoTable {
        var out = Array("AVGI".utf8) + [1] + Array("2026-12 ".utf8)
        let codes = ["ZZ", "US", "DE"]
        let v4: [(UInt64, UInt8)] = [(0, 0), (0x0800_0000, 1), (0x0900_0000, 0), (0x1400_0000, 2)]
        let v6: [(UInt64, UInt8)] = [
            (0, 0), (0x2001_0DB8_0000_0000, 1), (0x2001_0DB9_0000_0000, 0),
        ]
        out += be(UInt64(codes.count), 2)
        for code in codes { out += Array(code.utf8) }
        out += be(UInt64(v4.count), 4) + be(UInt64(v6.count), 4)
        for entry in v4 { out += be(entry.0, 4) }
        out += v4.map { $0.1 }
        for entry in v6 { out += be(entry.0, 8) }
        out += v6.map { $0.1 }
        return GeoTable(data: Data(out))!
    }

    private static func noTable() throws(AviaryError) -> GeoTable {
        throw AviaryError(.internal, message: "the table was read")
    }

    private static func text(_ ranges: [GatewayBlockRange]) -> [String] {
        ranges.map { "\($0.from)-\($0.to) \($0.country ?? $0.reason.rawValue)" }
    }

    /// The frame the Go side reads from the shared fixture, byte for byte.
    @Test func fixtureBytesMatchTheGoSide() throws {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.appendPathComponent("tests/fixtures/gateway/block-ranges.json")
        let want = try Data(contentsOf: url)
        let message = GatewayBlockRanges(
            part: 1, parts: 1, total: 4,
            ranges: [
                GatewayBlockRange(from: "1.2.3.0", to: "1.2.3.255", reason: .address),
                GatewayBlockRange(
                    from: "175.45.176.0", to: "175.45.179.255", reason: .country, country: "KP"),
                GatewayBlockRange(
                    from: "2001:db8::", to: "2001:db8:ffff:ffff:ffff:ffff:ffff:ffff",
                    reason: .address),
                GatewayBlockRange(
                    from: "2400:fd00::", to: "2400:fd00:ffff:ffff:ffff:ffff:ffff:ffff",
                    reason: .country, country: "KP"),
            ])
        let frame = try GatewayWire.frame(.blockRanges(message)).bytes
        #expect(Array(frame.dropFirst(4)) == Array(want))
    }

    @Test func reasonWordsMatchTheGoSide() {
        #expect(GatewayBlockReason.address.rawValue == "firewall-address")
        #expect(GatewayBlockReason.country.rawValue == "firewall-country")
        #expect(GatewayBlockReason.parse(record: "firewall-address")! == (.address, nil))
        #expect(GatewayBlockReason.parse(record: "firewall-country: KP")! == (.country, "KP"))
        for text in ["firewall-country", "firewall-country: kp", "firewall-country: KPX", "x"] {
            #expect(GatewayBlockReason.parse(record: text) == nil, "\(text)")
        }
    }

    @Test func partsChunkAtTheFrameLimit() throws {
        let one = GatewayBlockRange(from: "1.0.0.0", to: "1.0.0.0", reason: .address)
        #expect(try GatewayBlockRanges.parts([]).isEmpty)
        let parts = try GatewayBlockRanges.parts(Array(repeating: one, count: 4097))
        #expect(parts.map(\.ranges.count) == [4096, 1])
        #expect(
            parts.map(\.part) == [1, 2] && parts.allSatisfy { $0.parts == 2 && $0.total == 4097 })
        #expect {
            _ = try GatewayBlockRanges.parts(
                Array(repeating: one, count: GatewayWire.maxBlockRanges + 1))
        } throws: { "\($0)".contains("maxBlockRanges") }
    }

    /// The daemon refuses what av-injector would refuse, before it sends it.
    @Test func controlCheckRefusesBadRanges() {
        let good = GatewayBlockRange(from: "1.0.0.0", to: "1.0.0.255", reason: .address)
        let bad: [String: GatewayBlockRanges] = [
            "no ranges": .init(part: 1, parts: 1, total: 1, ranges: []),
            "part 0": .init(part: 0, parts: 1, total: 1, ranges: [good]),
            "part above parts": .init(part: 2, parts: 1, total: 1, ranges: [good]),
            "total 0": .init(part: 1, parts: 1, total: 0, ranges: [good]),
            "from above to": .init(
                part: 1, parts: 1, total: 1,
                ranges: [.init(from: "1.0.0.9", to: "1.0.0.1", reason: .address)]),
            "two families": .init(
                part: 1, parts: 1, total: 1,
                ranges: [.init(from: "1.0.0.0", to: "2001:db8::", reason: .address)]),
            "mapped": .init(
                part: 1, parts: 1, total: 1,
                ranges: [.init(from: "::ffff:1.0.0.0", to: "::ffff:1.0.0.9", reason: .address)]),
            "not canonical": .init(
                part: 1, parts: 1, total: 1,
                ranges: [.init(from: "2001:DB8::", to: "2001:db8::1", reason: .address)]),
            "leading zero": .init(
                part: 1, parts: 1, total: 1,
                ranges: [.init(from: "01.0.0.0", to: "1.0.0.1", reason: .address)]),
            "zone": .init(
                part: 1, parts: 1, total: 1,
                ranges: [.init(from: "fe80::1%en0", to: "fe80::2", reason: .address)]),
            "country without code": .init(
                part: 1, parts: 1, total: 1,
                ranges: [.init(from: "1.0.0.0", to: "1.0.0.1", reason: .country)]),
            "country lower case": .init(
                part: 1, parts: 1, total: 1,
                ranges: [.init(from: "1.0.0.0", to: "1.0.0.1", reason: .country, country: "kp")]),
            "address with code": .init(
                part: 1, parts: 1, total: 1,
                ranges: [.init(from: "1.0.0.0", to: "1.0.0.1", reason: .address, country: "KP")]),
            "unsorted": .init(
                part: 1, parts: 1, total: 2,
                ranges: [.init(from: "2.0.0.0", to: "2.0.0.1", reason: .address), good]),
            "overlapping": .init(
                part: 1, parts: 1, total: 2,
                ranges: [good, .init(from: "1.0.0.255", to: "1.0.1.0", reason: .address)]),
            "v6 before v4": .init(
                part: 1, parts: 1, total: 2,
                ranges: [.init(from: "2001:db8::", to: "2001:db8::1", reason: .address), good]),
            "over the frame limit": .init(
                part: 1, parts: 1, total: 4097,
                ranges: (0...4096).map {
                    let a = "1.\($0 >> 8).\($0 & 255).0"
                    return .init(from: a, to: a, reason: .address)
                }),
        ]
        for (name, message) in bad {
            #expect(throws: GatewayWireError.self, "\(name)") {
                _ = try GatewayWire.frame(.blockRanges(message))
            }
        }
    }

    @Test func addressesNeedNoTable() throws {
        let ranges = try FirewallRanges.resolve(
            addresses: ["1.0.0.5", "1.0.1.0/24", "1.0.0.0/24", "2001:db8::/48"], countries: [],
            table: Self.noTable)
        #expect(
            Self.text(ranges) == [
                "1.0.0.0-1.0.1.255 firewall-address",
                "2001:db8::-2001:db8:0:ffff:ffff:ffff:ffff:ffff firewall-address",
            ])
        #expect(
            try FirewallRanges.resolve(addresses: [], countries: [], table: Self.noTable).isEmpty)
    }

    /// An address range wins: the country range is cut around it, so no address has two
    /// reasons and the list stays sorted without overlap.
    @Test func addressRangesCutCountryRanges() throws {
        let ranges = try FirewallRanges.resolve(
            addresses: ["8.1.0.0/16", "2001:db8:5::/48"], countries: ["US", "US"],
            table: { Self.tinyTable })
        #expect(
            Self.text(ranges) == [
                "8.0.0.0-8.0.255.255 US",
                "8.1.0.0-8.1.255.255 firewall-address",
                "8.2.0.0-8.255.255.255 US",
                "2001:db8::-2001:db8:4:ffff:ffff:ffff:ffff:ffff US",
                "2001:db8:5::-2001:db8:5:ffff:ffff:ffff:ffff:ffff firewall-address",
                "2001:db8:6::-2001:db8:ffff:ffff:ffff:ffff:ffff:ffff US",
            ])
        // What the daemon makes, av-injector takes.
        for part in try GatewayBlockRanges.parts(ranges) {
            _ = try GatewayWire.frame(.blockRanges(part))
        }
        // A cut that covers a whole country range leaves nothing of it.
        let covered = try FirewallRanges.resolve(
            addresses: ["8.0.0.0/7"], countries: ["US"], table: { Self.tinyTable })
        #expect(
            Self.text(covered) == [
                "8.0.0.0-9.255.255.255 firewall-address",
                "2001:db8::-2001:db8:ffff:ffff:ffff:ffff:ffff:ffff US",
            ])
    }

    /// av-injector checks an IPv4-mapped address as IPv4, so a mapped entry blocks IPv4.
    @Test func mappedEntriesBlockIPv4() throws {
        let ranges = try FirewallRanges.resolve(
            addresses: ["::ffff:1.2.3.0/120", "::ffff:5.6.7.8", "::/64"], countries: [],
            table: Self.noTable)
        #expect(
            Self.text(ranges) == [
                "0.0.0.0-255.255.255.255 firewall-address",
                "::-::ffff:ffff:ffff:ffff firewall-address",
            ])
        let only = try FirewallRanges.resolve(
            addresses: ["::ffff:1.2.3.0/120"], countries: [], table: Self.noTable)
        #expect(Self.text(only) == ["1.2.3.0-1.2.3.255 firewall-address"])
    }

    @Test func refusesWhatCannotBeEnforced() {
        for entry in ["1.2.3.4/33", "example.com", "1.2.3.4/", "/8", "1.2.3.4/+8", "fe80::1%en0"] {
            #expect(throws: AviaryError.self, "\(entry)") {
                _ = try FirewallRanges.resolve(
                    addresses: [entry], countries: [], table: Self.noTable)
            }
        }
        #expect {
            _ = try FirewallRanges.resolve(
                addresses: [], countries: ["FR"], table: { Self.tinyTable })
        } throws: { ($0 as? AviaryError)?.message.contains("FR") == true }
        #expect {
            _ = try FirewallRanges.resolve(
                addresses: [], countries: ["ZZ"], table: { Self.tinyTable })
        } throws: { ($0 as? AviaryError)?.code == .configInvalid }
        let many = (0...GatewayWire.maxBlockRanges).map {
            "10.\(($0 >> 15) & 255).\(($0 >> 7) & 255).\(($0 & 127) * 2)"
        }
        #expect {
            _ = try FirewallRanges.resolve(addresses: many, countries: [], table: Self.noTable)
        } throws: { ($0 as? AviaryError)?.message.contains("maxBlockRanges") == true }
    }

    /// Review 2, L-2 and L-5: a range with an end inside ::ffff:0:0/96 fails with a plain
    /// message, not a wire error; a dotted number with a leading zero is refused.
    @Test func refusesMappedEdgesAndLeadingZeros() throws {
        for entry in ["::/80", "::ffff:0:0/95", "::ffff:0:0/94"] {
            #expect(throws: AviaryError.self, "\(entry)") {
                _ = try FirewallRanges.resolve(
                    addresses: [entry], countries: [], table: Self.noTable)
            }
            #expect {
                _ = try FirewallRanges.resolve(
                    addresses: [entry], countries: [], table: Self.noTable)
            } throws: {
                let error = $0 as? AviaryError
                return error?.code == .configInvalid
                    && error?.message.contains("IPv4-mapped") == true
            }
        }
        for entry in ["010.0.0.1", "0177.0.0.1", "10.0.0.01/32", "::ffff:010.0.0.1", "1.02.3.4"] {
            #expect(throws: AviaryError.self, "\(entry)") {
                _ = try FirewallRanges.resolve(
                    addresses: [entry], countries: [], table: Self.noTable)
            }
        }
        // Each range that goes out passes the control check, so no wire error is left.
        let fine = try FirewallRanges.resolve(
            addresses: ["::/96", "::/64", "0.0.0.0", "10.0.0.0/8", "::ffff:0:0/96"],
            countries: [], table: Self.noTable)
        for part in try GatewayBlockRanges.parts(fine) {
            _ = try GatewayWire.frame(.blockRanges(part))
        }
    }

    /// A missing or unreadable table fails the start when a country is blocked.
    @Test func missingOrBadTableIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-fw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let missing = folder.appendingPathComponent("geoip.bin")
        #expect {
            _ = try FirewallRanges.resolve(
                addresses: [], countries: ["KP"],
                table: { () throws(AviaryError) -> GeoTable in
                    try FirewallRanges.table(at: missing, countries: ["KP"])
                })
        } throws: {
            let error = $0 as? AviaryError
            return error?.code == .configInvalid && error?.message.contains("KP") == true
                && error?.message.contains("missing") == true
        }
        try Data("not a table".utf8).write(to: missing)
        #expect(throws: AviaryError.self) {
            _ = try FirewallRanges.table(at: missing, countries: ["KP"])
        }
    }

    /// The injector gets its config, every part in order, then the start.
    @Test func injectorGetsThePartsBeforeTheStart() async throws {
        let fake = try FakeGateway()
        var plan = fake.plan()
        plan.blockRanges = (0..<5000).map {
            let a = "1.\($0 >> 8).\($0 & 255).0"
            return GatewayBlockRange(from: a, to: a, reason: .address)
        }
        let (gateway, vm) = try await fake.start(plan)
        defer { close(vm) }
        await gateway.stop()
        let parts = try GatewayBlockRanges.parts(plan.blockRanges)
        #expect(parts.count == 2)
        let want =
            try [GatewayControl.injectorConfig(plan.injectorConfig)]
            + parts.map { GatewayControl.blockRanges($0) }
            + [.start(plan.start), .stop(reason: nil)]
        #expect(
            fake.contents(.injector, "control")
                == (try want.flatMap { try GatewayWire.frame($0).bytes }))
        // The other helpers never see the ranges.
        #expect(
            fake.contents(.proxy, "control")
                == (try [GatewayControl.start(plan.start), .stop(reason: nil)].flatMap {
                    try GatewayWire.frame($0).bytes
                }))
    }
}
