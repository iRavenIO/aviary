import Foundation

/// Reads schemas/ into a `SchemaSet` (see SchemaModel.swift for the model and its rules).
///
/// Only the keyword subset the configuration schemas use is supported. Any other keyword, an
/// unknown `x-aviary-*` annotation, or a supported keyword in a place or form the generator
/// does not handle is an error, so a schema change can't be silently ignored.
final class SchemaLoader {
    static let draft = "https://json-schema.org/draft/2020-12/schema"

    /// Keywords allowed only at the root of a file.
    static let rootKeywords: Set<String> = ["$schema", "$id", "$defs"]

    /// Keywords allowed in any schema object.
    static let schemaKeywords: Set<String> = [
        "type", "properties", "additionalProperties", "required", "enum", "const", "items",
        "$ref", "minimum", "maximum", "maxItems", "pattern", "default",
    ]

    /// The `x-aviary-*` annotations.
    static let annotationKeywords: Set<String> = [
        "x-aviary-levels", "x-aviary-class", "x-aviary-hint", "x-aviary-note", "x-aviary-spec",
        "x-aviary-allowed-keys", "x-aviary-key-pattern", "x-aviary-policy", "x-aviary-merge",
        "x-aviary-title", "x-aviary-group", "x-aviary-help", "x-aviary-applies", "x-aviary-part",
        "x-aviary-order", "x-aviary-order-why",
    ]

    /// Keywords allowed beside a `$ref`. Others would change the referenced definition at one
    /// site, which the model does not represent.
    static let referenceSiblings: Set<String> = annotationKeywords.union(["$ref", "default"])

    static let levelLetters: Set<String> = ["G", "A", "P", "R"]
    static let keyClasses: Set<String> = ["run", "image"]
    /// `x-aviary-policy`: whether a policy may name the key.
    static let policyClasses: Set<String> = ["policy", "preference"]
    /// `x-aviary-merge`: how a policy's list combines with the levels below it.
    static let mergeRules: Set<String> = ["add", "ceiling", "replace"]
    /// `x-aviary-group`: the groups of the settings pages. The same list is
    /// `RunSettingGroupName` in AviaryKit; a unit test keeps the two equal.
    static let settingGroups: Set<String> = [
        "Agent", "Context", "Virtual machine", "Network", "Firewall", "Ports", "Folders", "Image",
        "App",
        "Changes", "Security", "Storage", "Images", "Integrations", "Features", "Access", "Log",
        "Advanced",
    ]

    private struct Document {
        let fileName: String
        let id: String
        let raw: [String: SchemaJSON]
    }

    private var documents: [String: Document] = [:]
    private var cache: [SchemaLocation: SchemaNode] = [:]
    private var resolving: [SchemaLocation] = []

    private init() {}

    /// Loads every `*.schema.json` file of `directory`.
    static func load(directory: URL) throws(SchemaError) -> SchemaSet {
        let loader = SchemaLoader()
        return try loader.loadAll(directory: directory)
    }

    private func loadAll(directory: URL) throws(SchemaError) -> SchemaSet {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .filter { $0.hasSuffix(".schema.json") }
                .sorted()
        } catch {
            throw SchemaError("cannot list \(directory.path): \(error.localizedDescription)")
        }
        guard !names.isEmpty else {
            throw SchemaError("no *.schema.json files in \(directory.path)")
        }
        var order: [String] = []
        for name in names {
            let document = try readDocument(directory.appendingPathComponent(name), name: name)
            if let other = documents[document.id] {
                throw SchemaError("\(name) and \(other.fileName) share the $id \(document.id)")
            }
            documents[document.id] = document
            order.append(document.id)
            try checkKeywords(
                document.raw, at: SchemaLocation(document: document.id, tokens: []), isRoot: true)
        }
        var files: [SchemaFile] = []
        for id in order {
            guard let document = documents[id] else { continue }
            let rootLocation = SchemaLocation(document: id, tokens: [])
            let root = try node(at: rootLocation)
            var definitions: [(name: String, node: SchemaNode)] = []
            for name in (document.raw["$defs"]?.objectValue ?? [:]).keys.sorted() {
                definitions.append((name, try node(at: rootLocation.appending("$defs", name))))
            }
            files.append(
                SchemaFile(
                    fileName: document.fileName, id: id, root: root, definitions: definitions))
        }
        return SchemaSet(files: files)
    }

    private func readDocument(_ url: URL, name: String) throws(SchemaError) -> Document {
        let parsed: Any
        do {
            let data = try Data(contentsOf: url)
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw SchemaError("\(name): cannot read JSON: \(error.localizedDescription)")
        }
        guard case .object(let raw) = try SchemaJSON.from(foundation: parsed) else {
            throw SchemaError("\(name): the root is not a JSON object")
        }
        guard raw["$schema"]?.stringValue == Self.draft else {
            throw SchemaError("\(name): $schema must be \(Self.draft)")
        }
        guard let id = raw["$id"]?.stringValue, URL(string: id)?.scheme != nil else {
            throw SchemaError("\(name): no absolute $id")
        }
        guard id.hasSuffix("/" + name) else {
            throw SchemaError("\(name): $id \(id) does not end with the file name")
        }
        return Document(fileName: name, id: id, raw: raw)
    }

    // MARK: Keyword check

    private func checkKeywords(
        _ object: [String: SchemaJSON], at location: SchemaLocation, isRoot: Bool
    ) throws(SchemaError) {
        for key in object.keys.sorted() {
            if key.hasPrefix("x-aviary-") {
                guard Self.annotationKeywords.contains(key) else {
                    throw SchemaError("\(location): unknown annotation `\(key)`")
                }
            } else if Self.rootKeywords.contains(key) {
                guard isRoot else {
                    throw SchemaError("\(location): `\(key)` is supported only at a file's root")
                }
            } else if !Self.schemaKeywords.contains(key) {
                throw SchemaError("\(location): unsupported keyword `\(key)`")
            }
        }
        if object["$ref"] != nil {
            for key in object.keys.sorted() where !Self.referenceSiblings.contains(key) {
                throw SchemaError(
                    "\(location): `\(key)` beside $ref is not supported; "
                        + "only default and x-aviary-* annotations may stand beside it")
            }
        }
        for keyword in ["properties", "$defs"] {
            guard let members = object[keyword] else { continue }
            guard case .object(let map) = members else {
                throw SchemaError("\(location): `\(keyword)` must be an object")
            }
            for name in map.keys.sorted() {
                guard case .object(let child) = map[name] else {
                    throw SchemaError("\(location)/\(keyword)/\(name): not a schema object")
                }
                try checkKeywords(child, at: location.appending(keyword, name), isRoot: false)
            }
        }
        if let items = object["items"] {
            guard case .object(let child) = items else {
                throw SchemaError("\(location): `items` must be one schema object")
            }
            try checkKeywords(child, at: location.appending("items"), isRoot: false)
        }
        switch object["additionalProperties"] {
        case nil, .bool:
            break
        case .object(let child):
            try checkKeywords(child, at: location.appending("additionalProperties"), isRoot: false)
        default:
            throw SchemaError("\(location): `additionalProperties` must be a boolean or a schema")
        }
    }

    // MARK: Nodes

    private func node(at location: SchemaLocation) throws(SchemaError) -> SchemaNode {
        if let cached = cache[location] { return cached }
        guard !resolving.contains(location) else {
            let cycle = (resolving + [location]).map(\.description).joined(separator: " -> ")
            throw SchemaError("recursive $ref is not supported: \(cycle)")
        }
        resolving.append(location)
        defer { resolving.removeLast() }

        let raw = try rawObject(at: location)
        let annotations = try parseAnnotations(raw, at: location)
        let built: SchemaNode
        if let reference = raw["$ref"] {
            guard let text = reference.stringValue else {
                throw SchemaError("\(location): $ref must be a string")
            }
            let target = try resolve(text, from: location)
            built = try node(at: target).referenced(
                from: location, reference: text, defaultValue: raw["default"],
                annotations: annotations)
        } else {
            built = try buildNode(raw, at: location, annotations: annotations)
        }
        cache[location] = built
        return built
    }

    private func buildNode(
        _ raw: [String: SchemaJSON], at location: SchemaLocation, annotations: SchemaAnnotations
    ) throws(SchemaError) -> SchemaNode {
        var type: SchemaType?
        if let value = raw["type"] {
            guard let text = value.stringValue, let parsed = SchemaType(rawValue: text) else {
                throw SchemaError(
                    "\(location): `type` must be one of object, array, string, "
                        + "integer, number, boolean")
            }
            type = parsed
        }

        var required: [String] = []
        if let value = raw["required"] {
            guard let list = value.arrayValue else {
                throw SchemaError("\(location): `required` must be an array")
            }
            for entry in list {
                guard let name = entry.stringValue else {
                    throw SchemaError("\(location): `required` must list strings")
                }
                required.append(name)
            }
        }

        let propertyNames = (raw["properties"]?.objectValue ?? [:]).keys.sorted()
        for name in required where !propertyNames.contains(name) {
            throw SchemaError("\(location): required key `\(name)` is not in properties")
        }
        var properties: [SchemaProperty] = []
        for name in propertyNames {
            let child = try node(at: location.appending("properties", name))
            properties.append(
                SchemaProperty(name: name, node: child, isRequired: required.contains(name)))
        }

        let additional: AdditionalProperties
        switch raw["additionalProperties"] {
        case nil: additional = .unspecified
        case .bool(false): additional = .forbidden
        case .bool(true): additional = .allowed
        default: additional = .schema(try node(at: location.appending("additionalProperties")))
        }

        let items = raw["items"] == nil ? nil : try node(at: location.appending("items"))

        var enumValues: [SchemaJSON]?
        if let value = raw["enum"] {
            guard let list = value.arrayValue, !list.isEmpty else {
                throw SchemaError("\(location): `enum` must be a non-empty array")
            }
            guard Set(list).count == list.count else {
                throw SchemaError("\(location): `enum` lists a value twice")
            }
            enumValues = list
        }

        for keyword in ["minimum", "maximum"] {
            if let value = raw[keyword], !value.isNumber {
                throw SchemaError("\(location): `\(keyword)` must be a number")
            }
        }

        if let value = raw["maxItems"] {
            guard case .integer(let most) = value, most >= 0, type == .array else {
                throw SchemaError("\(location): `maxItems` must be a count, on an array")
            }
        }

        var pattern: String?
        if let value = raw["pattern"] {
            guard let text = value.stringValue else {
                throw SchemaError("\(location): `pattern` must be a string")
            }
            try checkRegularExpression(text, at: location, keyword: "pattern")
            pattern = text
        }

        return SchemaNode(
            location: location,
            site: location,
            reference: nil,
            definition: nil,
            type: type,
            properties: properties,
            additionalProperties: additional,
            items: items,
            enumValues: enumValues,
            constValue: raw["const"],
            minimum: raw["minimum"],
            maximum: raw["maximum"],
            maxItems: raw["maxItems"],
            pattern: pattern,
            defaultValue: raw["default"],
            annotations: annotations
        )
    }

    private func parseAnnotations(
        _ raw: [String: SchemaJSON], at location: SchemaLocation
    ) throws(SchemaError) -> SchemaAnnotations {
        func string(_ key: String) throws(SchemaError) -> String? {
            guard let value = raw[key] else { return nil }
            guard let text = value.stringValue else {
                throw SchemaError("\(location): `\(key)` must be a string")
            }
            return text
        }

        var annotations = SchemaAnnotations()
        annotations.hint = try string("x-aviary-hint")
        annotations.note = try string("x-aviary-note")
        annotations.spec = try string("x-aviary-spec")
        annotations.keyPattern = try string("x-aviary-key-pattern")
        if let pattern = annotations.keyPattern {
            try checkRegularExpression(pattern, at: location, keyword: "x-aviary-key-pattern")
        }
        annotations.keyClass = try string("x-aviary-class")
        if let keyClass = annotations.keyClass, !Self.keyClasses.contains(keyClass) {
            throw SchemaError("\(location): `x-aviary-class` must be run or image")
        }
        annotations.policyClass = try string("x-aviary-policy")
        if let policyClass = annotations.policyClass, !Self.policyClasses.contains(policyClass) {
            throw SchemaError("\(location): `x-aviary-policy` must be policy or preference")
        }
        annotations.title = try string("x-aviary-title")
        annotations.group = try string("x-aviary-group")
        if let group = annotations.group, !Self.settingGroups.contains(group) {
            throw SchemaError("\(location): `x-aviary-group` \(group) is not a known group")
        }
        annotations.help = try string("x-aviary-help")
        // `PolicyFacts` checks these four where the key table is made, with the key's type.
        annotations.applies = try string("x-aviary-applies")
        annotations.part = try string("x-aviary-part")
        annotations.order = raw["x-aviary-order"]
        annotations.orderWhy = try string("x-aviary-order-why")
        annotations.merge = try string("x-aviary-merge")
        if let merge = annotations.merge {
            guard Self.mergeRules.contains(merge) else {
                throw SchemaError("\(location): `x-aviary-merge` must be add, ceiling or replace")
            }
            guard raw["type"]?.stringValue == "array" || raw["$ref"] != nil else {
                throw SchemaError("\(location): `x-aviary-merge` belongs on a list key")
            }
        }
        if let value = raw["x-aviary-levels"] {
            annotations.levels = try levelList(value, at: location, key: "x-aviary-levels")
        }
        if let value = raw["x-aviary-allowed-keys"] {
            guard let map = value.objectValue else {
                throw SchemaError("\(location): `x-aviary-allowed-keys` must be an object")
            }
            var allowed: [String: [String]] = [:]
            for letter in map.keys.sorted() {
                guard Self.levelLetters.contains(letter), let list = map[letter]?.arrayValue else {
                    throw SchemaError(
                        "\(location): `x-aviary-allowed-keys` maps G, A, P or R to a list")
                }
                var keys: [String] = []
                for entry in list {
                    guard let key = entry.stringValue else {
                        throw SchemaError("\(location): `x-aviary-allowed-keys` lists strings")
                    }
                    keys.append(key)
                }
                allowed[letter] = keys
            }
            annotations.allowedKeys = allowed
        }
        return annotations
    }

    private func levelList(
        _ value: SchemaJSON, at location: SchemaLocation, key: String
    ) throws(SchemaError) -> [String] {
        guard let list = value.arrayValue else {
            throw SchemaError("\(location): `\(key)` must be an array")
        }
        var letters: [String] = []
        for entry in list {
            guard let letter = entry.stringValue, Self.levelLetters.contains(letter),
                !letters.contains(letter)
            else {
                throw SchemaError("\(location): `\(key)` lists G, A, P or R, each once")
            }
            letters.append(letter)
        }
        return letters
    }

    private func checkRegularExpression(
        _ pattern: String, at location: SchemaLocation, keyword: String
    ) throws(SchemaError) {
        do {
            _ = try NSRegularExpression(pattern: pattern)
        } catch {
            throw SchemaError("\(location): `\(keyword)` is not a valid regular expression")
        }
    }

    // MARK: References and pointers

    /// Resolves a `$ref` against the `$id` of the file it appears in.
    private func resolve(
        _ reference: String, from location: SchemaLocation
    ) throws(SchemaError) -> SchemaLocation {
        guard let base = URL(string: location.document),
            let url = URL(string: reference, relativeTo: base)?.absoluteURL,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            throw SchemaError("\(location): cannot resolve $ref \(reference)")
        }
        let fragment = components.fragment ?? ""
        components.fragment = nil
        guard let document = components.string, documents[document] != nil else {
            throw SchemaError("\(location): $ref \(reference) names no file in schemas/")
        }
        if fragment.isEmpty {
            return SchemaLocation(document: document, tokens: [])
        }
        guard fragment.hasPrefix("/") else {
            throw SchemaError(
                "\(location): $ref \(reference): only JSON pointer fragments "
                    + "are supported, not anchors")
        }
        let tokens = fragment.split(separator: "/", omittingEmptySubsequences: false)
            .dropFirst()
            .map {
                $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(
                    of: "~0", with: "~")
            }
        let target = SchemaLocation(document: document, tokens: tokens)
        do {
            _ = try rawObject(at: target)
        } catch {
            throw SchemaError("\(location): $ref \(reference) does not resolve: \(error)")
        }
        return target
    }

    /// The raw schema object at `location`. The pointer may only step through schema positions:
    /// `$defs/<name>` (first), `properties/<name>`, `items` and `additionalProperties`.
    private func rawObject(
        at location: SchemaLocation
    ) throws(SchemaError) -> [String: SchemaJSON] {
        guard let document = documents[location.document] else {
            throw SchemaError("\(location): no such file")
        }
        var current = document.raw
        var index = 0
        let tokens = location.tokens
        while index < tokens.count {
            let token = tokens[index]
            let next: SchemaJSON?
            switch token {
            case "properties", "$defs":
                guard index + 1 < tokens.count, token == "properties" || index == 0 else {
                    throw SchemaError("\(location): the pointer does not name a schema")
                }
                next = current[token]?.objectValue?[tokens[index + 1]]
                index += 2
            case "items", "additionalProperties":
                next = current[token]
                index += 1
            default:
                throw SchemaError("\(location): the pointer does not name a schema")
            }
            guard case .object(let object) = next else {
                throw SchemaError("\(location): no schema object at this pointer")
            }
            current = object
        }
        return current
    }
}
