import Foundation

/// A position in a configuration file: the file, and the 1-based line and column of the first
/// character of a value or key. Every error of spec 13.7 is reported at one of these.
public struct SourceMark: Sendable, Hashable, Codable, CustomStringConvertible {
    /// Path of the file the mark points into, as the parser was given it.
    public let file: String
    /// 1-based line.
    public let line: Int
    /// 1-based column.
    public let column: Int

    /// A mark at `line` and `column` of `file`.
    public init(file: String, line: Int, column: Int) {
        self.file = file
        self.line = line
        self.column = column
    }

    /// `file:line:column`, the prefix of a diagnostic.
    public var description: String { "\(file):\(line):\(column)" }
}

/// One value of a configuration file, independent of the YAML parser that produced it.
///
/// Every pass of spec 13.7 after the YAML pass works on this tree, so every error can carry the
/// file, line and column of the value it is about. A node is immutable. A mapping keeps its keys
/// in file order, and each key has a mark of its own (`Entry.keyMark`) besides the mark of its
/// value, so "unknown key" errors point at the key and "wrong type" errors at the value.
public struct ConfigNode: Sendable, Equatable {
    /// The content of a node.
    public enum Value: Sendable, Equatable {
        /// YAML `null`, `~` or an empty value.
        case null
        /// A boolean.
        case bool(Bool)
        /// An integer that fits `Int`.
        case int(Int)
        /// A number with a fraction or exponent.
        case float(Double)
        /// A string.
        case string(String)
        /// A sequence, in file order.
        case sequence([ConfigNode])
        /// A mapping, in file order. The YAML pass refuses duplicate keys, so keys are unique.
        case mapping([Entry])
    }

    /// One key and value of a mapping.
    public struct Entry: Sendable, Equatable {
        /// The key text.
        public let key: String
        /// Where the key is written.
        public let keyMark: SourceMark
        /// The value, which carries its own mark.
        public let value: ConfigNode

        /// An entry from a key, the key's mark and the value.
        public init(key: String, keyMark: SourceMark, value: ConfigNode) {
            self.key = key
            self.keyMark = keyMark
            self.value = value
        }
    }

    /// A node found by a key path, with the mark of the key that led to it.
    public struct Located: Sendable, Equatable {
        /// The node.
        public let node: ConfigNode
        /// The mark of the mapping key that names the node. `nil` for the root and for
        /// sequence elements, which have no key.
        public let keyMark: SourceMark?

        /// A found node and the mark of its key, if any.
        public init(node: ConfigNode, keyMark: SourceMark?) {
            self.node = node
            self.keyMark = keyMark
        }

        /// The mark of the value itself.
        public var valueMark: SourceMark { node.mark }
    }

    /// The content.
    public let value: Value
    /// Where the value starts. For a mapping or sequence, the first character of its first item.
    public let mark: SourceMark

    /// A node from its content and the mark of its first character.
    public init(_ value: Value, mark: SourceMark) {
        self.value = value
        self.mark = mark
    }

    // MARK: Typed access

    /// True for a null node.
    public var isNull: Bool {
        if case .null = value { return true }
        return false
    }

    /// The boolean, or `nil` when the node is not a boolean.
    public var bool: Bool? {
        if case .bool(let b) = value { return b }
        return nil
    }

    /// The integer, or `nil` when the node is not an integer.
    public var int: Int? {
        if case .int(let i) = value { return i }
        return nil
    }

    /// The integer as the schema pass reads one: an integer node, or a finite number whose
    /// fraction is zero (`2.0`, `2e0`), as in JSON Schema draft 2020-12. `nil` for anything
    /// else, and for a number too large for `Int` (the YAML pass refuses those anyway).
    ///
    /// Every check that reads an integer setting uses this, so that `2.0` is read as `2`
    /// wherever the schema pass accepts it as an integer.
    public var wholeNumber: Int? {
        switch value {
        case .int(let i): return i
        case .float(let d) where d.isFinite && d.rounded() == d: return Int(exactly: d)
        default: return nil
        }
    }

    /// The number as a double. An integer node converts; anything else gives `nil`.
    public var double: Double? {
        switch value {
        case .float(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    /// The string, or `nil` when the node is not a string.
    public var string: String? {
        if case .string(let s) = value { return s }
        return nil
    }

    /// The elements, or `nil` when the node is not a sequence.
    public var sequence: [ConfigNode]? {
        if case .sequence(let items) = value { return items }
        return nil
    }

    /// The entries in file order, or `nil` when the node is not a mapping.
    public var entries: [Entry]? {
        if case .mapping(let entries) = value { return entries }
        return nil
    }

    /// The keys of a mapping in file order. Empty when the node is not a mapping.
    public var keys: [String] { entries?.map(\.key) ?? [] }

    /// The type name used in "wrong type" messages: `null`, `a boolean`, `an integer`,
    /// `a number`, `a string`, `a sequence` or `a mapping`.
    public var typeDescription: String {
        switch value {
        case .null: return "null"
        case .bool: return "a boolean"
        case .int: return "an integer"
        case .float: return "a number"
        case .string: return "a string"
        case .sequence: return "a sequence"
        case .mapping: return "a mapping"
        }
    }

    /// The entry named `key` when the node is a mapping that has it, else `nil`.
    public func entry(_ key: String) -> Entry? {
        entries?.first { $0.key == key }
    }

    /// The value of the entry named `key`, or `nil` when absent or when the node is no mapping.
    public subscript(key: String) -> ConfigNode? { entry(key)?.value }

    /// The element at `index`, or `nil` when out of range or when the node is no sequence.
    public subscript(index index: Int) -> ConfigNode? {
        guard let items = sequence, items.indices.contains(index) else { return nil }
        return items[index]
    }

    // MARK: Lookup by key path

    /// The node at `path` with the mark of its key, or `nil` when any step is missing or meets
    /// the wrong kind of node (a key step on a sequence, an index step on a mapping).
    public func locate(_ path: KeyPath) -> Located? {
        let nearest = locateNearest(path)
        return nearest.matched == path.components.count ? nearest.located : nil
    }

    /// The node at `path`, or `nil` as for `locate`.
    public func node(at path: KeyPath) -> ConfigNode? { locate(path)?.node }

    /// The mark of the value at `path`, or `nil` as for `locate`.
    public func mark(at path: KeyPath) -> SourceMark? { locate(path)?.valueMark }

    /// The deepest node that exists along `path`, and how many components of `path` were
    /// matched to reach it. Use it to place an error about something that is missing, such as a
    /// required key: report it at the mark of the nearest node.
    public func locateNearest(_ path: KeyPath) -> (located: Located, matched: Int) {
        var current = Located(node: self, keyMark: nil)
        var matched = 0
        for component in path.components {
            let next: Located?
            switch component {
            case .key(let name):
                next = current.node.entry(name).map { Located(node: $0.value, keyMark: $0.keyMark) }
            case .index(let i):
                next = current.node[index: i].map { Located(node: $0, keyMark: nil) }
            }
            guard let next else { break }
            current = next
            matched += 1
        }
        return (current, matched)
    }

    /// Visits this node and every node below it, parents before children, mapping entries and
    /// sequence elements in file order. The path of the root is empty.
    public func walk(_ visit: (_ path: KeyPath, _ located: Located) -> Void) {
        walk(path: KeyPath(), keyMark: nil, visit)
    }

    private func walk(path: KeyPath, keyMark: SourceMark?, _ visit: (KeyPath, Located) -> Void) {
        visit(path, Located(node: self, keyMark: keyMark))
        switch value {
        case .mapping(let entries):
            for entry in entries {
                entry.value.walk(
                    path: path.appending(key: entry.key), keyMark: entry.keyMark, visit)
            }
        case .sequence(let items):
            for (i, item) in items.enumerated() {
                item.walk(path: path.appending(index: i), keyMark: nil, visit)
            }
        default:
            break
        }
    }

    /// True when both trees have the same shape, keys in the same order and equal scalars,
    /// whatever their marks. Use it to compare what two parsers or two builders produced.
    public func isEqualIgnoringMarks(to other: ConfigNode) -> Bool {
        switch (value, other.value) {
        case (.null, .null): return true
        case (.bool(let a), .bool(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.float(let a), .float(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.sequence(let a), .sequence(let b)):
            return a.count == b.count && zip(a, b).allSatisfy { $0.isEqualIgnoringMarks(to: $1) }
        case (.mapping(let a), .mapping(let b)):
            return a.count == b.count
                && zip(a, b).allSatisfy {
                    $0.key == $1.key && $0.value.isEqualIgnoringMarks(to: $1.value)
                }
        default: return false
        }
    }
}
