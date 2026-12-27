import Foundation

/// Writes `SchemaChecks.swift` from a `SchemaSet`: the schema pass (pass 2) as
/// Swift code, one function per object, map or array of the schemas, working on `ConfigNode`.
///
/// The generated functions call the helpers of `SchemaCheckContext` (hand-written, in
/// `daemon/aviaryd/Config/SchemaPass.swift`), which make the diagnostics. What is generated is
/// the schema itself: which keys an object has, which are required, what each value must be.
///
/// Keyword coverage, all of the subset `SchemaLoader` accepts:
///
/// - `type`: every node is checked for its type before anything else; draft 2020-12 counts a
///   number with no fraction as an integer.
/// - `properties` with `additionalProperties: false` (or unspecified): a closed object; any
///   other key is an unknown key.
/// - `additionalProperties` as a schema: a map whose keys are free, or must match
///   `x-aviary-key-pattern`, and whose values follow the schema.
/// - `additionalProperties: true` without properties: an open object (the Agent `definition`);
///   only its type is checked.
/// - `required`, `enum` (strings), `const` (scalars), `minimum`, `maximum`, `pattern` (searched,
///   not anchored, as in JSON Schema), `items`.
/// - `$ref`, across files and deep into a definition: the node's own checks, with the hint of
///   the referring site.
/// - `x-aviary-hint`: the hint of every error about the node's value.
/// - `x-aviary-levels`: a key whose levels leave out the level of the file is refused. A kind file's level is the one its name gives
///   (`Global` G, `Agent` A, `Project` P, including `agents.<id>.run`); a BaseImage file
///   is no level, so its keys carry no level check.
///
/// Function names come from where a definition is written, like the type names of
/// `SwiftTypeEmitter`: `checkDefsRunNetwork` for `defs-v1.schema.json#/$defs/run/properties/
/// network`, `checkGlobal` for the root of the Global kind, `checkRule` for `rule.schema.json`,
/// `checkAgentDefinition` for `agent-definition-v1.schema.json`.
struct SwiftCheckEmitter {
    let schemas: SchemaSet

    /// The level letters in their order, with their `ConfigKeyInfo.Level` case.
    static let levelCases: [(letter: String, name: String)] = [
        ("G", ".global"), ("A", ".agent"), ("P", ".project"), ("R", ".run"),
    ]

    /// The levels that a file of every kind sets. A key whose levels include all three
    /// needs no check.
    static let fileLevels: Set<String> = ["G", "A", "P"]

    private struct Function {
        let name: String
        let location: SchemaLocation
        let node: SchemaNode
    }

    private final class Registry {
        var functions: [String: Function] = [:]
        var pending: [String] = []
    }

    private let registry = Registry()

    init(schemas: SchemaSet) {
        self.schemas = schemas
    }

    /// The whole file.
    func emit() throws(SchemaError) -> String {
        let kinds = schemas.kindFiles
        var roots: [(kind: String, function: String)] = []
        for file in kinds {
            roots.append((file.kind ?? "", try functionName(for: file.root)))
        }
        // A file that is no kind has a check too: a rule and an agent definition.
        for file in schemas.files where file.kind == nil && file.root.type == .object {
            _ = try functionName(for: file.root)
        }
        var bodies: [String: String] = [:]
        while let name = registry.pending.popLast() {
            guard let function = registry.functions[name] else { continue }
            var out = SwiftWriter()
            out.open("enum Body {")
            try emitFunction(function, into: &out)
            out.close("}")
            bodies[name] = out.text
        }

        var out = SwiftWriter()
        out.line("// Generated from schemas/ by aviary-schemagen (tools/schemagen). Do not edit.")
        out.line(
            "// Change a schema, then run `make schemas-write`; `make schemas` fails while this")
        out.line("// file differs from what the schemas generate.")
        out.blank()
        out.line("import AviaryKit")
        out.blank()
        out.doc([
            "The schema pass (pass 2), generated from the schemas: one function per "
                + "object, map and array, each checking a `ConfigNode` and reporting through "
                + "`SchemaCheckContext`. `SchemaPass` runs it."
        ])
        out.open("enum SchemaChecks {")
        out.doc(["Checks a whole file of `kind`, its root at the empty key path."])
        out.open(
            "static func checkFile(_ c: inout SchemaCheckContext, _ root: ConfigNode, "
                + "kind: ConfigKind) {")
        out.line("switch kind {")
        for root in roots {
            out.line("case .\(SwiftNaming.lowerCamel(root.kind)):")
            out.line("    \(root.function)(&c, root, KeyPath(), nil)")
        }
        out.line("}")
        out.close("}")
        let ordered = registry.functions.values.sorted { $0.location < $1.location }
        for function in ordered {
            guard let body = bodies[function.name] else { continue }
            out.blank()
            // Re-indent the body, written inside a scratch `enum Body`, into this enum.
            let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
            for line in lines.dropFirst().dropLast(2) {
                out.raw(String(line.dropFirst(4)))
            }
        }
        out.close("}")
        return out.text
    }

    // MARK: Names

    /// The name of the function that checks `node`, registering it for emission.
    private func functionName(for node: SchemaNode) throws(SchemaError) -> String {
        let name = "check" + (try nameStem(for: node.location))
        if let existing = registry.functions[name] {
            guard existing.location == node.location else {
                throw SchemaError(
                    "\(node.location) and \(existing.location) both map to the function \(name)")
            }
            return name
        }
        registry.functions[name] = Function(name: name, location: node.location, node: node)
        registry.pending.append(name)
        return name
    }

    /// `DefsRunNetwork` for `defs-v1.schema.json#/$defs/run/properties/network`.
    private func nameStem(for location: SchemaLocation) throws(SchemaError) -> String {
        guard let file = schemas.files.first(where: { $0.id == location.document }) else {
            throw SchemaError("no file with $id \(location.document)")
        }
        var stem: String
        if let kind = file.kind {
            stem = SwiftNaming.upperCamel(kind)
        } else {
            var base = String(file.fileName.dropLast(".schema.json".count))
            if let range = base.range(of: "-v[0-9]+$", options: .regularExpression) {
                base.removeSubrange(range)
            }
            stem = SwiftNaming.upperCamel(base)
        }
        var tokens = location.tokens[...]
        while let token = tokens.popFirst() {
            switch token {
            case "$defs", "properties":
                guard let name = tokens.popFirst() else {
                    throw SchemaError("\(location): cannot name a check here")
                }
                stem += SwiftNaming.upperCamel(name)
            case "items": stem += "Item"
            case "additionalProperties": stem += "Entry"
            default: throw SchemaError("\(location): cannot name a check here")
            }
        }
        return stem
    }

    // MARK: Functions

    private func emitFunction(_ function: Function, into out: inout SwiftWriter) throws(SchemaError)
    {
        let node = function.node
        let source = "Schema: \(function.location)."
        let summary: String
        switch node.type {
        case .array: summary = "Checks a list and each of its items."
        case .object:
            switch node.additionalProperties {
            case .schema: summary = "Checks a map: its keys and each of its values."
            case .allowed where node.properties.isEmpty:
                summary = "Checks an open object: only that it is a mapping."
            default: summary = "Checks a closed object: its keys, its required keys, its values."
            }
        default:
            throw SchemaError("\(node.site): a check function needs an object or array")
        }
        out.doc([summary, source])
        out.open("static func \(function.name)(")
        out.line(
            "_ c: inout SchemaCheckContext, _ node: ConfigNode, _ path: KeyPath, _ hint: String?")
        out.dedent()
        out.open(") {")
        if node.type == .array {
            try emitArrayBody(node, into: &out)
        } else {
            try emitObjectBody(node, function: function, into: &out)
        }
        out.close("}")
        if node.type == .object, !node.properties.isEmpty {
            out.blank()
            out.doc(["The keys of the object `\(function.name)` checks."])
            let keys = SchemaJSON.array(node.properties.map { .string($0.name) })
            out.literal(
                label: "static let \(keysName(function.name)): [String] = ", value: keys,
                suffix: "")
        }
    }

    private func keysName(_ functionName: String) -> String {
        "keys" + functionName.dropFirst("check".count)
    }

    private func emitArrayBody(_ node: SchemaNode, into out: inout SwiftWriter) throws(SchemaError)
    {
        guard let items = node.items else {
            throw SchemaError("\(node.site): an array needs items")
        }
        var most = ""
        if case .integer(let count) = node.maxItems { most = ", most: \(count)" }
        out.line("guard let items = c.sequence(node, path, hint\(most)) else { return }")
        out.open("for (index, item) in items.enumerated() {")
        try emitValueCheck(items, value: "item", path: "path.appending(index: index)", into: &out)
        out.close("}")
    }

    private func emitObjectBody(
        _ node: SchemaNode, function: Function, into out: inout SwiftWriter
    ) throws(SchemaError) {
        switch (node.properties.isEmpty, node.additionalProperties) {
        case (true, .allowed):
            out.line("_ = c.mapping(node, path, hint)")
        case (true, .schema(let values)):
            out.line("guard let entries = c.mapping(node, path, hint) else { return }")
            out.open("for entry in entries {")
            out.line("let child = path.appending(key: entry.key)")
            if let pattern = node.annotations.keyPattern {
                call(
                    "c.keyMatches",
                    ["entry", "child", "pattern: " + literal(pattern), "hint: hint"], into: &out)
            }
            try emitValueCheck(values, value: "entry.value", path: "child", into: &out)
            out.close("}")
        case (false, .forbidden), (false, .unspecified), (true, .forbidden):
            if node.annotations.keyPattern != nil {
                throw SchemaError("\(node.site): x-aviary-key-pattern needs a map")
            }
            out.line("guard let entries = c.mapping(node, path, hint) else { return }")
            out.open("for entry in entries {")
            out.line("let child = path.appending(key: entry.key)")
            if node.properties.isEmpty {
                out.line("c.unknownKey(entry, child, known: [])")
            } else {
                out.line("switch entry.key {")
                for property in node.properties {
                    out.open("case \(literal(property.name)):")
                    if let levels = levelCheck(property.node) {
                        out.line(
                            "guard c.permits(entry, child, [\(levels)]) else { continue }")
                    }
                    try emitValueCheck(
                        property.node, value: "entry.value", path: "child", into: &out)
                    out.dedent()
                }
                out.open("default:")
                call(
                    "c.unknownKey",
                    ["entry", "child", "known: Self.\(keysName(function.name))"], into: &out)
                out.dedent()
                out.line("}")
            }
            out.close("}")
            let required = node.properties.filter(\.isRequired).map { literal($0.name) }
            if !required.isEmpty {
                call(
                    "c.requireKeys",
                    ["[" + required.joined(separator: ", ") + "]", "in: node", "path"],
                    into: &out)
            }
        case (true, .unspecified):
            throw SchemaError("\(node.site): an object needs properties or additionalProperties")
        case (false, .schema), (false, .allowed):
            throw SchemaError(
                "\(node.site): properties beside open additionalProperties are not supported")
        }
    }

    /// The `ConfigKeyInfo.Level` list of a key whose levels leave out a level some file sets,
    /// or nil when every file may set it.
    private func levelCheck(_ node: SchemaNode) -> String? {
        guard let levels = node.annotations.levels,
            !Self.fileLevels.isSubset(of: Set(levels))
        else { return nil }
        return Self.levelCases.filter { levels.contains($0.letter) }.map(\.name)
            .joined(separator: ", ")
    }

    // MARK: Value checks

    /// The statement that checks `value` (a `ConfigNode` expression) against `node`.
    private func emitValueCheck(
        _ node: SchemaNode, value: String, path: String, into out: inout SwiftWriter
    ) throws(SchemaError) {
        let hint = "hint: " + (node.annotations.hint.map(literal) ?? "nil")
        if let values = node.enumValues {
            guard node.type == nil || node.type == .string,
                node.pattern == nil, node.minimum == nil, node.maximum == nil,
                node.constValue == nil
            else {
                throw SchemaError("\(node.site): enum beside other value keywords")
            }
            var texts: [String] = []
            for item in values {
                guard let text = item.stringValue else {
                    throw SchemaError("\(node.site): only string enums are supported")
                }
                texts.append(literal(text))
            }
            call(
                "c.oneOf", [value, path, "[" + texts.joined(separator: ", ") + "]", hint],
                into: &out)
            return
        }
        if let constant = node.constValue {
            guard node.pattern == nil, node.minimum == nil, node.maximum == nil else {
                throw SchemaError("\(node.site): const beside other value keywords")
            }
            let expected: String
            switch constant {
            case .string(let text): expected = ".string(\(literal(text)))"
            case .bool(let flag): expected = ".bool(\(flag))"
            case .integer(let number): expected = ".number(\(SwiftNaming.integerLiteral(number)))"
            case .number(let number): expected = ".number(\(number))"
            default: throw SchemaError("\(node.site): only scalar const values are supported")
            }
            call("c.constant", [value, path, expected, hint], into: &out)
            return
        }
        guard let type = node.type else {
            throw SchemaError("\(node.site): no type")
        }
        if type != .string, node.pattern != nil {
            throw SchemaError("\(node.site): pattern on a \(type.rawValue)")
        }
        if type != .integer, type != .number, node.minimum != nil || node.maximum != nil {
            throw SchemaError("\(node.site): minimum or maximum on a \(type.rawValue)")
        }
        switch type {
        case .string:
            var arguments = [value, path]
            if let pattern = node.pattern { arguments.append("pattern: " + literal(pattern)) }
            call("c.string", arguments + [hint], into: &out)
        case .boolean:
            call("c.boolean", [value, path, hint], into: &out)
        case .integer, .number:
            var arguments = [value, path]
            for (label, bound) in [("minimum", node.minimum), ("maximum", node.maximum)] {
                guard let bound else { continue }
                arguments.append("\(label): " + (try numberLiteral(bound, for: type, at: node)))
            }
            call(type == .integer ? "c.integer" : "c.number", arguments + [hint], into: &out)
        case .object where Self.isOpen(node):
            // An open object has no keys to check, so it needs no function of its own.
            let siteHint = node.annotations.hint.map(literal) ?? "nil"
            call("_ = c.mapping", [value, path, siteHint], into: &out)
        case .array, .object:
            let name = try functionName(for: node)
            let siteHint = node.annotations.hint.map(literal) ?? "nil"
            call(name, ["&c", value, path, siteHint], into: &out)
        }
    }

    private static func isOpen(_ node: SchemaNode) -> Bool {
        if case .allowed = node.additionalProperties { return node.properties.isEmpty }
        return false
    }

    private func numberLiteral(
        _ value: SchemaJSON, for type: SchemaType, at node: SchemaNode
    ) throws(SchemaError) -> String {
        switch (value, type) {
        case (.integer(let number), .integer): return SwiftNaming.integerLiteral(number)
        case (.integer(let number), .number): return "\(Double(number))"
        case (.number(let number), .number): return "\(number)"
        default:
            throw SchemaError("\(node.site): a bound of an integer must be a whole number")
        }
    }

    // MARK: Writing

    private func literal(_ text: String) -> String {
        SwiftNaming.stringLiteral(text)
    }

    /// A call statement on one line when it fits; otherwise broken after `(` with the arguments
    /// packed on the following lines, and a `label: "literal"` too long for any line broken
    /// after its colon (the layout swift-format keeps).
    private func call(_ head: String, _ arguments: [String], into out: inout SwiftWriter) {
        let single = head + "(" + arguments.joined(separator: ", ") + ")"
        if out.fits(single) {
            out.line(single)
            return
        }
        out.open(head + "(")
        var current = ""
        for (index, argument) in arguments.enumerated() {
            let piece = argument + (index == arguments.count - 1 ? ")" : ",")
            let joined = current.isEmpty ? piece : current + " " + piece
            if out.fits(joined) {
                current = joined
                continue
            }
            if !current.isEmpty { out.line(current) }
            current = ""
            if out.fits(piece) {
                current = piece
            } else if let range = piece.range(of: ": \"") {
                out.open(String(piece[..<range.lowerBound]) + ":")
                out.line(String(piece[piece.index(range.lowerBound, offsetBy: 2)...]))
                out.dedent()
            } else {
                out.line(piece)
            }
        }
        if !current.isEmpty { out.line(current) }
        out.dedent()
    }
}
