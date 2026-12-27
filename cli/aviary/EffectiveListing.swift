import AviaryConfig
import AviaryKit

/// The text of `config show --effective` and `--origins`: one line per value of the effective
/// configuration, `key.path: value`, values as JSON. With origins, each line ends with
/// `# BADGE file:line:column`, the values it overrode, and "not applicable" when another key
/// takes its effect away (the origin badges of 4.6).
// Spec is silent on the text form of the effective configuration in the command. One line per
// value keeps every key path and its origin on the same line, which `grep` can find.
enum EffectiveListing {
    /// The lines for `config`, in the order of its tree.
    static func lines(_ config: EffectiveConfig, withOrigins: Bool, homeDirectory: String)
        throws(AviaryError) -> [String]
    {
        var out: [String] = []
        try collect(config.tree, at: KeyPath(), into: &out) { path throws(AviaryError) in
            guard withOrigins, let record = nearestRecord(path, in: config.origins) else {
                return ""
            }
            return try "  # " + describe(record, homeDirectory: homeDirectory)
        }
        return out
    }

    /// Adds a line for every scalar, empty mapping and empty list below `node`. Lists are
    /// listed element by element, `run.network.deny[0]`.
    private static func collect(
        _ node: ConfigNode, at path: KeyPath, into out: inout [String],
        suffix: (KeyPath) throws(AviaryError) -> String
    ) throws(AviaryError) {
        switch node.value {
        case .mapping(let entries) where !entries.isEmpty:
            for entry in entries {
                try collect(
                    entry.value, at: path.appending(key: entry.key), into: &out, suffix: suffix)
            }
        case .sequence(let items) where !items.isEmpty:
            for (index, item) in items.enumerated() {
                try collect(item, at: path.appending(index: index), into: &out, suffix: suffix)
            }
        default:
            out.append("\(path): \(try json(node))" + (try suffix(path)))
        }
    }

    /// The origin record of `path`, or of its nearest parent that has one: the elements of a
    /// replaced list and the keys of an allow rule share the record of the list or the rule.
    private static func nearestRecord(_ path: KeyPath, in origins: EffectiveOrigins)
        -> KeyOrigin?
    {
        var current = path
        while true {
            if let record = origins[current] { return record }
            if current.isRoot { return nil }
            current = current.parent
        }
    }

    private static func describe(_ record: KeyOrigin, homeDirectory: String)
        throws(AviaryError) -> String
    {
        var parts = [origin(record.origin, homeDirectory: homeDirectory)]
        if !record.overridden.isEmpty {
            var replaced: [String] = []
            for value in record.overridden {
                replaced.append(
                    origin(value.origin, homeDirectory: homeDirectory) + " "
                        + (try json(value.value)))
            }
            parts.append("overrides " + replaced.joined(separator: ", "))
        }
        if let notApplicable = record.notApplicable {
            parts.append("\(notApplicable.display) (\(notApplicable.because))")
        }
        return parts.joined(separator: "; ")
    }

    /// The badge, then the file, line and column; the built-in defaults have no file.
    private static func origin(_ origin: ValueOrigin, homeDirectory: String) -> String {
        var text = origin.level == .policyDefault ? "POLICY DEFAULT" : origin.level.badge
        if origin.locked { text += " locked" }
        if origin.mark.file != BuiltInDefaults.file {
            let file = Diagnostic.displayPath(origin.mark.file, homeDirectory: homeDirectory)
            text += " \(file):\(origin.mark.line):\(origin.mark.column)"
        }
        if let profile = origin.profile {
            text += " (profile \(profile.rawValue))"
        }
        return text
    }

    private static func json(_ node: ConfigNode) throws(AviaryError) -> String {
        try CanonicalJSON.string(EffectiveConfig.jsonValue(of: node))
    }
}
