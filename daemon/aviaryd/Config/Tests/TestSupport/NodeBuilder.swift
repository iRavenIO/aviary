import Foundation

@testable import AviaryConfig

/// Builds `ConfigNode` trees in tests, without a YAML parser.
///
/// Two ways: by hand with given marks (`NodeBuilder.string("x", at: NodeBuilder.mark(3, 9))`),
/// or from JSON text, where every node gets a synthetic mark.
enum NodeBuilder {
    /// The file name used by marks that do not name one.
    static let defaultFile = "/test/config.yaml"

    /// A mark at `line` and `column` of `file`.
    static func mark(_ line: Int, _ column: Int, file: String = defaultFile) -> SourceMark {
        SourceMark(file: file, line: line, column: column)
    }

    /// A null node.
    static func null(at mark: SourceMark = mark(1, 1)) -> ConfigNode {
        ConfigNode(.null, mark: mark)
    }
    /// A boolean node.
    static func bool(_ v: Bool, at mark: SourceMark = mark(1, 1)) -> ConfigNode {
        ConfigNode(.bool(v), mark: mark)
    }
    /// An integer node.
    static func int(_ v: Int, at mark: SourceMark = mark(1, 1)) -> ConfigNode {
        ConfigNode(.int(v), mark: mark)
    }
    /// A float node.
    static func float(_ v: Double, at mark: SourceMark = mark(1, 1)) -> ConfigNode {
        ConfigNode(.float(v), mark: mark)
    }
    /// A string node.
    static func string(_ v: String, at mark: SourceMark = mark(1, 1)) -> ConfigNode {
        ConfigNode(.string(v), mark: mark)
    }
    /// A sequence node. Its own mark defaults to the mark of its first element.
    static func sequence(_ items: [ConfigNode], at mark: SourceMark? = nil) -> ConfigNode {
        ConfigNode(.sequence(items), mark: mark ?? items.first?.mark ?? Self.mark(1, 1))
    }
    /// A mapping entry. The key mark defaults to column 1 of the value's line.
    static func entry(_ key: String, _ value: ConfigNode, keyAt: SourceMark? = nil)
        -> ConfigNode.Entry
    {
        ConfigNode.Entry(
            key: key, keyMark: keyAt ?? mark(value.mark.line, 1, file: value.mark.file),
            value: value)
    }
    /// A mapping node. Its own mark defaults to the key mark of its first entry.
    static func mapping(_ entries: [ConfigNode.Entry], at mark: SourceMark? = nil) -> ConfigNode {
        ConfigNode(.mapping(entries), mark: mark ?? entries.first?.keyMark ?? Self.mark(1, 1))
    }

    /// Builds a tree from JSON text. Marks are synthetic: nodes are numbered in reading order,
    /// the n-th node gets line n, a key gets column 1 and a value column 1 plus its depth times
    /// two. Keys come out sorted by name, because Foundation's JSON reader does not keep file
    /// order; use the hand builders when order matters.
    static func json(_ text: String, file: String = defaultFile) throws -> ConfigNode {
        let object = try JSONSerialization.jsonObject(
            with: Data(text.utf8), options: [.fragmentsAllowed])
        var counter = 0
        func build(_ any: Any, depth: Int) -> ConfigNode {
            counter += 1
            let m = mark(counter, 1 + depth * 2, file: file)
            switch any {
            case let dict as [String: Any]:
                var entries: [ConfigNode.Entry] = []
                for key in dict.keys.sorted() {
                    counter += 1
                    let keyMark = mark(counter, 1 + depth * 2, file: file)
                    entries.append(
                        .init(
                            key: key, keyMark: keyMark, value: build(dict[key]!, depth: depth + 1)))
                }
                return ConfigNode(.mapping(entries), mark: m)
            case let array as [Any]:
                return ConfigNode(.sequence(array.map { build($0, depth: depth + 1) }), mark: m)
            case let string as String:
                return ConfigNode(.string(string), mark: m)
            case is NSNull:
                return ConfigNode(.null, mark: m)
            case let number as NSNumber:
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    return ConfigNode(.bool(number.boolValue), mark: m)
                }
                if CFNumberIsFloatType(number) {
                    return ConfigNode(.float(number.doubleValue), mark: m)
                }
                return ConfigNode(.int(number.intValue), mark: m)
            default:
                preconditionFailure("unsupported JSON value \(any)")
            }
        }
        return build(object, depth: 0)
    }
}
