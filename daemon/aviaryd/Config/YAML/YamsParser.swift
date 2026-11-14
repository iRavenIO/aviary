import AviaryKit
import Foundation
import Yams

/// The `DocumentParser` of Aviary: pass 1 of spec 13.7 on Yams (plan task 26).
///
/// It runs `YAMLPass` and throws `AviaryError.configInvalid` with every diagnostic of the pass
/// when the file is invalid. Scalars are read by the YAML 1.2 core schema only (see
/// `CoreSchema`), never by Yams's default resolver, which follows YAML 1.1 and reads `no`, `off`
/// and `0755` as a boolean and an octal number.
public struct YamsParser: DocumentParser {
    public init() {}

    public func parse(_ data: Data, fileURL: URL) throws -> ConfigDocument {
        switch YAMLPass.run(data, fileURL: fileURL) {
        case .document(let document): return document
        case .invalid(let diagnostics): throw AviaryError.configInvalid(diagnostics)
        }
    }

    /// The diagnostics of a text that could not become a tree.
    struct Failure: Error {
        let diagnostics: [Diagnostic]
    }

    /// The tree of `text` (already checked for size, encoding, anchors and depth), or every
    /// problem found on the way.
    static func buildTree(text: String, file: String) -> Result<ConfigNode, Failure> {
        let resolver: Resolver
        do {
            // Every untagged plain scalar resolves to `CoreSchema.plainTag`, so the tree builder
            // can tell `12` (resolved by the core schema) from `"12"` and `!!str 12` (strings).
            resolver = try Resolver.basic.appending(Tag.Name(rawValue: CoreSchema.plainTag), "^")
        } catch {
            return .failure(
                Failure(diagnostics: [
                    Diagnostic(
                        filePath: file, line: 1, column: 1, keyPath: "",
                        problem: "the YAML reader could not be set up: \(error)",
                        hint: nil)
                ]))
        }
        let parser: Parser
        let root: Node?
        do {
            parser = try Parser(yaml: text, resolver: resolver, encoding: .utf8)
            root = try parser.singleRoot()
        } catch {
            return .failure(Failure(diagnostics: yamsDiagnostics(error, text: text, file: file)))
        }
        // Yams holds anchors weakly from the nodes; the parser keeps them alive while the tree
        // builder asks each node for its anchor.
        return withExtendedLifetime(parser) {
            guard let root else {
                return .success(ConfigNode(.null, mark: SourceMark(file: file, line: 1, column: 1)))
            }
            var builder = TreeBuilder(file: file)
            let node = builder.convert(root, path: KeyPath(), depth: 0)
            if builder.diagnostics.isEmpty {
                return .success(node)
            }
            return .failure(Failure(diagnostics: builder.diagnostics.sorted(by: diagnosticOrder)))
        }
    }

    static func diagnosticOrder(_ a: Diagnostic, _ b: Diagnostic) -> Bool {
        (a.line, a.column, a.keyPath, a.problem) < (b.line, b.column, b.keyPath, b.problem)
    }

    // MARK: Yams errors

    /// Diagnostics for an error Yams threw while reading `text`.
    static func yamsDiagnostics(_ error: any Error, text: String, file: String) -> [Diagnostic] {
        let syntaxHint = "check the indentation, quoting and punctuation at this point"
        func syntax(_ context: YamlError.Context?, _ problem: String, _ mark: Mark) -> Diagnostic {
            var message = "YAML syntax error: \(problem)"
            if let context {
                message += ", \(context.text) (line \(context.mark.line))"
            }
            return Diagnostic(
                filePath: file, line: mark.line, column: mark.column, keyPath: "",
                problem: message, hint: syntaxHint)
        }
        guard let yamlError = error as? YamlError else {
            return [
                Diagnostic(
                    filePath: file, line: 1, column: 1, keyPath: "",
                    problem: "the YAML reader failed: \(error)", hint: nil)
            ]
        }
        switch yamlError {
        case .reader(let problem, let offset, let value, _):
            var line = 1
            var column = 1
            if let offset,
                let index = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex)
            {
                (line, column) = YAMLPass.position(after: text[..<index].unicodeScalars)
            }
            var message = "the text has a character YAML does not allow: \(problem)"
            if value >= 0 {
                message += " (U+" + String(format: "%04X", value) + ")"
            }
            return [
                Diagnostic(
                    filePath: file, line: line, column: column, keyPath: "", problem: message,
                    hint: "remove the character or write it as an escape in a double-quoted string"
                )
            ]
        case .scanner(let context, let problem, let mark, _),
            .parser(let context, let problem, let mark, _):
            return [syntax(context, problem, mark)]
        case .composer(let context, let problem, let mark, _):
            if context?.text == "expected a single document in the stream" {
                return [
                    Diagnostic(
                        filePath: file, line: mark.line, column: mark.column, keyPath: "",
                        problem: "the file holds more than one YAML document",
                        hint: "keep one document: remove this `---` line and what follows it")
                ]
            }
            return [syntax(context, problem, mark)]
        case .duplicatedKeysInMapping(let duplicates, _):
            var out: [Diagnostic] = []
            for (_, nodes) in duplicates {
                let sorted = nodes.sorted { markOrder($0.mark, $1.mark) }
                guard let first = sorted.first else { continue }
                for later in sorted.dropFirst() {
                    out.append(
                        TreeBuilder.duplicateKey(
                            later.scalar?.string ?? "", at: later.mark, firstAt: first.mark,
                            file: file))
                }
            }
            return out.sorted(by: diagnosticOrder)
        default:
            return [
                Diagnostic(
                    filePath: file, line: 1, column: 1, keyPath: "",
                    problem: "the YAML reader failed: \(yamlError)", hint: nil)
            ]
        }
    }

    static func markOrder(_ a: Mark?, _ b: Mark?) -> Bool {
        ((a?.line ?? 0), (a?.column ?? 0)) < ((b?.line ?? 0), (b?.column ?? 0))
    }
}

/// Turns a Yams node into a `ConfigNode`, collecting every problem instead of stopping.
private struct TreeBuilder {
    let file: String
    var diagnostics: [Diagnostic] = []

    init(file: String) { self.file = file }

    func mark(_ mark: Mark?) -> SourceMark {
        SourceMark(file: file, line: mark?.line ?? 1, column: mark?.column ?? 1)
    }

    /// The diagnostic for a key written a second time in one mapping: at the later key, with
    /// the line of the first one.
    ///
    /// Spec is silent on the key path of a duplicate. Yams finds duplicates of the same text
    /// and style before a tree exists, so it cannot say where the mapping is; to read the same
    /// in both cases, the finding has no key path and names the key in the problem.
    static func duplicateKey(_ key: String, at later: Mark?, firstAt first: Mark?, file: String)
        -> Diagnostic
    {
        Diagnostic(
            filePath: file, line: later?.line ?? 1, column: later?.column ?? 1, keyPath: "",
            problem: "duplicate key \"\(key)\"; it is first written on another line",
            hint: "keep one of the two", relatedLine: first?.line)
    }

    mutating func report(
        _ at: Mark?, _ path: KeyPath, _ problem: String, hint: String?
    ) {
        diagnostics.append(
            Diagnostic(
                filePath: file, line: at?.line ?? 1, column: at?.column ?? 1,
                keyPath: path.description, problem: problem, hint: hint))
    }

    /// A placeholder for a refused node; the tree it sits in is never returned.
    func refused(_ at: Mark?) -> ConfigNode { ConfigNode(.null, mark: mark(at)) }

    mutating func convert(_ node: Node, path: KeyPath, depth: Int) -> ConfigNode {
        if node.anchor != nil {
            // The safety scan refuses anchors first; this check stands behind it. Nothing below
            // an anchored node is visited, so an alias is never expanded here.
            report(
                node.mark, path, "anchors and aliases are not allowed",
                hint: "write the value out in full")
            return refused(node.mark)
        }
        guard depth <= YAMLPass.maximumDepth else {
            report(
                node.mark, path,
                "mappings and sequences nest deeper than \(YAMLPass.maximumDepth) levels",
                hint: "flatten the structure")
            return refused(node.mark)
        }
        switch node {
        case .scalar(let scalar):
            return convertScalar(scalar, tag: node.tag.description, path: path)
        case .sequence(let sequence):
            guard checkCollectionTag(node, expected: CoreSchema.seqTag, path: path) else {
                return refused(node.mark)
            }
            var items: [ConfigNode] = []
            for (index, item) in sequence.enumerated() {
                items.append(convert(item, path: path.appending(index: index), depth: depth + 1))
            }
            return ConfigNode(.sequence(items), mark: items.first?.mark ?? mark(sequence.mark))
        case .mapping(let mapping):
            guard checkCollectionTag(node, expected: CoreSchema.mapTag, path: path) else {
                return refused(node.mark)
            }
            var entries: [ConfigNode.Entry] = []
            var firstMarks: [String: Mark?] = [:]
            for (keyNode, valueNode) in mapping {
                guard let key = keyText(keyNode, path: path) else { continue }
                if let first = firstMarks[key] {
                    diagnostics.append(
                        Self.duplicateKey(key, at: keyNode.mark, firstAt: first, file: file))
                    continue
                }
                firstMarks[key] = keyNode.mark
                let value = convert(valueNode, path: path.appending(key: key), depth: depth + 1)
                entries.append(
                    ConfigNode.Entry(key: key, keyMark: mark(keyNode.mark), value: value))
            }
            return ConfigNode(.mapping(entries), mark: entries.first?.keyMark ?? mark(mapping.mark))
        case .alias:
            report(
                node.mark, path, "anchors and aliases are not allowed",
                hint: "write the value out in full")
            return refused(node.mark)
        }
    }

    /// The text of a mapping key, or `nil` (with a diagnostic) when the key is refused.
    ///
    /// Spec is silent on keys that are not text. Keys are read as written: `1: x` has the key
    /// `"1"`, as JSON Schema sees it; a key that is a mapping or sequence is refused.
    mutating func keyText(_ key: Node, path: KeyPath) -> String? {
        if key.anchor != nil {
            report(
                key.mark, path, "anchors and aliases are not allowed",
                hint: "write the key out in full")
            return nil
        }
        guard case .scalar(let scalar) = key else {
            report(
                key.mark, path, "a key must be text, not a mapping or sequence",
                hint: "write the key as plain text")
            return nil
        }
        let tag = key.tag.description
        guard tag == CoreSchema.plainTag || CoreSchema.scalarTags.contains(tag) else {
            reportCustomTag(tag, at: key.mark, path: path)
            return nil
        }
        return scalar.string
    }

    mutating func checkCollectionTag(_ node: Node, expected: String, path: KeyPath) -> Bool {
        let tag = node.tag.description
        if tag == expected { return true }
        if CoreSchema.allTags.contains(tag) {
            report(
                node.mark, path,
                "the tag \(CoreSchema.display(tag)) does not fit a "
                    + (expected == CoreSchema.mapTag ? "mapping" : "sequence"),
                hint: "remove the tag")
        } else {
            reportCustomTag(tag, at: node.mark, path: path)
        }
        return false
    }

    mutating func reportCustomTag(_ tag: String, at: Mark?, path: KeyPath) {
        report(
            at, path,
            "the tag \(CoreSchema.display(tag)) is not allowed; only the YAML 1.2 core schema "
                + "tags are",
            hint: "remove the tag")
    }

    mutating func convertScalar(_ scalar: Node.Scalar, tag: String, path: KeyPath) -> ConfigNode {
        let at = mark(scalar.mark)
        let resolved: CoreSchema.Resolved
        switch tag {
        case CoreSchema.plainTag:
            resolved = CoreSchema.resolvePlain(scalar.string)
        case CoreSchema.strTag:
            resolved = .string
        case CoreSchema.nullTag, CoreSchema.boolTag, CoreSchema.intTag, CoreSchema.floatTag:
            let plain = CoreSchema.resolvePlain(scalar.string)
            if CoreSchema.fits(plain, tag: tag) {
                resolved = tag == CoreSchema.floatTag ? CoreSchema.asFloat(plain) : plain
            } else {
                report(
                    scalar.mark, path,
                    "\"\(scalar.string)\" is not a valid \(CoreSchema.display(tag)) value",
                    hint: "remove the tag, or write a value of that type")
                return refused(scalar.mark)
            }
        default:
            reportCustomTag(tag, at: scalar.mark, path: path)
            return refused(scalar.mark)
        }
        switch resolved {
        case .null: return ConfigNode(.null, mark: at)
        case .bool(let b): return ConfigNode(.bool(b), mark: at)
        case .int(let i): return ConfigNode(.int(i), mark: at)
        case .float(let d): return ConfigNode(.float(d), mark: at)
        case .string: return ConfigNode(.string(scalar.string), mark: at)
        case .intOutOfRange:
            report(
                scalar.mark, path, "the integer \(scalar.string) is out of range",
                hint: "use a value from \(Int.min) to \(Int.max)")
            return refused(scalar.mark)
        case .floatOutOfRange:
            report(
                scalar.mark, path, "the number \(scalar.string) is out of range",
                hint: "use a smaller number, or quote it if it is text")
            return refused(scalar.mark)
        }
    }
}

/// The scalars of the YAML 1.2 core schema (YAML 1.2.2, section 10.3.2), and nothing else.
///
/// A plain scalar is null, a boolean, an integer or a number only when its whole text has one of
/// the forms below; everything else is a string. Quoted and block scalars are always strings.
///
/// | Text | Reads as |
/// |---|---|
/// | empty, `~`, `null`, `Null`, `NULL` | null |
/// | `true`, `True`, `TRUE`, `false`, `False`, `FALSE` | boolean |
/// | `[-+]?[0-9]+` | integer, base 10: `010` is 10, `0755` is 755 |
/// | `0o[0-7]+` | integer, base 8: `0o755` is 493 |
/// | `0x[0-9a-fA-F]+` | integer, base 16 |
/// | `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?` | number: `1e3` is 1000.0 |
/// | `[-+]?(\.inf|\.Inf|\.INF)`, `.nan`, `.NaN`, `.NAN` | number |
///
/// So the YAML 1.1 forms `yes`, `no`, `on`, `off`, `y`, `n`, `0b101`, `1_000`, `1:20` and
/// timestamps stay strings, and `16GB` is a string while `16` is an integer. A string never
/// becomes a boolean, so `no` written for a boolean setting is a type error in pass 2, never a
/// silent `false`. An integer or number whose text does not fit (`99999999999999999999`, `1e999`)
/// is an error, never a rounded or infinite value.
enum CoreSchema {
    static let plainTag = "tag:aviary.invalid,2026:plain"
    static let strTag = "tag:yaml.org,2002:str"
    static let nullTag = "tag:yaml.org,2002:null"
    static let boolTag = "tag:yaml.org,2002:bool"
    static let intTag = "tag:yaml.org,2002:int"
    static let floatTag = "tag:yaml.org,2002:float"
    static let seqTag = "tag:yaml.org,2002:seq"
    static let mapTag = "tag:yaml.org,2002:map"

    /// The scalar tags of the core schema.
    ///
    /// Spec is silent on which tags are "custom". The tags of the 1.2 core schema (`!!str`,
    /// `!!null`, `!!bool`, `!!int`, `!!float`, `!!seq`, `!!map`) and the non-specific `!` are
    /// allowed; every other tag, local (`!x`), global or 1.1-only (`!!binary`, `!!timestamp`,
    /// `!!set`, `!!omap`, `!!merge`), is custom and refused.
    static let scalarTags: Set<String> = [strTag, nullTag, boolTag, intTag, floatTag]
    static let allTags: Set<String> = scalarTags.union([seqTag, mapTag])

    /// `!!int` for `tag:yaml.org,2002:int`; any other tag as written.
    static func display(_ tag: String) -> String {
        let prefix = "tag:yaml.org,2002:"
        return tag.hasPrefix(prefix) ? "!!" + tag.dropFirst(prefix.count) : tag
    }

    enum Resolved: Equatable {
        case null
        case bool(Bool)
        case int(Int)
        case float(Double)
        case string
        case intOutOfRange
        case floatOutOfRange
    }

    /// Whether `resolved` is a value of the explicit core tag `tag`. `!!float` takes integers
    /// too (`!!float 1` is 1.0).
    static func fits(_ resolved: Resolved, tag: String) -> Bool {
        switch (resolved, tag) {
        case (.null, nullTag), (.bool, boolTag), (.int, intTag), (.intOutOfRange, intTag),
            (.float, floatTag), (.floatOutOfRange, floatTag), (.int, floatTag),
            (.intOutOfRange, floatTag):
            return true
        default:
            return false
        }
    }

    /// An integer read under `!!float` as a number.
    static func asFloat(_ resolved: Resolved) -> Resolved {
        switch resolved {
        case .int(let i): return .float(Double(i))
        case .intOutOfRange: return .floatOutOfRange
        default: return resolved
        }
    }

    static func resolvePlain(_ text: String) -> Resolved {
        switch text {
        case "", "~", "null", "Null", "NULL": return .null
        case "true", "True", "TRUE": return .bool(true)
        case "false", "False", "FALSE": return .bool(false)
        case ".inf", ".Inf", ".INF", "+.inf", "+.Inf", "+.INF": return .float(.infinity)
        case "-.inf", "-.Inf", "-.INF": return .float(-.infinity)
        case ".nan", ".NaN", ".NAN": return .float(.nan)
        default: break
        }
        let u = Array(text.utf8)
        if let value = integer(u) { return value }
        if isFloat(u) {
            guard let d = Double(text), d.isFinite else { return .floatOutOfRange }
            return .float(d)
        }
        return .string
    }

    private static func isDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }

    private static func digitCount(_ u: [UInt8], from start: Int) -> Int {
        var i = start
        while i < u.count && isDigit(u[i]) { i += 1 }
        return i - start
    }

    /// The integer forms: `[-+]?[0-9]+`, `0o[0-7]+`, `0x[0-9a-fA-F]+`.
    private static func integer(_ u: [UInt8]) -> Resolved? {
        if u.count > 2 && u[0] == 0x30 && (u[1] == 0x6F || u[1] == 0x78) {
            let radix = u[1] == 0x6F ? 8 : 16
            let digits = String(decoding: u[2...], as: UTF8.self)
            let valid = digits.utf8.allSatisfy { c in
                radix == 8
                    ? (c >= 0x30 && c <= 0x37)
                    : (isDigit(c) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66))
            }
            guard valid else { return nil }
            return Int(digits, radix: radix).map { .int($0) } ?? .intOutOfRange
        }
        let start = (u.first == 0x2B || u.first == 0x2D) ? 1 : 0
        guard u.count > start, digitCount(u, from: start) == u.count - start else { return nil }
        let text = String(decoding: u, as: UTF8.self)
        return Int(text).map { .int($0) } ?? .intOutOfRange
    }

    /// `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?`
    private static func isFloat(_ u: [UInt8]) -> Bool {
        var i = (u.first == 0x2B || u.first == 0x2D) ? 1 : 0
        let integerDigits = digitCount(u, from: i)
        i += integerDigits
        if i < u.count && u[i] == 0x2E {
            i += 1
            let fraction = digitCount(u, from: i)
            if integerDigits == 0 && fraction == 0 { return false }
            i += fraction
        } else if integerDigits == 0 {
            return false
        }
        if i < u.count && (u[i] == 0x65 || u[i] == 0x45) {
            i += 1
            if i < u.count && (u[i] == 0x2B || u[i] == 0x2D) { i += 1 }
            let exponent = digitCount(u, from: i)
            if exponent == 0 { return false }
            i += exponent
        }
        return i == u.count
    }
}
