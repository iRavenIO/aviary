import AviaryKit
import Foundation

/// The network values of a policy that the schema takes and that a run or a build refuses later. The gateway's own checks stay the ones that count
/// (`AllowRules`, `GatewayBypass`, `FirewallRanges`, `BuildNetworkPolicy`); this package cannot
/// call them, and `PolicyNetworkAgreementTests` holds the two together.
enum PolicyNetworkChecks {
    /// What a run refuses in `run.network`.
    static func run(_ section: ConfigNode) -> [Diagnostic] {
        let path = KeyPath(keys: "run", "network")
        guard let network = section.node(at: path) else { return [] }
        let rules = network["allow"]?.sequence ?? []
        let bypass = network["tlsPassthrough"]?.sequence ?? []
        var out: [Diagnostic] = []
        for (index, rule) in rules.enumerated() {
            let place = path.appending(key: "allow").appending(index: index)
            out += check(rule, at: place)
            guard let host = rule["host"], let name = host.string, hasLimits(rule),
                let pattern = bypass.compactMap(\.string).first(where: { overlaps(name, $0) })
            else { continue }
            out.append(
                MeaningDiagnostic.make(
                    at: host.mark, path: place.appending(key: "host"),
                    problem: "\(quoted(name)) is in run.network.tlsPassthrough too, as "
                        + "\(quoted(pattern)), so the limits of the rule cannot hold",
                    hint: "take the limits off the rule, or the host out of tlsPassthrough"))
        }
        for (index, item) in bypass.enumerated() {
            guard let text = item.string, isTooWide(text) else { continue }
            out.append(
                MeaningDiagnostic.make(
                    at: item.mark,
                    path: path.appending(key: "tlsPassthrough").appending(index: index),
                    problem: "\(quoted(text)) would turn inspection off for a whole public suffix",
                    hint: "name a base of two labels or more, such as *.example.com"))
        }
        for (index, item) in (network["blockCountries"]?.sequence ?? []).enumerated() {
            guard let code = item.string, !countries.contains(code) else { continue }
            out.append(
                MeaningDiagnostic.make(
                    at: item.mark,
                    path: path.appending(key: "blockCountries").appending(index: index),
                    problem: "\(quoted(code)) is not in the country table",
                    hint: "use a two-letter ISO 3166 code the table knows, such as KP"))
        }
        return out
    }

    /// What an image build refuses in `image.build.network`.
    static func build(_ section: ConfigNode) -> [Diagnostic] {
        let path = KeyPath(keys: "image", "build", "network")
        guard let network = section.node(at: path) else { return [] }
        var out: [Diagnostic] = []
        if let mode = network["mode"], let text = mode.string,
            text != NetworkMode.allowlist.rawValue
        {
            out.append(
                MeaningDiagnostic.make(
                    at: mode.mark, path: path.appending(key: "mode"),
                    problem: "\(quoted(text)) is a mode for runs only",
                    hint: "an image build takes only allowlist; list its hosts in "
                        + "image.build.network.allow"))
        }
        for (index, rule) in (network["allow"]?.sequence ?? []).enumerated() {
            let place = path.appending(key: "allow").appending(index: index)
            out += check(rule, at: place)
            for key in ["credential", "schema"] {
                guard let node = rule[key] else { continue }
                out.append(
                    MeaningDiagnostic.make(
                        at: node.mark, path: place.appending(key: key),
                        problem: "a rule of an image build cannot name a \(key)",
                        hint: "remove \(key) from the rule"))
            }
        }
        return out
    }

    // MARK: One rule, as `AllowRules.gatewayRule` takes it

    /// The limits of `AllowRules`.
    private static let maximumIDLength = 64
    private static let maximumNameLength = 128
    private static let maximumMethods = 16
    private static let maximumPaths = 64
    private static let maximumPathLength = 1024
    private static let maximumRequestBytes = 1 << 30
    private static let defaultRequestBytes = 1024 * 1024
    private static let loopbackPrefix = "mac-loopback-"
    private static let methods: Set<String> = [
        "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS",
    ]

    /// Each part of a rule is judged alone; what the schema refuses is not said again.
    private static func check(_ rule: ConfigNode, at path: KeyPath) -> [Diagnostic] {
        var out: [Diagnostic] = []
        func refuse(_ key: String, _ problem: String, _ hint: String) {
            guard let node = rule[key] else { return }
            out.append(
                MeaningDiagnostic.make(
                    at: node.mark, path: path.appending(key: key), problem: problem, hint: hint))
        }
        for key in ["id", "credential"] {
            if let id = rule[key]?.string, id.utf8.count > maximumIDLength {
                refuse(key, "the \(key) is too long", "use at most \(maximumIDLength) characters")
            }
        }
        if let id = rule["id"]?.string, id.hasPrefix(loopbackPrefix) {
            refuse(
                "id", "the id starts with \(loopbackPrefix)", "Aviary keeps those ids for itself")
        }
        if let host = rule["host"]?.string, !isHost(host) {
            refuse(
                "host", "\(quoted(host)) is not a host name a rule can take",
                "write a lowercase host name, or *. and one of two labels or more; not an address "
                    + "and not localhost")
        }
        if let name = rule["name"]?.string,
            name.isEmpty || name.count > maximumNameLength
                || name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }
                )
        {
            refuse(
                "name", "the name is too long or holds a control character",
                "use 1 to \(maximumNameLength) characters")
        }
        let asked = rule["methods"]?.sequence ?? []
        if asked.count > maximumMethods
            || !asked.compactMap(\.string).allSatisfy(methods.contains)
        {
            refuse(
                "methods", "a method is not known, or there are too many",
                "use \(methods.sorted().joined(separator: ", "))")
        }
        let paths = rule["paths"]?.sequence ?? []
        if paths.count > maximumPaths
            || paths.compactMap(\.string).contains(where: {
                $0.utf8.count > maximumPathLength
                    || $0.unicodeScalars.contains { $0.value <= 0x20 || $0.value == 0x7F }
            })
        {
            refuse(
                "paths",
                "there are too many paths, or one is too long or holds a control character",
                "use at most \(maximumPaths) paths of at most \(maximumPathLength) bytes")
        }
        if let bytes = rule["maxRequestBytes"]?.int, bytes > maximumRequestBytes {
            refuse(
                "maxRequestBytes", "\(bytes) is above the most",
                "use at most \(maximumRequestBytes)")
        }
        return out
    }

    /// A lowercase host name, or `*.` and one of two labels or more (`AllowRules.isValid`).
    static func isHost(_ text: String) -> Bool {
        var host = Substring(text)
        if host.hasPrefix("*.") {
            host = host.dropFirst(2)
            if !host.contains(".") { return false }
        }
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let known = Set("abcdefghijklmnopqrstuvwxyz0123456789-".utf8)
        for label in labels
        where label.isEmpty || label.utf8.count > 63 || label.hasPrefix("-") || label.hasSuffix("-")
            || !label.utf8.allSatisfy(known.contains)
        {
            return false
        }
        // A last label a resolver may read as a number makes the name an address.
        let last = labels.last ?? ""
        let digits = last.hasPrefix("0x") ? last.dropFirst(2) : last
        let numeric = Set((last.hasPrefix("0x") ? "0123456789abcdef" : "0123456789").utf8)
        if digits.utf8.allSatisfy(numeric.contains) { return false }
        return host != "localhost" && !host.hasSuffix(".localhost")
    }

    // MARK: The bypass list, as `GatewayBypass` reads it

    private static func hasLimits(_ rule: ConfigNode) -> Bool {
        ["methods", "paths"].contains { rule[$0]?.sequence?.isEmpty == false }
            || ["credential", "schema"].contains { rule[$0]?.string?.isEmpty == false }
            || rule["websocket"]?.bool == true
            || (rule["maxRequestBytes"]?.int).map { $0 != defaultRequestBytes } == true
    }

    static func isTooWide(_ pattern: String) -> Bool {
        pattern.hasPrefix("*.") && !pattern.dropFirst(2).contains(".")
    }

    /// Whether two patterns can match one name. `*.` matches names below the suffix only.
    static func overlaps(_ a: String, _ b: String) -> Bool {
        let (a, b) = (a.lowercased(), b.lowercased())
        switch (a.hasPrefix("*."), b.hasPrefix("*.")) {
        case (false, false): return a == b
        case (false, true): return a.hasSuffix(b.dropFirst())
        case (true, false): return b.hasSuffix(a.dropFirst())
        case (true, true):
            let (x, y) = (a.dropFirst(), b.dropFirst())
            return x.hasSuffix(y) || y.hasSuffix(x)
        }
    }

    private static func quoted(_ text: String) -> String { MeaningDiagnostic.quoted(text) }

    // MARK: Countries

    /// The codes of the country table (`GeoTable`), without `ZZ`, "unknown".
    static let countries = Set(
        """
        AD AE AF AG AI AL AM AO AQ AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ
        BR BS BT BV BW BY BZ CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM
        DO DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD GE GF GG GH GI GL GM GN GP GQ GR GS
        GT GU GW GY HK HM HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN
        KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ
        MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM
        PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR SS ST SV
        SX SY SZ TC TD TF TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI
        VN VU WF WS XK YE YT ZA ZM ZW
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
