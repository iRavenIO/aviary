import AviaryKit
import Foundation

/// Pass 2: the file against the JSON Schema of its kind, through the checks that
/// `aviary-schemagen` generates from schemas/ (`Generated/SchemaChecks.swift`).
///
/// The pass checks the whole file and collects every finding, never only the first. Every
/// finding names the file, line, column and key path, and carries a hint: the schema's
/// `x-aviary-hint` for the value when it has one, otherwise a fix made from the schema.
public enum SchemaPass {
    /// Every finding of the pass for `document`, ordered by line, column and key path.
    ///
    /// The kind comes from `expectedKind` when the caller knows it from where the file lives
    /// (then a different `kind` value is an error), otherwise from the file's `kind` value.
    /// When neither gives a kind, the only finding is about `kind`.
    public static func check(_ document: ConfigDocument, expectedKind: ConfigKind? = nil)
        -> [Diagnostic]
    {
        check(root: document.root, expectedKind: expectedKind)
    }

    /// Every finding of the pass for a file whose root is `root`.
    public static func check(root: ConfigNode, expectedKind: ConfigKind? = nil) -> [Diagnostic] {
        let kind: ConfigKind
        if let expectedKind {
            kind = expectedKind
        } else {
            switch kindOf(root) {
            case .success(let found): kind = found
            case .failure(let finding): return [finding.diagnostic]
            }
        }
        var context = SchemaCheckContext(kind: kind)
        SchemaChecks.checkFile(&context, root, kind: kind)
        return context.diagnostics.sorted {
            ($0.line, $0.column, $0.keyPath) < ($1.line, $1.column, $1.keyPath)
        }
    }

    /// Every finding of `schemas/rule.schema.json` for one rule object at `path`, through the
    /// generated check (the built-in rules file is checked per rule).
    public static func checkRule(_ node: ConfigNode, at path: KeyPath) -> [Diagnostic] {
        var context = SchemaCheckContext(kind: .global)
        SchemaChecks.checkRule(&context, node, path, nil)
        return context.diagnostics.sorted {
            ($0.line, $0.column, $0.keyPath) < ($1.line, $1.column, $1.keyPath)
        }
    }

    /// The first fault of an agent definition against `schemas/agent-definition-v1.schema.json`,
    /// as `"<key path>" <problem>`, or nil when there is none. The refused value is not in it.
    public static func agentDefinitionFault(_ data: Data) -> String? {
        let root: ConfigNode
        do {
            root = try YamsParser().parse(data, fileURL: URL(fileURLWithPath: "/agent.json")).root
        } catch {
            guard let first = (error as? AviaryError)?.diagnostics.first else {
                return "it cannot be read"
            }
            return "line \(first.line): \(first.problem)"
        }
        var context = SchemaCheckContext(kind: .agent)
        SchemaChecks.checkAgentDefinition(&context, root, KeyPath(), nil)
        let first = context.diagnostics.min {
            ($0.line, $0.column, $0.keyPath) < ($1.line, $1.column, $1.keyPath)
        }
        return first.map { $0.keyPath.isEmpty ? $0.problem : "\"\($0.keyPath)\" \($0.problem)" }
    }

    /// Throws `AviaryError.configInvalid` with every finding when the pass finds any.
    public static func validate(_ document: ConfigDocument, expectedKind: ConfigKind? = nil)
        throws
    {
        let diagnostics = check(document, expectedKind: expectedKind)
        if !diagnostics.isEmpty {
            throw AviaryError.configInvalid(diagnostics)
        }
    }

    /// The level that a file of `kind` sets: G for the Global file, A for an Agent
    /// file, P for a Project file (its `run` and its `agents.<id>.run`). A BaseImage file sets
    /// no level; its keys are build settings of that base. A Policy file sets no level either: it
    /// is never a level of 13.3.
    public static func level(of kind: ConfigKind) -> ConfigKeyInfo.Level? {
        switch kind {
        case .global: return .global
        case .agent: return .agent
        case .project: return .project
        case .baseImage, .policy: return nil
        }
    }

    /// The four kind names, in the order messages list them.
    static let kindNames = ConfigKind.allCases.map(\.rawValue).sorted()

    struct KindFinding: Error {
        let diagnostic: Diagnostic
    }

    /// The kind a file declares, or the finding that it declares none this pass knows.
    static func kindOf(_ root: ConfigNode) -> Result<ConfigKind, KindFinding> {
        let hint = "write the kind of the file: one of " + kindNames.joined(separator: ", ")
        guard root.entries != nil else {
            return .failure(
                KindFinding(
                    diagnostic: SchemaFinding.make(
                        at: root.mark, path: KeyPath(),
                        problem: "the file must be a mapping, not \(root.typeDescription)",
                        hint: "write the file as keys and values, starting with schema and kind")))
        }
        guard let entry = root.entry("kind") else {
            return .failure(
                KindFinding(
                    diagnostic: SchemaFinding.make(
                        at: root.mark, path: KeyPath(), problem: "missing required key `kind`",
                        hint: hint)))
        }
        if let text = entry.value.string, let kind = ConfigKind(rawValue: text) {
            return .success(kind)
        }
        return .failure(
            KindFinding(
                diagnostic: SchemaFinding.make(
                    at: entry.value.mark, path: KeyPath(keys: "kind"),
                    problem: SchemaFinding.display(entry.value) + " is not one of "
                        + kindNames.joined(separator: ", "),
                    hint: hint)))
    }
}

/// The state of one run of the generated schema checks: the file's kind and level, and the
/// findings so far. The generated functions of `SchemaChecks` call its helpers, one per schema
/// keyword; each helper adds the findings of its keyword and tells the caller whether to look
/// deeper.
struct SchemaCheckContext {
    /// The kind of the file being checked.
    let kind: ConfigKind
    /// The level the file sets, or nil for a BaseImage file.
    let level: ConfigKeyInfo.Level?
    /// Every finding so far, in the order found.
    private(set) var diagnostics: [Diagnostic] = []
    /// Compiled `pattern` and `x-aviary-key-pattern` expressions, by their text.
    private var expressions: [String: NSRegularExpression] = [:]

    init(kind: ConfigKind) {
        self.kind = kind
        self.level = SchemaPass.level(of: kind)
    }

    // MARK: type

    /// The entries of `node` when it is a mapping; otherwise a wrong-type finding and nil.
    mutating func mapping(_ node: ConfigNode, _ path: KeyPath, _ hint: String?)
        -> [ConfigNode.Entry]?
    {
        if let entries = node.entries { return entries }
        wrongType(node, path, expected: "a mapping", hint: hint)
        return nil
    }

    /// The items of `node` when it is a sequence of at most `most` items; otherwise a finding
    /// and nil.
    mutating func sequence(
        _ node: ConfigNode, _ path: KeyPath, _ hint: String?, most: Int? = nil
    ) -> [ConfigNode]? {
        if let items = node.sequence {
            guard let most, items.count > most else { return items }
            add(
                node.mark, path, problem: "holds more than \(most) items",
                hint: hint ?? "remove some items")
            return nil
        }
        wrongType(node, path, expected: "a sequence", hint: hint)
        return nil
    }

    /// `type: string`, with an optional `pattern`.
    mutating func string(
        _ node: ConfigNode, _ path: KeyPath, pattern: String? = nil, hint: String?
    ) {
        guard let text = node.string else {
            wrongType(node, path, expected: "a string", hint: hint)
            return
        }
        guard let pattern, !matches(text, pattern) else { return }
        add(
            node.mark, path,
            problem: valueText(node) + " does not match the pattern " + pattern,
            hint: hint ?? "write a value that matches " + pattern)
    }

    /// `type: boolean`.
    mutating func boolean(_ node: ConfigNode, _ path: KeyPath, hint: String?) {
        if node.bool == nil {
            wrongType(node, path, expected: "a boolean", hint: hint)
        }
    }

    /// `type: integer`, with optional `minimum` and `maximum`. As in JSON Schema draft 2020-12,
    /// a number whose fraction is zero (`4.0`) is an integer.
    mutating func integer(
        _ node: ConfigNode, _ path: KeyPath, minimum: Int? = nil, maximum: Int? = nil,
        hint: String?
    ) {
        let value: Double
        switch node.value {
        case .int(let number): value = Double(number)
        case .float(let number) where number.rounded() == number && number.isFinite:
            value = number
        default:
            wrongType(node, path, expected: "an integer", hint: hint)
            return
        }
        range(
            node, path, value, minimum: minimum.map(Double.init),
            maximum: maximum.map(Double.init), hint: hint)
    }

    /// `type: number`, with optional `minimum` and `maximum`.
    mutating func number(
        _ node: ConfigNode, _ path: KeyPath, minimum: Double? = nil, maximum: Double? = nil,
        hint: String?
    ) {
        guard let value = node.double else {
            wrongType(node, path, expected: "a number", hint: hint)
            return
        }
        range(node, path, value, minimum: minimum, maximum: maximum, hint: hint)
    }

    // MARK: enum and const

    /// A string `enum`. The problem has the form:
    /// `"deny" is not one of allowlist, open`.
    mutating func oneOf(_ node: ConfigNode, _ path: KeyPath, _ values: [String], hint: String?) {
        guard let text = node.string else {
            wrongType(
                node, path, expected: "a string",
                hint: hint ?? "use one of " + values.joined(separator: ", "))
            return
        }
        guard !values.contains(text) else { return }
        let fallback =
            SchemaFinding.closest(to: text, among: values).map { "use \"\($0)\"" }
            ?? "use one of the listed values"
        add(
            node.mark, path,
            problem: valueText(node) + " is not one of "
                + values.joined(separator: ", "),
            hint: hint ?? fallback)
    }

    /// A `const`. A value of another type is a wrong-type finding.
    mutating func constant(
        _ node: ConfigNode, _ path: KeyPath, _ expected: JSONValue, hint: String?
    ) {
        let shown: String
        let sameType: Bool
        let equal: Bool
        switch expected {
        case .string(let text):
            shown = "\"\(text)\""
            sameType = node.string != nil
            equal = node.string == text
        case .bool(let flag):
            shown = flag ? "true" : "false"
            sameType = node.bool != nil
            equal = node.bool == flag
        case .number(let number):
            shown = SchemaFinding.display(number)
            sameType = node.double != nil
            equal = node.double == number
        default:
            return
        }
        guard !equal else { return }
        guard sameType else {
            wrongType(
                node, path, expected: SchemaFinding.typeName(of: expected),
                hint: hint ?? "write \(shown)")
            return
        }
        add(
            node.mark, path, problem: "must be \(shown), not " + valueText(node),
            hint: hint ?? "write \(shown)")
    }

    // MARK: Objects

    /// A key that a closed object does not list. The problem has the form
    /// "unknown key `x`; did you mean `y`" when a known key is within an edit distance of 2.
    mutating func unknownKey(_ entry: ConfigNode.Entry, _ path: KeyPath, known: [String]) {
        var problem = "unknown key `\(entry.key)`"
        let hint: String
        if let suggestion = SchemaFinding.closest(to: entry.key, among: known) {
            problem += "; did you mean `\(suggestion)`"
            hint = "rename it to `\(suggestion)`, or remove it"
        } else if known.isEmpty {
            hint = "remove it; this mapping takes no keys"
        } else {
            hint = "remove it; the keys allowed here are " + known.joined(separator: ", ")
        }
        add(entry.keyMark, path, problem: problem, hint: hint)
    }

    /// `x-aviary-key-pattern` of a map: every key must match.
    mutating func keyMatches(
        _ entry: ConfigNode.Entry, _ path: KeyPath, pattern: String, hint: String?
    ) {
        guard !matches(entry.key, pattern) else { return }
        add(
            entry.keyMark, path,
            problem: "key `\(entry.key)` does not match the pattern " + pattern,
            hint: hint ?? "rename the key so it matches " + pattern)
    }

    /// `required`: each missing key is a finding at the mapping that lacks it.
    mutating func requireKeys(_ keys: [String], in node: ConfigNode, _ path: KeyPath) {
        for key in keys where node.entry(key) == nil {
            add(node.mark, path, problem: "missing required key `\(key)`", hint: "add `\(key)`")
        }
    }

    /// `x-aviary-levels`: true when the file's level may set the key at `path`. Otherwise a
    /// finding, and the value is not checked further. A file without a level (BaseImage) may
    /// set every key its schema has.
    mutating func permits(
        _ entry: ConfigNode.Entry, _ path: KeyPath, _ levels: [ConfigKeyInfo.Level]
    ) -> Bool {
        guard let level, !levels.contains(level) else { return true }
        let places = levels.map { SchemaFinding.place(of: $0) }
        add(
            entry.keyMark, path,
            problem: "cannot be set in " + SchemaFinding.fileName(of: kind),
            hint: "set it " + SchemaFinding.list(places), role: .subject)
        return false
    }

    // MARK: Helpers

    /// `node` for a message. A value of an agent definition is never shown: a person may have put
    /// a key there by mistake, and the message goes to the log.
    private func valueText(_ node: ConfigNode) -> String {
        kind == .agent ? "the value" : SchemaFinding.display(node)
    }

    private mutating func range(
        _ node: ConfigNode, _ path: KeyPath, _ value: Double, minimum: Double?, maximum: Double?,
        hint: String?
    ) {
        let bounds: String
        switch (minimum, maximum) {
        case (let low?, let high?):
            bounds =
                "use a value from \(SchemaFinding.display(low)) to "
                + SchemaFinding.display(high)
        case (let low?, nil): bounds = "use a value of at least \(SchemaFinding.display(low))"
        case (nil, let high?): bounds = "use a value of at most \(SchemaFinding.display(high))"
        case (nil, nil): return
        }
        if let minimum, value < minimum {
            add(
                node.mark, path,
                problem: valueText(node) + " is less than the minimum "
                    + SchemaFinding.display(minimum),
                hint: hint ?? bounds)
        } else if let maximum, value > maximum {
            add(
                node.mark, path,
                problem: valueText(node) + " is more than the maximum "
                    + SchemaFinding.display(maximum),
                hint: hint ?? bounds)
        }
    }

    private mutating func wrongType(
        _ node: ConfigNode, _ path: KeyPath, expected: String, hint: String?
    ) {
        add(
            node.mark, path, problem: "must be \(expected), not \(node.typeDescription)",
            hint: hint ?? SchemaFinding.typeHint(expected))
    }

    /// JSON Schema `pattern`. A pattern written as `^...$` must match the whole value: the match
    /// must cover every character. ICU's `$` also matches before a final line break, where
    /// JSON Schema's (ECMA-262) `$` matches only at the end, so without this check
    /// `"0.0.0.0/0\n"` would match the range pattern. A pattern without both anchors (such as
    /// `\S`) stays a search, as JSON Schema defines it. A pattern that does not compile matches
    /// nothing; the generator refuses such a schema, so it can't occur.
    private mutating func matches(_ text: String, _ pattern: String) -> Bool {
        let expression: NSRegularExpression
        if let cached = expressions[pattern] {
            expression = cached
        } else {
            guard let compiled = try? NSRegularExpression(pattern: pattern) else { return false }
            expressions[pattern] = compiled
            expression = compiled
        }
        let whole = NSRange(text.startIndex..., in: text)
        guard let match = expression.firstMatch(in: text, range: whole) else { return false }
        return !Self.isAnchored(pattern) || match.range == whole
    }

    /// True for a pattern that starts with `^` and ends with an unescaped `$`.
    static func isAnchored(_ pattern: String) -> Bool {
        guard pattern.hasPrefix("^"), pattern.hasSuffix("$") else { return false }
        let backslashes = pattern.dropLast().reversed().prefix { $0 == "\\" }.count
        return backslashes % 2 == 0
    }

    private mutating func add(
        _ mark: SourceMark, _ path: KeyPath, problem: String, hint: String,
        role: Diagnostic.KeyPathRole = .label
    ) {
        diagnostics.append(
            SchemaFinding.make(at: mark, path: path, problem: problem, hint: hint, role: role))
    }
}

/// The wording of schema findings.
enum SchemaFinding {
    static func make(
        at mark: SourceMark, path: KeyPath, problem: String, hint: String,
        role: Diagnostic.KeyPathRole = .label
    ) -> Diagnostic {
        Diagnostic(
            filePath: mark.file, line: mark.line, column: mark.column, keyPath: path.description,
            problem: problem, hint: hint, severity: .error, keyPathRole: role)
    }

    /// A value as messages show it: strings quoted quotes them, other scalars as
    /// written, and lists and mappings by their type.
    static func display(_ node: ConfigNode) -> String {
        switch node.value {
        case .string(let text): return "\"\(text)\""
        case .int(let number): return String(number)
        case .float(let number): return display(number)
        case .bool(let flag): return flag ? "true" : "false"
        case .null: return "null"
        case .sequence, .mapping: return node.typeDescription
        }
    }

    /// A number without a needless `.0`.
    static func display(_ number: Double) -> String {
        if number.rounded() == number, let whole = Int(exactly: number) { return String(whole) }
        return String(number)
    }

    static func typeName(of value: JSONValue) -> String {
        switch value {
        case .string: return "a string"
        case .bool: return "a boolean"
        case .number: return "a number"
        case .null: return "null"
        case .array: return "a sequence"
        case .object: return "a mapping"
        }
    }

    /// The fix for a value of the wrong type, when the schema gives no hint.
    static func typeHint(_ expected: String) -> String {
        switch expected {
        case "a string":
            return "write text; put it in quotes if it reads as a number, a boolean or null"
        case "an integer": return "write a whole number"
        case "a number": return "write a number"
        case "a boolean": return "write true or false"
        case "a sequence": return "write a list, one item per line starting with -"
        case "a mapping": return "write keys and values, one key per line"
        default: return "write \(expected)"
        }
    }

    /// "a Global file", "an Agent file".
    static func fileName(of kind: ConfigKind) -> String {
        switch kind {
        case .agent: return "an Agent file"
        case .baseImage: return "a BaseImage file"
        case .global: return "the Global file"
        case .policy: return "a Policy file"
        case .project: return "a Project file"
        }
    }

    /// Where a level is set, as the end of "set it ...".
    static func place(of level: ConfigKeyInfo.Level) -> String {
        switch level {
        case .global: return "in the Global file"
        case .agent: return "in an Agent file"
        case .project: return "in a Project file"
        case .run: return "for a single run"
        }
    }

    /// "a", "a or b", "a, b or c".
    static func list(_ items: [String]) -> String {
        guard let last = items.last else { return "" }
        let rest = items.dropLast()
        return rest.isEmpty ? last : rest.joined(separator: ", ") + " or " + last
    }

    /// The candidate nearest to `text` within an edit distance of 2, the first in `candidates`
    /// order on a tie, or nil.
    static func closest(to text: String, among candidates: [String]) -> String? {
        var best: (candidate: String, distance: Int)?
        for candidate in candidates {
            let distance = editDistance(text, candidate)
            if distance <= 2, distance < (best?.distance ?? Int.max) {
                best = (candidate, distance)
            }
        }
        return best?.candidate
    }

    /// Levenshtein distance by characters.
    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a)
        let b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let substitution = previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                current[j] = min(previous[j] + 1, current[j - 1] + 1, substitution)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
