import AviaryConfig
import AviaryKit
import Foundation

/// One line of `aviary config keys`: a key of class policy or preference.
struct ConfigKeyEntry: Encodable, Equatable {
    var path: String
    var group: String
    var keyClass: String
    var defaultValue: String?
    var allowedValues: [String]?
    var minimum: Int?
    var maximum: Int?
    var listRule: String?
    var source: String
    var locked: Bool

    /// The words of the table line.
    var line: String {
        var parts = [path, keyClass, "default: " + (defaultValue ?? "none")]
        if let allowedValues {
            parts.append("allowed: " + allowedValues.joined(separator: ", "))
        } else if minimum != nil || maximum != nil {
            let low = minimum.map(String.init) ?? ".."
            let high = maximum.map(String.init) ?? ".."
            parts.append("allowed: \(low) to \(high)")
        }
        if let listRule { parts.append("list: " + listRule) }
        parts.append("source: " + source + (locked ? " (locked)" : ""))
        return parts.joined(separator: "  ")
    }
}

/// Joins the daemon-free key rows with the schema's class, default and list rule.
enum ConfigKeyListing {
    static func entries(rows: [ConfigKeyRow], builtIn: [String: String] = [:]) -> [ConfigKeyEntry] {
        var info: [String: ConfigKeyInfo] = [:]
        for item in ConfigKeyTable.keys(for: .global) + ConfigKeyTable.keys(for: .project) {
            info[item.path] = info[item.path] ?? item
        }
        let ordered = rows.enumerated().sorted {
            let (left, right) = ($0.element.group, $1.element.group)
            if left == right { return $0.offset < $1.offset }
            return groupOrder(left, rows) < groupOrder(right, rows)
        }
        return ordered.map { _, row in
            let key = info[row.path]
            return ConfigKeyEntry(
                path: row.path, group: row.group, keyClass: key?.policyClass?.rawValue ?? "",
                defaultValue: builtIn[row.path] ?? key?.defaultValue.flatMap(text(of:)),
                allowedValues: row.limits?.choices, minimum: row.limits?.minimum,
                maximum: row.limits?.maximum, listRule: key?.merge?.rawValue,
                source: label(row.source), locked: row.locked)
        }
    }

    private static func groupOrder(_ group: String, _ rows: [ConfigKeyRow]) -> Int {
        rows.firstIndex { $0.group == group } ?? 0
    }

    static func label(_ source: ConfigKeySource) -> String {
        switch source {
        case .default: return "DEFAULT"
        case .policyDefault: return "POLICY DEFAULT"
        case .global: return "GLOBAL"
        case .project: return "PROJECT"
        case .policy: return "POLICY"
        }
    }

    private static func text(of value: JSONValue) -> String? {
        switch value {
        case .null, .object: return nil
        case .bool(let flag): return flag ? "true" : "false"
        case .number(let number):
            return number == number.rounded() ? String(Int(number)) : String(number)
        case .string(let word): return word
        case .array(let items):
            return "[" + items.compactMap(text(of:)).joined(separator: ", ") + "]"
        }
    }
}

/// The built-in lists of `BuiltInLists`, as `aviary config keys --built-in` prints them.
struct BuiltInListing: Encodable, Equatable {
    struct Exclude: Encodable, Equatable {
        var pattern: String
        var exceptions: [String]
        var onlyWithAuthToken: Bool
    }

    var protectedPatterns: [String]
    var excludes: [Exclude]
    var vmLocalFolders: [String]
    var blockedCountries: [String]

    static var current: BuiltInListing {
        BuiltInListing(
            protectedPatterns: BuiltInLists.protectedDefaults.map(\.pattern),
            excludes: BuiltInLists.excludes.map {
                Exclude(
                    pattern: $0.pattern, exceptions: $0.exceptions,
                    onlyWithAuthToken: $0.onlyWithAuthToken)
            },
            vmLocalFolders: BuiltInLists.vmLocal, blockedCountries: BuiltInLists.blockedCountries)
    }

    /// The lines of the table: a heading per list, then one entry per line.
    var lines: [String] {
        func block(_ title: String, _ items: [String]) -> [String] {
            [title] + items.map { "  " + $0 }
        }
        let excluded = excludes.map { item -> String in
            var line = item.pattern
            if !item.exceptions.isEmpty {
                line += " (except " + item.exceptions.joined(separator: ", ") + ")"
            }
            if item.onlyWithAuthToken { line += " (only with an auth token)" }
            return line
        }
        return block("Protected patterns", protectedPatterns) + [""]
            + block("Excluded files", excluded) + [""]
            + block("VM-local folders", vmLocalFolders) + [""]
            + block("Blocked countries", blockedCountries)
    }
}
