import AviaryKit
import Foundation

/// The checks of the firewall keys (amendment C42, rulings M3 and M4 of M5 wave 13) that the
/// schema cannot express:
///
/// - `run.network.blockAddresses`: at most `maxAddresses` entries; each a real IPv4 or IPv6
///   address, or one with `/prefix` where the prefix length fits the family. A zone id
///   (`fe80::1%en0`) is refused. Host bits under the prefix are allowed and kept as written:
///   nothing is normalised. A part of an IPv4 address with a leading zero (`010.0.0.1`) is
///   refused: macOS reads it as decimal, other tools as octal, so the meaning is unclear (review
///   2, L-5). An IPv6 range that starts or ends inside the IPv4-mapped range `::ffff:0:0/96`
///   without lying wholly inside it (`::/80`) is refused: av-injector checks a mapped address
///   as IPv4, so such a range cannot be sent as one IPv6 range (review 2, L-2).
/// - `run.network.blockCountries`: at most `maxCountries` entries; each two letters A to Z.
///   Whether the country table knows a code is checked by the daemon, not here.
public enum FirewallChecks {
    /// The most addresses and ranges one list may hold (ruling M3).
    public static let maxAddresses = 256
    /// The most country codes one list may hold.
    public static let maxCountries = 250

    /// The paths of the keys inside a `run` block.
    static let addressesRelative = KeyPath(keys: "network", "blockAddresses")
    static let countriesRelative = KeyPath(keys: "network", "blockCountries")

    // MARK: Entries

    /// The plain problem of one `blockAddresses` entry with its hint, or `nil` when it is an
    /// address or a range.
    public static func addressProblem(_ text: String) -> (problem: String, hint: String)? {
        let shown = text.debugDescription
        let hint =
            "write an address such as 203.0.113.7 or 2001:db8::1, or a range such as "
            + "203.0.113.0/24, with nothing before or after it"
        if text.contains("%") {
            return (
                "\(shown) has a zone id (the part after %)",
                "remove the zone id; a blocked address holds no interface name"
            )
        }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else {
            return ("\(shown) is not an address or an address range", hint)
        }
        let host = String(parts[0])
        if hasLeadingZeroPart(host) {
            return (
                "\(shown) has a part of an IPv4 address with a leading zero, which some tools read "
                    + "as octal",
                "write each part of the IPv4 address without leading zeros, such as 10.0.0.1"
            )
        }
        let bits: Int
        if isIPv4(host) {
            bits = 32
        } else if isIPv6(host) {
            bits = 128
        } else {
            return ("\(shown) is not an address or an address range", hint)
        }
        guard parts.count == 2 else { return nil }
        let prefix = parts[1]
        guard !prefix.isEmpty, prefix.count <= 3, prefix.allSatisfy({ ("0"..."9").contains($0) }),
            let length = Int(prefix), length <= bits
        else {
            return (
                "\(shown) has the prefix length \(String(prefix).debugDescription); an "
                    + (bits == 32 ? "IPv4" : "IPv6") + " range takes 0 to \(bits)",
                "write the prefix length as a whole number from 0 to \(bits)"
            )
        }
        guard prefix == "0" || !prefix.hasPrefix("0") else {
            return (
                "\(shown) has a prefix length with a leading zero",
                "write the prefix length without leading zeros"
            )
        }
        if bits == 128, cutsTheMappedRange(host, length: length) {
            return (
                "\(shown) starts or ends inside the IPv4-mapped range ::ffff:0:0/96, which Aviary "
                    + "checks as IPv4",
                "block the IPv4 part as IPv4 addresses, and use an IPv6 range that holds all of "
                    + "::ffff:0:0/96 or none of it"
            )
        }
        return nil
    }

    /// Whether the last part of `host` after any `:` is dotted and one of its numbers has a
    /// leading zero.
    public static func hasLeadingZeroPart(_ host: String) -> Bool {
        guard let tail = host.split(separator: ":", omittingEmptySubsequences: false).last,
            tail.contains(".")
        else { return false }
        return tail.split(separator: ".", omittingEmptySubsequences: false).contains {
            $0.count > 1 && $0.hasPrefix("0")
        }
    }

    /// Whether the IPv6 range `host/length` has an end inside `::ffff:0:0/96` and does not lie
    /// wholly inside it. A range wholly inside it is IPv4 (`::ffff:203.0.113.0/120`).
    public static func cutsTheMappedRange(_ host: String, length: Int) -> Bool {
        var address = in6_addr()
        guard (0...128).contains(length), inet_pton(AF_INET6, host, &address) == 1 else {
            return false
        }
        let raw = withUnsafeBytes(of: &address) { Array($0) }
        let value = raw.reduce(UInt128(0)) { $0 << 8 | UInt128($1) }
        let hostBits = 128 - length
        let mask: UInt128 = hostBits == 128 ? .max : (UInt128(1) << UInt128(hostBits)) - 1
        let first = value & ~mask
        let last = first | mask
        let mappedFirst: UInt128 = 0xFFFF << 32
        let mappedLast: UInt128 = mappedFirst | 0xFFFF_FFFF
        let inside = { (v: UInt128) in v >= mappedFirst && v <= mappedLast }
        if inside(first), inside(last) { return false }
        return inside(first) || inside(last)
    }

    /// The plain problem of one `blockCountries` entry with its hint, or `nil` when it is two
    /// letters A to Z.
    public static func countryProblem(_ text: String) -> (problem: String, hint: String)? {
        let letters = text.unicodeScalars
        if letters.count == 2, letters.allSatisfy({ ("A"..."Z").contains($0) }) { return nil }
        return (
            "\(text.debugDescription) is not a country code of two upper-case letters",
            "write the ISO 3166 code of the country, such as KP"
        )
    }

    static func isIPv4(_ text: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1
    }

    public static func isIPv6(_ text: String) -> Bool {
        var address = in6_addr()
        return inet_pton(AF_INET6, text, &address) == 1
    }

    // MARK: Lists

    static func check(_ file: MeaningFile) -> [Diagnostic] {
        var out: [Diagnostic] = []
        for block in file.runBlocks {
            if let node = block.node.node(at: addressesRelative) {
                out += checkAddresses(
                    KeyPath(block.path.components + addressesRelative.components), node)
            }
            if let node = block.node.node(at: countriesRelative) {
                out += checkCountries(
                    KeyPath(block.path.components + countriesRelative.components), node)
            }
        }
        return out
    }

    /// Every finding for the `blockAddresses` list `node` at `listPath`. A value of the wrong
    /// shape is skipped: the schema pass reports it.
    static func checkAddresses(_ listPath: KeyPath, _ node: ConfigNode) -> [Diagnostic] {
        checkList(
            listPath, node, max: maxAddresses, noun: "addresses and ranges",
            entry: addressProblem)
    }

    /// Every finding for the `blockCountries` list `node` at `listPath`.
    static func checkCountries(_ listPath: KeyPath, _ node: ConfigNode) -> [Diagnostic] {
        checkList(listPath, node, max: maxCountries, noun: "countries", entry: countryProblem)
    }

    private static func checkList(
        _ listPath: KeyPath, _ node: ConfigNode, max: Int, noun: String,
        entry: (String) -> (problem: String, hint: String)?
    ) -> [Diagnostic] {
        guard let items = node.sequence else { return [] }
        var out: [Diagnostic] = []
        if items.count > max {
            out.append(
                MeaningDiagnostic.make(
                    at: node.mark, path: listPath,
                    problem: "\(items.count) \(noun) are listed; at most \(max) are allowed",
                    hint: "remove entries until \(max) or fewer are left"))
        }
        for (index, item) in items.enumerated() {
            guard let text = item.string, let found = entry(text) else { continue }
            out.append(
                MeaningDiagnostic.make(
                    at: item.mark, path: listPath.appending(index: index),
                    problem: found.problem, hint: found.hint))
        }
        return out
    }
}
