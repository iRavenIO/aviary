import AviaryKit
import Foundation

// The formats of the files Aviary writes for an agent. Each function knows
// a format and never an agent: the path of the file, the names in it and the marks come from the
// caller. Joining with a file that is there already is the guest's work, since only the guest sees
// that file (`guest/linux/internal/filejoin`).

/// One value of an entry in a JSON or TOML file.
enum AgentFileValue: Equatable {
    case text(String)
    case list([String])
    /// Names with a text each, in the order they are written.
    case names([(key: String, text: String)])

    static func == (a: AgentFileValue, b: AgentFileValue) -> Bool {
        switch (a, b) {
        case (.text(let x), .text(let y)): return x == y
        case (.list(let x), .list(let y)): return x == y
        case (.names(let x), .names(let y)):
            return x.map(\.key) == y.map(\.key) && x.map(\.text) == y.map(\.text)
        default: return false
        }
    }
}

enum AgentFileFormat {
    /// The entries of one object or table, in the order they are written.
    typealias Entries = [(key: String, value: AgentFileValue)]

    // MARK: JSON

    /// The JSON object `entries` with no space and no line break.
    static func jsonObject(_ entries: Entries) -> String {
        let members = entries.map { entry -> String in
            switch entry.value {
            case .text(let text): return "\(quoted(entry.key)):\(quoted(text))"
            case .list(let list):
                return "\(quoted(entry.key)):[\(list.map(quoted).joined(separator: ","))]"
            case .names(let names):
                let members = names.map { "\(quoted($0.key)):\(quoted($0.text))" }
                return "\(quoted(entry.key)):{\(members.joined(separator: ","))}"
            }
        }
        return "{\(members.joined(separator: ","))}"
    }

    /// A JSON file that holds `entries` below the keys of `path`, one inside the other.
    static func json(at path: [String], _ entries: Entries) -> [UInt8] {
        let opened = path.map { "{\(quoted($0)):" }.joined()
        let closed = String(repeating: "}", count: path.count)
        return Array((opened + jsonObject(entries) + closed + "\n").utf8)
    }

    /// A JSON file with sorted keys and a final newline, so the same input gives the same bytes.
    /// Nil when `object` holds a value JSON does not have.
    static func sortedJSON(_ object: [String: Any]) -> [UInt8]? {
        guard JSONSerialization.isValidJSONObject(object),
            // Foundation's order (case-insensitive first): readers take the object, not its order.
            let data = try? JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return Array(data) + [0x0A]
    }

    // MARK: TOML

    /// A TOML file that holds one table with `entries`, named by `path`.
    static func toml(at path: [String], _ entries: Entries) -> [UInt8] {
        var lines = ["[\(path.map(tomlKey).joined(separator: "."))]"]
        for entry in entries {
            switch entry.value {
            case .text(let text): lines.append("\(tomlKey(entry.key)) = \(quoted(text))")
            case .list(let list):
                lines.append(
                    "\(tomlKey(entry.key)) = [\(list.map(quoted).joined(separator: ", "))]")
            case .names(let names):
                let members = names.map { "\(tomlKey($0.key)) = \(quoted($0.text))" }
                lines.append("\(tomlKey(entry.key)) = { \(members.joined(separator: ", ")) }")
            }
        }
        return Array((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// A bare key where TOML allows one, else a quoted key.
    private static func tomlKey(_ key: String) -> String {
        let bare = key.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                return true
            default: return false
            }
        }
        return bare && !key.isEmpty ? key : quoted(key)
    }

    // MARK: Text

    /// A block of a Markdown file between two marks with `name`, so the guest finds and replaces it
    /// in a file that is there. Nil when `lines` hold a mark of the same name, which would end the
    /// block early.
    static func markdownBlock(_ name: String, _ lines: [String]) -> [UInt8]? {
        let marks = ["<!-- \(name) -->", "<!-- /\(name) -->"]
        guard !lines.contains(where: { line in marks.contains { line.contains($0) } }) else {
            return nil
        }
        return Array((([marks[0]] + lines + [marks[1]]).joined(separator: "\n") + "\n").utf8)
    }

    /// `text` in quotes, as JSON and TOML both read it: the escapes used are the ones they share.
    private static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{00}"..."\u{1F}", "\u{7F}":
                out += "\\u" + String(format: "%04X", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
