import Foundation

/// Writes `ConfigTypes.swift` from a `SchemaSet`: a Codable struct per configuration kind and
/// per object definition, a Swift enum per string `enum`, and a static table of the key paths of
/// each kind with their class, levels, default and hint.
///
/// Type names come from where a definition is written (its `SchemaLocation`), never from the
/// site that refers to it, so one definition is one type:
///
/// - the root of a kind file is `Config<kind>` (`ConfigGlobal`, `ConfigProject`, ...); the root
///   of another file is `Config<stem>` (`rule.schema.json` gives `ConfigRule`);
/// - `$defs/<name>` is `Config<Name>` (`ConfigRun`, `ConfigSecurityProfile`);
/// - `.../properties/<key>` is nested in its object's type as `<Key>` (`ConfigRun.Network`);
/// - `items` and `additionalProperties` add `Item` and `Entry` to the name of the array or map
///   (`ConfigImage.ToolsItem`, `ConfigGlobal.Vm.ProfilesEntry`).
///
/// Every field is optional: a file sets only some keys, and required keys are the schema
/// pass's concern. Values the schema pass would refuse but that decode as their Swift
/// type (a `sha256` placeholder, an out-of-range integer) still decode.
struct SwiftTypeEmitter {
    let schemas: SchemaSet

    // MARK: Declarations

    private struct Field {
        let key: String
        let identifier: String
        let type: String
        let note: String?
    }

    private enum Declaration {
        case structure(fields: [Field])
        case enumeration(cases: [(name: String, value: String)])
    }

    private struct Entry {
        let path: [String]
        let location: SchemaLocation
        let note: String?
        let declaration: Declaration
    }

    private final class Registry {
        var entries: [String: Entry] = [:]
    }

    private let registry = Registry()

    init(schemas: SchemaSet) {
        self.schemas = schemas
    }

    /// The whole file.
    func emit() throws(SchemaError) -> String {
        for file in schemas.files where file.root.type == .object {
            _ = try swiftType(of: file.root)
        }
        var out = SwiftWriter()
        out.line("// Generated from schemas/ by aviary-schemagen (tools/schemagen). Do not edit.")
        out.line(
            "// Change a schema, then run `make schemas-write`; `make schemas` fails while this")
        out.line("// file differs from what the schemas generate.")
        out.blank()
        out.raw(Self.supportTypes)
        out.blank()
        out.line("// MARK: - Configuration types")
        let topLevel = registry.entries.values.filter { $0.path.count == 1 }
            .sorted { $0.path[0] < $1.path[0] }
        for entry in topLevel {
            out.blank()
            emitDeclaration(entry, into: &out)
        }
        out.blank()
        try emitKeyTable(into: &out)
        return out.text
    }

    // MARK: Type mapping

    /// The Swift type of a node, registering any declaration it needs.
    private func swiftType(of node: SchemaNode) throws(SchemaError) -> String {
        if let values = node.enumValues {
            guard node.type == nil || node.type == .string else {
                throw SchemaError("\(node.site): only string enums are supported")
            }
            var cases: [(name: String, value: String)] = []
            for value in values {
                guard let text = value.stringValue else {
                    throw SchemaError("\(node.site): only string enums are supported")
                }
                let name = SwiftNaming.lowerCamel(text)
                guard !name.isEmpty, !cases.contains(where: { $0.name == name }) else {
                    throw SchemaError("\(node.site): enum value \(text) has no distinct case name")
                }
                cases.append((name, text))
            }
            return try register(node, declaration: .enumeration(cases: cases))
        }
        if let value = node.constValue {
            switch value {
            case .string: return "String"
            case .integer: return "Int"
            case .number: return "Double"
            case .bool: return "Bool"
            default: throw SchemaError("\(node.site): only scalar const values are supported")
            }
        }
        guard let type = node.type else {
            throw SchemaError("\(node.site): no type")
        }
        switch type {
        case .string: return "String"
        case .integer: return "Int"
        case .number: return "Double"
        case .boolean: return "Bool"
        case .array:
            guard let items = node.items else {
                throw SchemaError("\(node.site): an array needs items")
            }
            return "[\(try swiftType(of: items))]"
        case .object:
            return try objectType(of: node)
        }
    }

    private func objectType(of node: SchemaNode) throws(SchemaError) -> String {
        switch (node.properties.isEmpty, node.additionalProperties) {
        case (false, .forbidden), (false, .unspecified), (true, .forbidden):
            var fields: [Field] = []
            for property in node.properties {
                fields.append(
                    Field(
                        key: property.name,
                        identifier: identifier(forKey: property.name),
                        type: try swiftType(of: property.node),
                        note: property.node.annotations.note))
            }
            return try register(node, declaration: .structure(fields: fields))
        case (true, .schema(let values)):
            return "[String: \(try swiftType(of: values))]"
        case (true, .allowed):
            return "ConfigOpenObject"
        case (true, .unspecified):
            throw SchemaError("\(node.site): an object needs properties or additionalProperties")
        case (false, .schema), (false, .allowed):
            throw SchemaError(
                "\(node.site): properties beside open additionalProperties are not supported")
        }
    }

    private func identifier(forKey key: String) -> String {
        SwiftNaming.isPlainIdentifier(key) ? key : SwiftNaming.lowerCamel(key)
    }

    private func register(
        _ node: SchemaNode, declaration: Declaration
    ) throws(SchemaError) -> String {
        let path = try namePath(for: node.location)
        let name = path.joined(separator: ".")
        if let existing = registry.entries[name] {
            guard existing.location == node.location else {
                throw SchemaError(
                    "\(node.location) and \(existing.location) both map to the type \(name)")
            }
            return name
        }
        let note = (node.definition ?? node).annotations.note
        registry.entries[name] = Entry(
            path: path, location: node.location, note: note, declaration: declaration)
        return name
    }

    /// The Swift type name path of the definition written at `location`.
    private func namePath(for location: SchemaLocation) throws(SchemaError) -> [String] {
        let tokens = location.tokens
        if tokens.isEmpty {
            return [try rootTypeName(location.document)]
        }
        if tokens.count == 2, tokens[0] == "$defs" {
            return ["Config" + SwiftNaming.upperCamel(tokens[1])]
        }
        let parent = SchemaLocation(document: location.document, tokens: Array(tokens.dropLast()))
        switch tokens.last {
        case "items", "additionalProperties":
            var path = try namePath(for: parent)
            let suffix = tokens.last == "items" ? "Item" : "Entry"
            path[path.count - 1] += suffix
            return path
        default:
            guard tokens.count >= 2, tokens[tokens.count - 2] == "properties", let key = tokens.last
            else {
                throw SchemaError("\(location): cannot name a type here")
            }
            let owner = SchemaLocation(
                document: location.document, tokens: Array(tokens.dropLast(2)))
            return try namePath(for: owner) + [SwiftNaming.typeComponent(key)]
        }
    }

    private func rootTypeName(_ document: String) throws(SchemaError) -> String {
        guard let file = schemas.files.first(where: { $0.id == document }) else {
            throw SchemaError("no file with $id \(document)")
        }
        if let kind = file.kind {
            return "Config" + SwiftNaming.upperCamel(kind)
        }
        var stem = String(file.fileName.dropLast(".schema.json".count))
        if let range = stem.range(of: "-v[0-9]+$", options: .regularExpression) {
            stem.removeSubrange(range)
        }
        return "Config" + SwiftNaming.upperCamel(stem)
    }

    // MARK: Writing declarations

    private func emitDeclaration(_ entry: Entry, into out: inout SwiftWriter) {
        guard let name = entry.path.last else { return }
        let source = "Schema: \(entry.location)."
        out.doc(entry.note.map { [$0, source] } ?? [source])
        switch entry.declaration {
        case .enumeration(let cases):
            out.open(
                "public enum \(name): String, Codable, Sendable, Equatable, Hashable, "
                    + "CaseIterable {")
            for item in cases {
                let declared = SwiftNaming.declared(item.name)
                if item.name == item.value {
                    out.line("case \(declared)")
                } else {
                    out.line("case \(declared) = \(SwiftNaming.stringLiteral(item.value))")
                }
            }
            out.close("}")
        case .structure(let fields):
            out.open("public struct \(name): Codable, Sendable, Equatable, Hashable {")
            for field in fields {
                if let note = field.note { out.doc([note]) }
                out.line("public var \(SwiftNaming.declared(field.identifier)): \(field.type)?")
            }
            if !fields.isEmpty { out.blank() }
            emitInitializer(fields, into: &out)
            if fields.contains(where: { $0.identifier != $0.key }) {
                out.blank()
                out.open("private enum CodingKeys: String, CodingKey {")
                for field in fields {
                    let declared = SwiftNaming.declared(field.identifier)
                    if field.identifier == field.key {
                        out.line("case \(declared)")
                    } else {
                        out.line("case \(declared) = \(SwiftNaming.stringLiteral(field.key))")
                    }
                }
                out.close("}")
            }
            let nested = registry.entries.values
                .filter {
                    $0.path.count == entry.path.count + 1 && Array($0.path.dropLast()) == entry.path
                }
                .sorted { $0.path.last ?? "" < $1.path.last ?? "" }
            for child in nested {
                out.blank()
                emitDeclaration(child, into: &out)
            }
            out.close("}")
        }
    }

    private func emitInitializer(_ fields: [Field], into out: inout SwiftWriter) {
        guard !fields.isEmpty else {
            out.line("public init() {}")
            return
        }
        out.open("public init(")
        for (index, field) in fields.enumerated() {
            let comma = index == fields.count - 1 ? "" : ","
            out.line("\(SwiftNaming.declared(field.identifier)): \(field.type)? = nil\(comma)")
        }
        out.dedent()
        out.open(") {")
        for field in fields {
            out.line("self.\(field.identifier) = \(SwiftNaming.declared(field.identifier))")
        }
        out.close("}")
    }

    // MARK: Key table

    private struct KeyRow {
        let path: String
        let node: SchemaNode
    }

    /// Every key path of a kind: each property, walking into objects with properties and into
    /// the values of maps (as `*`), but not into array items, so a list is one key.
    private func keyRows(of node: SchemaNode, prefix: String) -> [KeyRow] {
        var rows: [KeyRow] = []
        for property in node.properties {
            let path = prefix.isEmpty ? property.name : prefix + "." + property.name
            rows.append(KeyRow(path: path, node: property.node))
            let child = property.node
            if child.type == .object {
                if case .schema(let values) = child.additionalProperties {
                    rows += keyRows(of: values, prefix: path + ".*")
                } else {
                    rows += keyRows(of: child, prefix: path)
                }
            }
        }
        return rows
    }

    private func emitKeyTable(into out: inout SwiftWriter) throws(SchemaError) {
        let kinds = schemas.kindFiles
        out.line("// MARK: - Key table")
        out.blank()
        out.doc([
            "Every key path of each configuration kind, read from the schemas: the one place a "
                + "key is defined. `*` stands for any key of a map."
        ])
        out.open("public enum ConfigKeyTable {")
        out.doc(["The key paths of a kind, sorted."])
        out.open("public static func keys(for kind: ConfigKind) -> [ConfigKeyInfo] {")
        out.line("switch kind {")
        for file in kinds {
            let member = SwiftNaming.lowerCamel(file.kind ?? "")
            out.line("case .\(member): return \(member)")
        }
        out.line("}")
        out.close("}")
        for file in kinds {
            let member = SwiftNaming.lowerCamel(file.kind ?? "")
            out.blank()
            out.doc(["The keys of the \(file.kind ?? "") kind (\(file.fileName))."])
            out.open("public static let \(member): [ConfigKeyInfo] = [")
            for row in keyRows(of: file.root, prefix: "") {
                try emitKeyRow(row, into: &out)
            }
            out.close("]")
        }
        out.close("}")
    }

    private func emitKeyRow(_ row: KeyRow, into out: inout SwiftWriter) throws(SchemaError) {
        let annotations = row.node.annotations
        let facts = try PolicyFacts.fields(of: row.node, path: row.path)
        let order = ["G", "A", "P", "R"]
        let names = ["G": ".global", "A": ".agent", "P": ".project", "R": ".run"]
        let levels = (annotations.levels ?? []).sorted {
            (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0)
        }
        let path = "path: \(SwiftNaming.stringLiteral(row.path))"
        let keyClass = "keyClass: \(annotations.keyClass.map { "." + $0 } ?? "nil")"
        let levelList = "levels: [\(levels.compactMap { names[$0] }.joined(separator: ", "))]"
        let defaultValue = row.node.defaultValue.map(SwiftWriter.inline) ?? "nil"
        let hint = "hint: \(annotations.hint.map(SwiftNaming.stringLiteral) ?? "nil")"
        var extras = ""
        if let policyClass = annotations.policyClass { extras += ", policyClass: .\(policyClass)" }
        if let merge = annotations.merge { extras += ", merge: .\(merge)" }
        for fact in facts { extras += ", " + fact }
        if let title = annotations.title {
            extras += ", title: \(SwiftNaming.stringLiteral(title))"
        }
        if let group = annotations.group {
            extras += ", group: \(SwiftNaming.stringLiteral(group))"
        }
        if let help = annotations.help { extras += ", help: \(SwiftNaming.stringLiteral(help))" }
        let single =
            "ConfigKeyInfo(\(path), \(keyClass), \(levelList), defaultValue: \(defaultValue), "
            + "\(hint)\(extras)),"
        if out.fits(single) {
            out.line(single)
            return
        }
        out.open("ConfigKeyInfo(")
        out.line(path + ",")
        out.line(keyClass + ",")
        out.line(levelList + ",")
        if let value = row.node.defaultValue {
            out.literal(label: "defaultValue: ", value: value, suffix: ",")
        } else {
            out.line("defaultValue: nil,")
        }
        out.line(hint + (extras.isEmpty ? "" : ","))
        var fields: [String] = []
        if let policyClass = annotations.policyClass {
            fields.append("policyClass: .\(policyClass)")
        }
        if let merge = annotations.merge { fields.append("merge: .\(merge)") }
        fields += facts
        if let title = annotations.title {
            fields.append("title: \(SwiftNaming.stringLiteral(title))")
        }
        if let group = annotations.group {
            fields.append("group: \(SwiftNaming.stringLiteral(group))")
        }
        if let help = annotations.help {
            fields.append("help: \(SwiftNaming.stringLiteral(help))")
        }
        for (index, field) in fields.enumerated() {
            out.line(field + (index == fields.count - 1 ? "" : ","))
        }
        out.close("),")
    }

    // MARK: Support types

    /// Fixed declarations the generated types use. Kept here so the generated file stands alone.
    static let supportTypes = """
        // MARK: - Support types

        /// A configuration file kind.
        public enum ConfigKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
            case agent = "Agent"
            case baseImage = "BaseImage"
            case global = "Global"
            case policy = "Policy"
            case project = "Project"
        }

        /// One key path of a configuration kind, as the schemas define it.
        public struct ConfigKeyInfo: Sendable, Equatable, Hashable {
            /// The key class: image keys are build settings, run keys run settings.
            public enum KeyClass: String, Sendable, Equatable, Hashable, CaseIterable {
                case run
                case image
            }

            /// `x-aviary-policy`: whether a policy document may name the key.
            public enum PolicyClass: String, Sendable, Equatable, Hashable, CaseIterable {
                /// A policy may force it, default it or allow values for it.
                case policy
                /// The person's own setting; a policy that names it is refused.
                case preference
            }

            /// `x-aviary-merge`: how a policy's list combines with the levels below it.
            public enum MergeRule: String, Sendable, Equatable, Hashable, CaseIterable {
                /// The policy's entries are always present and cannot be removed.
                case add
                /// Under `allow`, every entry of a lower level must match a pattern.
                case ceiling
                /// The policy's list is the list.
                case replace
            }

            /// `x-aviary-applies`: where the key has a meaning.
            public enum Applies: String, Sendable, Equatable, Hashable, CaseIterable {
                /// Only for a run on this Mac.
                case mac
                /// Only for a run on a cluster.
                case cluster
                case both
            }

            /// `x-aviary-part`: which runs have the key.
            public enum Part: String, Sendable, Equatable, Hashable, CaseIterable {
                /// Every run.
                case run
                /// Only a run of an agent; a run of a plain command folds no such key.
                case agent
            }

            /// `x-aviary-order`: which of two values of the key is the stricter one.
            public enum Order: Sendable, Equatable, Hashable {
                /// No value is known to be stricter than another one.
                case none
                /// The lower number or size.
                case lower
                /// The higher number.
                case higher
                /// The list that holds every entry of the other one and more.
                case more
                /// The list whose entries are all in the other one.
                case fewer
                /// Chains of values, each from the strictest to the most open. Two values that
                /// stand in no chain together have no order.
                case chains([[JSONValue]])
            }

            /// A level that may set the key.
            public enum Level: String, Sendable, Equatable, Hashable, CaseIterable {
                case global = "G"
                case agent = "A"
                case project = "P"
                case run = "R"
            }

            /// The dotted key path, such as `run.network.mode`; `*` stands for any key of a map.
            public let path: String
            /// `x-aviary-class`, or nil for keys outside the run and image sections.
            public let keyClass: KeyClass?
            /// `x-aviary-levels`, in the order G, A, P, R; empty when the schema gives none.
            public let levels: [Level]
            /// The schema's `default`, or nil when it gives none.
            public let defaultValue: JSONValue?
            /// `x-aviary-hint`, the fix hint of a validation error.
            public let hint: String?
            /// `x-aviary-policy`, or nil for keys that are identity or structure.
            public let policyClass: PolicyClass?
            /// `x-aviary-merge`, or nil for keys that are not lists of class policy.
            public let merge: MergeRule?
            /// `x-aviary-applies`; every key of class policy has one, no other key does.
            public let applies: Applies?
            /// `x-aviary-part`, as `applies`.
            public let part: Part?
            /// `x-aviary-order`, as `applies`.
            public let order: Order?
            /// `x-aviary-order-why`: one line on why the order holds, or why there is none.
            public let orderReason: String?
            /// `x-aviary-title`: the short title of the key in the settings pages.
            public let title: String?
            /// `x-aviary-group`: the group of the key, one name of `RunSettingGroupName`.
            public let group: String?
            /// `x-aviary-help`: one line saying what the key does and its effect.
            public let help: String?

            public init(
                path: String,
                keyClass: KeyClass?,
                levels: [Level],
                defaultValue: JSONValue?,
                hint: String?,
                policyClass: PolicyClass? = nil,
                merge: MergeRule? = nil,
                applies: Applies? = nil,
                part: Part? = nil,
                order: Order? = nil,
                orderReason: String? = nil,
                title: String? = nil,
                group: String? = nil,
                help: String? = nil
            ) {
                self.path = path
                self.keyClass = keyClass
                self.levels = levels
                self.defaultValue = defaultValue
                self.hint = hint
                self.policyClass = policyClass
                self.merge = merge
                self.applies = applies
                self.part = part
                self.order = order
                self.orderReason = orderReason
                self.title = title
                self.group = group
                self.help = help
            }
        }

        /// An object whose members the schema leaves open (`additionalProperties: true`), such as
        /// the `definition` of an Agent file. Its members stay untyped JSON.
        public struct ConfigOpenObject: Codable, Sendable, Equatable, Hashable {
            public var members: [String: JSONValue]

            public init(members: [String: JSONValue] = [:]) {
                self.members = members
            }

            public init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: ConfigMemberKey.self)
                var members: [String: JSONValue] = [:]
                for key in container.allKeys {
                    members[key.stringValue] = try container.decode(ConfigJSONBox.self, forKey: key).value
                }
                self.members = members
            }

            public func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: ConfigMemberKey.self)
                for key in members.keys.sorted() {
                    if let value = members[key] {
                        try container.encode(ConfigJSONBox(value), forKey: ConfigMemberKey(key))
                    }
                }
            }
        }

        /// A coding key for any member name.
        private struct ConfigMemberKey: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }

            init(_ name: String) {
                self.stringValue = name
            }

            init?(stringValue: String) {
                self.stringValue = stringValue
            }

            init?(intValue: Int) {
                return nil
            }
        }

        /// Codable form of a `JSONValue`.
        private struct ConfigJSONBox: Codable {
            let value: JSONValue

            init(_ value: JSONValue) {
                self.value = value
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                if container.decodeNil() {
                    value = .null
                } else if let bool = try? container.decode(Bool.self) {
                    value = .bool(bool)
                } else if let number = try? container.decode(Double.self) {
                    value = .number(number)
                } else if let string = try? container.decode(String.self) {
                    value = .string(string)
                } else if let array = try? container.decode([ConfigJSONBox].self) {
                    value = .array(array.map(\\.value))
                } else {
                    let object = try container.decode([String: ConfigJSONBox].self)
                    value = .object(object.mapValues(\\.value))
                }
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch value {
                case .null: try container.encodeNil()
                case .bool(let bool): try container.encode(bool)
                case .number(let number): try container.encode(number)
                case .string(let string): try container.encode(string)
                case .array(let array): try container.encode(array.map(ConfigJSONBox.init))
                case .object(let object): try container.encode(object.mapValues(ConfigJSONBox.init))
                }
            }
        }
        """
}

/// Builds the output text with four-space indentation.
struct SwiftWriter {
    private(set) var text = ""
    private var indent = 0
    static let width = 100

    private var prefix: String { String(repeating: " ", count: indent * 4) }

    mutating func line(_ content: String) {
        text += prefix + content + "\n"
    }

    /// True when `content` fits on one line at the current indentation.
    func fits(_ content: String) -> Bool {
        indent * 4 + content.count <= Self.width
    }

    mutating func blank() {
        if !text.hasSuffix("\n\n") { text += "\n" }
    }

    /// Writes a block of text that is already indented from column 0.
    mutating func raw(_ block: String) {
        for line in block.split(separator: "\n", omittingEmptySubsequences: false) {
            text += line.isEmpty ? "\n" : prefix + line + "\n"
        }
    }

    mutating func open(_ content: String) {
        line(content)
        indent += 1
    }

    mutating func close(_ content: String) {
        dedent()
        line(content)
    }

    mutating func dedent() {
        indent = max(0, indent - 1)
    }

    /// A documentation comment, each paragraph wrapped to the line width.
    mutating func doc(_ paragraphs: [String]) {
        let available = Self.width - indent * 4 - 4
        for (index, paragraph) in paragraphs.enumerated() {
            if index > 0 { line("///") }
            var current = ""
            for word in paragraph.split(separator: " ") {
                if current.isEmpty {
                    current = String(word)
                } else if current.count + 1 + word.count <= available {
                    current += " " + word
                } else {
                    line("/// " + current)
                    current = String(word)
                }
            }
            if !current.isEmpty { line("/// " + current) }
        }
    }

    /// A `JSONValue` literal after `label`, on one line when it fits, otherwise with one element
    /// per line.
    mutating func literal(label: String, value: SchemaJSON, suffix: String) {
        let single = Self.inline(value)
        // swift-format breaks a collection that ends exactly at the line width.
        var room = Self.width
        if case .array = value { room -= 1 }
        if indent * 4 + label.count + single.count + suffix.count <= room {
            line(label + single + suffix)
            return
        }
        switch value {
        case .array(let elements):
            open(label + "[")
            for element in elements {
                literal(label: "", value: element, suffix: ",")
            }
            close("]" + suffix)
        case .object(let members):
            open(label + "[")
            for key in members.keys.sorted() {
                if let member = members[key] {
                    literal(
                        label: SwiftNaming.stringLiteral(key) + ": ", value: member, suffix: ",")
                }
            }
            close("]" + suffix)
        default:
            line(label + single + suffix)
        }
    }

    /// A `JSONValue` literal on one line. JSON null is `.null`, since a bare `nil` would mean
    /// "no default".
    static func inline(_ value: SchemaJSON) -> String {
        switch value {
        case .null: return ".null"
        case .bool(let bool): return bool ? "true" : "false"
        case .integer(let integer): return SwiftNaming.integerLiteral(integer)
        case .number(let number): return "\(number)"
        case .string(let string): return SwiftNaming.stringLiteral(string)
        case .array(let elements):
            return "[" + elements.map(inline).joined(separator: ", ") + "]"
        case .object(let members):
            if members.isEmpty { return "[:]" }
            let parts = members.keys.sorted().compactMap { key in
                members[key].map { SwiftNaming.stringLiteral(key) + ": " + inline($0) }
            }
            return "[" + parts.joined(separator: ", ") + "]"
        }
    }
}
