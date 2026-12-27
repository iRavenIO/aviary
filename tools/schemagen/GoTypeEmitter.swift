import Foundation

/// Writes `go/agentdef/definition_gen.go` from the schema of an agent definition: one Go struct for
/// each object, one string type with its constants for each `enum`.
///
/// Names go by the path: `Definition` for the root, `DefinitionLaunchHeadless` for
/// `launch.headless`. A key that is not required has `omitzero`, and an object that is not required
/// is a pointer, so what a file leaves out stays out when it is written again.
struct GoTypeEmitter {
    let schemas: SchemaSet
    static let fileName = "agent-definition-v1.schema.json"

    func emit() throws(SchemaError) -> String {
        guard let file = schemas.files.first(where: { $0.fileName == Self.fileName }) else {
            throw SchemaError("\(Self.fileName) is not in schemas/")
        }
        var out = """
            // Code generated from schemas/\(Self.fileName) by aviary-schemagen; DO NOT EDIT.
            // Change the schema, then run `make schemas-write`.

            package agentdef

            """
        try declare(file.root, name: "Definition", into: &out)
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: rules(file.root), options: options)
        else { throw SchemaError("\(Self.fileName) cannot be written as a Go text") }
        out += "\n// definitionSchema is what check.go compares a definition with.\n"
        let text = String(decoding: data, as: UTF8.self)
        out += "const definitionSchema = \(SwiftNaming.stringLiteral(text))\n"
        return out
    }

    /// The checks of `node` for `go/agentdef/check.go`: its `schema` type names the same keys.
    private func rules(_ node: SchemaNode) throws(SchemaError) -> [String: Any] {
        guard let type = node.type, node.constValue == nil else {
            throw SchemaError("\(node.site): the Go checks need a type and take no const")
        }
        var out: [String: Any] = ["type": type.rawValue]
        if !node.properties.isEmpty {
            var properties: [String: Any] = [:]
            for property in node.properties {
                properties[property.name] = try rules(property.node)
            }
            out["properties"] = properties
            out["required"] = node.properties.filter(\.isRequired).map(\.name)
        }
        if case .schema(let values) = node.additionalProperties {
            out["values"] = try rules(values)
        }
        if let items = node.items { out["items"] = try rules(items) }
        if let values = node.enumValues { out["enum"] = values.compactMap(\.stringValue) }
        if let pattern = node.pattern { out["pattern"] = pattern }
        if case .integer(let count) = node.maxItems { out["maxItems"] = count }
        for (key, bound) in [("minimum", node.minimum), ("maximum", node.maximum)] {
            switch bound {
            case .integer(let value): out[key] = value
            case .number(let value): out[key] = value
            default: break
            }
        }
        return out
    }

    private func declare(
        _ node: SchemaNode, name: String, into out: inout String
    ) throws(SchemaError) {
        guard node.reference == nil else {
            throw SchemaError("\(node.site): the Go types take no $ref")
        }
        if let values = node.enumValues {
            out += "\n" + comment(name, node.annotations.note, indent: "")
            out += "type \(name) string\n"
            for value in values {
                guard let text = value.stringValue else {
                    throw SchemaError("\(node.site): only string enums are supported")
                }
                let constant = name + Self.camel(text)
                out += "\n// \(constant) is `\(text)`.\n"
                out += "const \(constant) \(name) = \(SwiftNaming.stringLiteral(text))\n"
            }
            return
        }
        guard node.type == .object, !node.properties.isEmpty else { return }
        out += "\n" + comment(name, node.annotations.note, indent: "")
        out += "type \(name) struct {\n"
        var nested: [(node: SchemaNode, name: String)] = []
        for (index, property) in node.properties.enumerated() {
            let field = Self.camel(property.name)
            let type = try goType(property.node, name: name + field, nested: &nested)
            let pointer = !property.isRequired && isStruct(property.node) ? "*" : ""
            let option = property.isRequired ? "" : ",omitzero"
            // A blank line between the fields keeps gofmt from lining up their columns.
            if index > 0 { out += "\n" }
            out += comment(field, property.node.annotations.note, indent: "\t")
            out += "\t\(field) \(pointer)\(type) `json:\"\(property.name)\(option)\"`\n"
        }
        out += "}\n"
        for item in nested { try declare(item.node, name: item.name, into: &out) }
    }

    private func isStruct(_ node: SchemaNode) -> Bool {
        node.type == .object && !node.properties.isEmpty
    }

    private func goType(
        _ node: SchemaNode, name: String, nested: inout [(node: SchemaNode, name: String)]
    ) throws(SchemaError) -> String {
        if node.enumValues != nil || isStruct(node) {
            nested.append((node, name))
            return name
        }
        switch node.type {
        case .string: return "string"
        case .integer: return "int"
        case .number: return "float64"
        case .boolean: return "bool"
        case .array:
            guard let items = node.items else { throw SchemaError("\(node.site): no items") }
            return "[]" + (try goType(items, name: name + "Item", nested: &nested))
        case .object:
            guard case .schema(let values) = node.additionalProperties else {
                throw SchemaError("\(node.site): the Go types take no open object")
            }
            return "map[string]" + (try goType(values, name: name + "Entry", nested: &nested))
        case nil: throw SchemaError("\(node.site): no type")
        }
    }

    private func comment(_ name: String, _ note: String?, indent: String) -> String {
        guard let note else { return "" }
        var lines: [String] = []
        var line = "\(name):"
        for word in note.split(separator: " ") {
            if line.count + word.count > 90 {
                lines.append(line)
                line = String(word)
            } else {
                line += " " + word
            }
        }
        return (lines + [line]).map { "\(indent)// \($0)\n" }.joined()
    }

    /// `guidePath` -> `GuidePath`, `id` -> `ID`.
    private static func camel(_ text: String) -> String {
        text == "id" ? "ID" : SwiftNaming.upperCamel(text)
    }
}
