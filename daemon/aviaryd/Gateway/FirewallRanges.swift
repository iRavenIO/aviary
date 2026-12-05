import AviaryKit
import Darwin
import Foundation

/// An address as a number, for the firewall ranges: IPv4 in the low 32 bits, or all 128 bits of
/// IPv6.
struct FirewallAddress: Equatable, Sendable {
    let isV4: Bool
    let value: UInt128

    /// Reads an address in its canonical text only, as the Go side does: no zone, no IPv4-mapped
    /// form, the text `inet_ntop` gives back.
    init?(canonical text: String) {
        guard let parsed = FirewallAddress(any: text), !parsed.isMapped,
            GeoRange.text(parsed.isV4 ? .v4 : .v6, parsed.value) == text
        else { return nil }
        self = parsed
    }

    init(isV4: Bool, value: UInt128) {
        self.isV4 = isV4
        self.value = value
    }

    /// Reads any text form `inet_pton` takes. No zone: the macOS `inet_pton` takes
    /// `fe80::1%en0` and drops the zone, so a `%` is refused here.
    init?(any text: String) {
        guard !text.isEmpty, text.utf8.count <= 45, !text.utf8.contains(0),
            !text.utf8.contains(UInt8(ascii: "%"))
        else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            self.init(isV4: true, value: UInt128(UInt32(bigEndian: v4.s_addr)))
            return
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { return nil }
        let raw = withUnsafeBytes(of: &v6) { Array($0) }
        self.init(isV4: false, value: raw.reduce(UInt128(0)) { $0 << 8 | UInt128($1) })
    }

    /// `::ffff:0:0/96`.
    var isMapped: Bool { !isV4 && value >> 32 == 0xFFFF }

    /// Whether this end lies below `other` in the order of the wire: IPv4 before IPv6.
    func isBelow(_ other: FirewallAddress) -> Bool {
        if isV4 != other.isV4 { return isV4 }
        return value < other.value
    }
}

/// Turns `run.network.blockAddresses` and `run.network.blockCountries` into the ranges
/// av-injector blocks (plan wave 13, rulings M3 to M5): IPv4 first, each family sorted, no two
/// ranges overlap. An address range wins over a country range: the country ranges are cut
/// around the address ranges, so each address has one reason.
public enum FirewallRanges {
    private struct Span {
        var first: UInt128
        var last: UInt128
        var code: String?
    }

    /// The ranges of the run. `table` is read only when a country is blocked. Every refusal is
    /// `configInvalid` with a plain message: a block that cannot be enforced must not pass.
    public static func resolve(
        addresses: [String], countries: [String],
        table: () throws(AviaryError) -> GeoTable
    ) throws(AviaryError) -> [GatewayBlockRange] {
        var cuts4: [Span] = []
        var cuts6: [Span] = []
        for (index, entry) in addresses.enumerated() {
            guard let (isV4, first, last) = parse(entry) else {
                throw AviaryError(
                    .configInvalid,
                    message: "Entry \(index + 1) of run.network.blockAddresses is not an address "
                        + "or a CIDR range.")
            }
            // An IPv4-mapped address reaches the IPv4 host, and av-injector checks it as IPv4,
            // so the mapped part of an IPv6 range is blocked as IPv4 too.
            let mappedFirst: UInt128 = 0xFFFF << 32
            let mappedLast: UInt128 = mappedFirst | 0xFFFF_FFFF
            // A range with an end inside the mapped range cannot be sent as one IPv6 range
            // (review 2, L-2); the save refuses it too (FirewallChecks).
            let mapped = mappedFirst...mappedLast
            if !isV4, mapped.contains(first) || mapped.contains(last) {
                throw AviaryError(
                    .configInvalid,
                    message: "Entry \(index + 1) of run.network.blockAddresses starts or ends "
                        + "inside the IPv4-mapped range ::ffff:0:0/96. Block the IPv4 part as IPv4 "
                        + "addresses, and use an IPv6 range that holds all of ::ffff:0:0/96 or "
                        + "none of it.")
            }
            if isV4 {
                cuts4.append(Span(first: first, last: last))
            } else {
                cuts6.append(Span(first: first, last: last))
                if first <= mappedLast, last >= mappedFirst {
                    cuts4.append(
                        Span(
                            first: max(first, mappedFirst) & 0xFFFF_FFFF,
                            last: min(last, mappedLast) & 0xFFFF_FFFF))
                }
            }
        }
        cuts4 = merged(cuts4)
        cuts6 = merged(cuts6)

        var country4: [Span] = []
        var country6: [Span] = []
        var seen = Set<String>()
        let codes = countries.filter { seen.insert($0).inserted }
        if !codes.isEmpty {
            let table = try table()
            for code in codes where !table.isKnown(code: code) {
                throw AviaryError(
                    .configInvalid,
                    message: "The country code \(code) in run.network.blockCountries is not in "
                        + "the country table (\(table.label)), so it cannot be blocked. Remove it "
                        + "or use a two-letter ISO 3166 code the table knows.")
            }
            // The table's entries never overlap, so the ranges of several countries do not.
            for range in table.ranges(for: Set(codes)) {
                let span = Span(first: range.first, last: range.last, code: range.code)
                if range.family == .v4 { country4.append(span) } else { country6.append(span) }
            }
            country4 = subtract(country4, cuts4)
            country6 = subtract(country6, cuts6)
        }

        let total = cuts4.count + cuts6.count + country4.count + country6.count
        guard total <= GatewayWire.maxBlockRanges else {
            throw AviaryError(
                .configInvalid,
                message: "The blocked countries and addresses of this run make \(total) address "
                    + "ranges, more than the limit maxBlockRanges (\(GatewayWire.maxBlockRanges)). "
                    + "Block fewer countries in run.network.blockCountries.")
        }
        return ranges(cuts4, country4, family: .v4) + ranges(cuts6, country6, family: .v6)
    }

    /// The table at `url`, or a plain refusal that names the blocked countries.
    public static func table(at url: URL, countries: [String]) throws(AviaryError) -> GeoTable {
        let message =
            "The run blocks the countries \(countries.joined(separator: ", ")) "
            + "(run.network.blockCountries), but the country table \(url.path) is missing or "
            + "cannot be read, so the block cannot be enforced. Reinstall Aviary, or set "
            + "run.network.blockCountries to [] to block no country."
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
            let table = GeoTable(data: data)
        else { throw AviaryError(.configInvalid, message: message) }
        return table
    }

    /// An address or a CIDR range as its first and last address. IPv4-mapped IPv6 without a
    /// prefix, or with one of 96 or more, is taken as IPv4. A dotted number with a leading zero
    /// (`010.0.0.1`) is refused: macOS reads it as decimal, other tools as octal (review 2, L-5).
    static func parse(_ entry: String) -> (isV4: Bool, first: UInt128, last: UInt128)? {
        let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2, !hasLeadingZeroPart(parts[0]),
            let address = FirewallAddress(any: String(parts[0]))
        else { return nil }
        let width = address.isV4 ? 32 : 128
        var bits = width
        if parts.count == 2 {
            let text = parts[1]
            guard !text.isEmpty, text.count <= 3, text.allSatisfy(\.isASCII),
                text.allSatisfy(\.isNumber), let n = Int(text), n <= width
            else { return nil }
            bits = n
        }
        if address.isMapped, bits >= 96 {
            let host = 32 - (bits - 96)
            let mask: UInt128 = host == 32 ? 0xFFFF_FFFF : (UInt128(1) << UInt128(host)) - 1
            let v4 = address.value & 0xFFFF_FFFF
            return (true, v4 & ~mask, (v4 & ~mask) | mask)
        }
        let host = width - bits
        let mask: UInt128 = host == 128 ? .max : (UInt128(1) << UInt128(host)) - 1
        let first = address.value & ~mask
        return (address.isV4, first, first | mask)
    }

    /// Whether the dotted part of `host` (after any `:`) has a number with a leading zero.
    static func hasLeadingZeroPart(_ host: Substring) -> Bool {
        guard let tail = host.split(separator: ":", omittingEmptySubsequences: false).last,
            tail.contains(".")
        else { return false }
        return tail.split(separator: ".", omittingEmptySubsequences: false).contains {
            $0.count > 1 && $0.hasPrefix("0")
        }
    }

    /// Sorted, with overlapping and touching spans joined.
    private static func merged(_ spans: [Span]) -> [Span] {
        var out: [Span] = []
        for span in spans.sorted(by: { $0.first < $1.first }) {
            if let last = out.last, last.last == .max || span.first <= last.last + 1 {
                out[out.count - 1].last = max(last.last, span.last)
            } else {
                out.append(span)
            }
        }
        return out
    }

    /// `ranges` without the parts `cuts` hold. Both are sorted and have no overlap.
    private static func subtract(_ ranges: [Span], _ cuts: [Span]) -> [Span] {
        guard !cuts.isEmpty else { return ranges }
        var out: [Span] = []
        var j = 0
        for range in ranges {
            var start = range.first
            while j < cuts.count, cuts[j].last < start { j += 1 }
            var k = j
            var covered = false
            while k < cuts.count, cuts[k].first <= range.last {
                if cuts[k].first > start {
                    out.append(Span(first: start, last: cuts[k].first - 1, code: range.code))
                }
                if cuts[k].last >= range.last {
                    covered = true
                    break
                }
                start = cuts[k].last + 1
                k += 1
            }
            if !covered { out.append(Span(first: start, last: range.last, code: range.code)) }
        }
        return out
    }

    /// The address and country spans of one family as wire ranges, sorted by address.
    private static func ranges(
        _ cuts: [Span], _ countries: [Span], family: GeoRange.Family
    ) -> [GatewayBlockRange] {
        (cuts + countries).sorted { $0.first < $1.first }.map { span in
            GatewayBlockRange(
                from: GeoRange.text(family, span.first), to: GeoRange.text(family, span.last),
                reason: span.code == nil ? .address : .country, country: span.code)
        }
    }
}
