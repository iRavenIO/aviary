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
        // The starts of each list strictly ascend; a table out of order would lose country
        // ranges without a word, so it is refused as corrupt (review 2, L-3).
        guard Self.ascends(b, from: s4, count: n4, width: 4),
            Self.ascends(b, from: s6, count: n6, width: 8)
        else { return nil }
    }

    /// Whether the `count` big-endian numbers of `width` bytes from `from` strictly ascend. The
    /// caller has checked that they lie inside `b`.
    private static func ascends(_ b: [UInt8], from: Int, count: Int, width: Int) -> Bool {
        var previous: UInt64 = 0
        for i in 0..<count {
            let o = from + i * width
            var value: UInt64 = 0
            for k in 0..<width { value = value << 8 | UInt64(b[o + k]) }
            if i > 0, value <= previous { return false }
            previous = value
        }
        return true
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

// MARK: Ranges of countries (plan wave 13, ruling M4)

/// One range of addresses of one country, both ends included. An IPv4 range holds IPv4
/// numbers; an IPv6 range holds 128-bit numbers. The table keeps the top 64 bits of IPv6, so an
/// IPv6 range always covers whole /64 blocks.
public struct GeoRange: Sendable, Equatable, Hashable {
    public enum Family: Sendable, Equatable, Hashable {
        case v4
        case v6
    }

    public let family: Family
    public let first: UInt128
    public let last: UInt128
    /// The ISO 3166 code.
    public let code: String

    public init(family: Family, first: UInt128, last: UInt128, code: String) {
        self.family = family
        self.first = first
        self.last = last
        self.code = code
    }

    /// The first address in the canonical text form.
    public var firstText: String { GeoRange.text(family, first) }
    /// The last address in the canonical text form.
    public var lastText: String { GeoRange.text(family, last) }

    /// An address number in canonical text: dotted IPv4, or RFC 5952 IPv6 as Go's `netip`
    /// writes it (lower case, the first longest run of two or more zero groups as `::`, and an
    /// IPv4-mapped address as `::ffff:a.b.c.d`), so the gateway reads it back unchanged.
    public static func text(_ family: Family, _ value: UInt128) -> String {
        switch family {
        case .v4:
            let a = UInt32(truncatingIfNeeded: value)
            return "\(a >> 24).\((a >> 16) & 0xFF).\((a >> 8) & 0xFF).\(a & 0xFF)"
        case .v6:
            if value >> 32 == 0xFFFF { return "::ffff:" + text(.v4, value & 0xFFFF_FFFF) }
            let groups = (0..<8).map { UInt16(truncatingIfNeeded: value >> UInt128(16 * (7 - $0))) }
            var bestStart = -1
            var bestLength = 1
            var i = 0
            while i < 8 {
                guard groups[i] == 0 else {
                    i += 1
                    continue
                }
                var j = i
                while j < 8, groups[j] == 0 { j += 1 }
                if j - i > bestLength {
                    bestStart = i
                    bestLength = j - i
                }
                i = j
            }
            func hex(_ range: Range<Int>) -> String {
                range.map { String(groups[$0], radix: 16) }.joined(separator: ":")
            }
            guard bestStart >= 0 else { return hex(0..<8) }
            return hex(0..<bestStart) + "::" + hex((bestStart + bestLength)..<8)
        }
    }
}

extension GeoTable {
    /// Whether the table knows the country `code`: one of its codes other than `ZZ`, "unknown".
    public func isKnown(code: String) -> Bool {
        code != "ZZ" && codes.dropFirst().contains(code)
    }

    /// The ranges of the countries `codes`, IPv4 first, each family sorted by address, with
    /// neighbouring entries of one country joined. A code the table does not know gives nothing.
    public func ranges(for codes: Set<String>) -> [GeoRange] {
        var wanted = Set<Int>()
        for (index, code) in self.codes.enumerated() where index > 0 && codes.contains(code) {
            wanted.insert(index)
        }
        guard !wanted.isEmpty else { return [] }
        var out: [GeoRange] = []
        collect(
            .v4, count: count4, index: idx4, wanted: wanted, max: UInt128(UInt32.max), into: &out
        ) { i in value4(at: i).map { UInt128($0) } }
        collect(
            .v6, count: count6, index: idx6, wanted: wanted, max: UInt128.max, into: &out
        ) { i in value6(at: i).map { UInt128($0) << 64 } }
        return out
    }

    private func collect(
        _ family: GeoRange.Family, count: Int, index: Int, wanted: Set<Int>, max: UInt128,
        into out: inout [GeoRange], start: (Int) -> UInt128?
    ) {
        for i in 0..<count {
            let o = index + i
            guard o < bytes.count else { return }
            let code = Int(bytes[o])
            guard wanted.contains(code), let first = start(i) else { continue }
            var last = max
            if i + 1 < count {
                // The next start is above this one in a good table; a bad order gives nothing.
                guard let next = start(i + 1), next > first else { continue }
                last = next - 1
            }
            let name = codes[code]
            if let previous = out.last, previous.family == family, previous.code == name,
                previous.last &+ 1 == first, previous.last != max
            {
                out[out.count - 1] = GeoRange(
                    family: family, first: previous.first, last: last, code: name)
            } else {
                out.append(GeoRange(family: family, first: first, last: last, code: name))
            }
        }
    }
}
