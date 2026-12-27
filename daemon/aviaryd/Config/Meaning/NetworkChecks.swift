import AviaryKit
import Foundation

/// The network checks of the meaning pass:
///
/// - every `run.network.allowPrivate` range lies inside the private ranges:
///   RFC 1918, carrier-grade NAT (100.64.0.0/10) and unique-local (fc00::/7);
/// - allow-rule ids are unique within one rule list;
/// - every path pattern of a rule follows the grammar.
enum NetworkChecks {
    static func check(_ file: MeaningFile) -> [Diagnostic] {
        var out: [Diagnostic] = []
        for block in file.runBlocks {
            out += checkAllowPrivate(block)
        }
        for list in ruleLists(file) { out += checkPathPatterns(list.path, list.node) }
        return out
    }

    /// The rule ids alone: of two rules with one id the later takes the place of the earlier.
    static func checkIDs(_ file: MeaningFile) -> [Diagnostic] {
        ruleLists(file).flatMap { checkRuleIDs($0.path, $0.node) }
    }

    /// Every allow-rule list of the file: `network.allow` of each run block and, in a Project
    /// file, `image.build.network.allow`.
    static func ruleLists(_ file: MeaningFile) -> [(path: KeyPath, node: ConfigNode)] {
        var lists: [(KeyPath, ConfigNode)] = []
        let allow = KeyPath(keys: "network", "allow")
        for block in file.runBlocks {
            if let node = block.node.node(at: allow), node.sequence != nil {
                lists.append((KeyPath(block.path.components + allow.components), node))
            }
        }
        if file.kind == "Project" {
            let path = KeyPath(keys: "image", "build", "network", "allow")
            if let node = file.root.node(at: path), node.sequence != nil {
                lists.append((path, node))
            }
        }
        return lists
    }

    // MARK: allowPrivate

    /// The ranges `allowPrivate` may open. Everything else stays blocked, including
    /// the always-blocked addresses, which none of these contain.
    static let privateRanges: [MeaningCIDR] = [
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "fc00::/7",
    ].compactMap { MeaningCIDR(parsing: $0) }

    private static func checkAllowPrivate(_ block: MeaningFile.RunBlock) -> [Diagnostic] {
        let relative = KeyPath(keys: "network", "allowPrivate")
        guard let items = block.node.node(at: relative)?.sequence else { return [] }
        let listPath = KeyPath(block.path.components + relative.components)
        var out: [Diagnostic] = []
        for (index, item) in items.enumerated() {
            // A value that is not a string is the schema pass's error.
            guard let text = item.string else { continue }
            // A string this check cannot read as a range is reported, never skipped: the schema
            // pattern is wider than a real address (it takes `:::::::/8`), so a value it lets
            // through could otherwise be accepted unchecked.
            guard let range = MeaningCIDR(parsing: text) else {
                out.append(
                    MeaningDiagnostic.make(
                        at: item.mark, path: listPath.appending(index: index),
                        // Quoted with escapes, so a line break in the value shows as \n.
                        problem: "\(text.debugDescription) is not an address range",
                        hint:
                            "write an IPv4 or IPv6 range as address/prefix length, such as "
                            + "10.0.0.0/8 or fd00::/8, with nothing before or after it"))
                continue
            }
            if privateRanges.contains(where: { range.isInside($0) }) { continue }
            out.append(
                MeaningDiagnostic.make(
                    at: item.mark, path: listPath.appending(index: index),
                    problem:
                        "\(MeaningDiagnostic.quoted(text)) is not inside a private range "
                        + "(10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, fc00::/7)",
                    hint:
                        "allowPrivate only opens a range inside those; addresses of the Mac, "
                        + "loopback and link-local stay blocked"))
        }
        return out
    }

    // MARK: Rule ids

    /// Spec is silent on the scope of "unique": an `agents.<id>.run` rule may replace a `run`
    /// rule of the same file by id (levels 4 and 5), so ids are unique within each
    /// rule list, which is one level.
    private static func checkRuleIDs(_ listPath: KeyPath, _ list: ConfigNode) -> [Diagnostic] {
        var first: [String: SourceMark] = [:]
        var out: [Diagnostic] = []
        for (index, rule) in (list.sequence ?? []).enumerated() {
            guard let idNode = rule["id"], let id = idNode.string else { continue }
            if let earlier = first[id] {
                out.append(
                    MeaningDiagnostic.make(
                        at: idNode.mark,
                        path: listPath.appending(index: index).appending(key: "id"),
                        problem: "rule id \(MeaningDiagnostic.quoted(id)) is already used",
                        hint: "give each rule in \(listPath) its own id",
                        related: earlier))
            } else {
                first[id] = idNode.mark
            }
        }
        return out
    }

    // MARK: Path patterns

    private static func checkPathPatterns(_ listPath: KeyPath, _ list: ConfigNode)
        -> [Diagnostic]
    {
        var out: [Diagnostic] = []
        for (index, rule) in (list.sequence ?? []).enumerated() {
            guard let paths = rule["paths"]?.sequence else { continue }
            for (p, item) in paths.enumerated() {
                guard let text = item.string, let reason = pathPatternProblem(text) else {
                    continue
                }
                out.append(
                    MeaningDiagnostic.make(
                        at: item.mark,
                        path: listPath.appending(index: index).appending(key: "paths")
                            .appending(index: p),
                        problem:
                            "\(MeaningDiagnostic.quoted(text)) is not a path pattern: \(reason)",
                        hint: "start with /; use * for one whole segment and ** only at the end"))
            }
        }
        return out
    }

    /// Why `pattern` is not a path pattern, or `nil` when it is one.
    ///
    /// A pattern starts with `/`. Each segment between slashes is a literal without `*` or
    /// white space, or `*` (exactly one segment). `**` (the remainder) may only be the last
    /// segment. Only the last segment may be empty, so `/` and `/api/` are patterns and
    /// `/api//x` is not.
    static func pathPatternProblem(_ pattern: String) -> String? {
        guard pattern.hasPrefix("/") else { return "it must start with /" }
        let segments = pattern.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        for (i, segment) in segments.enumerated() {
            let isLast = i == segments.count - 1
            if segment.contains(where: { $0.isWhitespace }) {
                return "it contains white space"
            }
            switch segment {
            case "*":
                continue
            case "**":
                if !isLast { return "** may only end the pattern" }
            case "":
                if !isLast { return "it has an empty segment (//)" }
            default:
                if segment.contains("*") { return "* must be a whole segment" }
            }
        }
        return nil
    }
}

/// An IPv4 or IPv6 range in prefix form, as the meaning pass reads `allowPrivate`.
///
/// Private to the meaning pass; another task may hold its own range type.
struct MeaningCIDR: Equatable {
    /// 4 bytes for IPv4, 16 for IPv6.
    let address: [UInt8]
    /// The prefix length in bits.
    let prefix: Int

    /// Reads `a.b.c.d/n` or an IPv6 address with `/n`. `nil` for anything else.
    init?(parsing text: String) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let prefix = Int(parts[1]), !parts[1].hasPrefix("+"),
            !parts[1].hasPrefix("-")
        else { return nil }
        let host = String(parts[0])
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            guard (0...32).contains(prefix) else { return nil }
            address = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, host, &v6) == 1 {
            guard (0...128).contains(prefix) else { return nil }
            address = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }
        self.prefix = prefix
    }

    /// True when every address of this range lies in `other`: the same family, a prefix at
    /// least as long, and the same first `other.prefix` bits.
    func isInside(_ other: MeaningCIDR) -> Bool {
        guard address.count == other.address.count, prefix >= other.prefix else { return false }
        var bits = other.prefix
        var i = 0
        while bits > 0 {
            let mask: UInt8 = bits >= 8 ? 0xFF : UInt8(0xFF << (8 - bits) & 0xFF)
            if address[i] & mask != other.address[i] & mask { return false }
            bits -= 8
            i += 1
        }
        return true
    }
}
