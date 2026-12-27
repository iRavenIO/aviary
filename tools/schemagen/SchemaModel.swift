// The schema model: the parsed, reference-resolved tree of every file in schemas/.
//
// The generator works in two stages that share nothing but this model:
//
//   1. `SchemaLoader` reads the files with `JSONSerialization`, refuses any keyword outside the
//      supported subset (see `SchemaLoader.supportedKeywords`), resolves every `$ref` and builds
//      `SchemaNode` trees. It knows nothing about Swift.
//   2. Emitters walk the model and write Swift. `SwiftTypeEmitter` writes the configuration
//      types and the key table. A checks emitter is meant to sit beside it and
//      read the same model; nothing in the model is specific to type generation.
//
// Resolution rules:
//
// - A `$ref` is resolved against the `$id` of the file it appears in (all files share the base
//   `https://iraven.io/aviary/schemas/`). The fragment is a JSON pointer into the target file,
//   which may go deeper than `$defs/<name>`, such as `#/$defs/image/properties/packages`.
// - A node reached through a `$ref` is the target's node with the referring site's own `default`
//   and `x-aviary-*` annotations laid over it (draft 2020-12 applies both). Its `location` stays
//   the target's, so two sites referring to the same definition share one Swift type; its
//   `site` is where it was reached. No other keyword may stand beside a `$ref`.
// - Recursive references are refused; the schemas have none.
// - `properties` are kept sorted by name, so every walk of the model is deterministic.

/// Where a schema node is written: the absolute URI of its file (`$id`) and a JSON pointer,
/// kept as unescaped reference tokens.
struct SchemaLocation: Hashable, Comparable, CustomStringConvertible {
    let document: String
    let tokens: [String]

    /// The file name part of `document`, such as `defs-v1.schema.json`.
    var fileName: String {
        document.split(separator: "/").last.map(String.init) ?? document
    }

    /// The JSON pointer, such as `/$defs/run/properties/profile`.
    var pointer: String {
        tokens.map {
            "/"
                + $0.replacingOccurrences(of: "~", with: "~0")
                .replacingOccurrences(of: "/", with: "~1")
        }.joined()
    }

    var description: String { "\(fileName)#\(pointer)" }

    func appending(_ more: String...) -> SchemaLocation {
        SchemaLocation(document: document, tokens: tokens + more)
    }

    static func < (lhs: SchemaLocation, rhs: SchemaLocation) -> Bool {
        if lhs.document != rhs.document { return lhs.document < rhs.document }
        return lhs.tokens.lexicographicallyPrecedes(rhs.tokens)
    }
}

/// The `type` keyword. Only single types are supported, not type arrays.
enum SchemaType: String {
    case object, array, string, integer, number, boolean
}

/// The `additionalProperties` keyword of an object.
enum AdditionalProperties {
    /// Not written. Treated like `false` for objects with `properties`.
    case unspecified
    /// `false`: a closed object.
    case forbidden
    /// `true`: any members, untyped (the Agent `definition` object).
    case allowed
    /// A schema: a map whose keys are free (see `SchemaAnnotations.keyPattern`) and whose values
    /// follow the schema.
    case schema(SchemaNode)
}

/// The `x-aviary-*` annotations of a node.
struct SchemaAnnotations {
    /// `x-aviary-levels`: the levels that may set the key, as letters `G`, `A`, `P`, `R`.
    var levels: [String]?
    /// `x-aviary-class`: `run` or `image`.
    var keyClass: String?
    /// `x-aviary-hint`: the fix hint shown with a validation error.
    var hint: String?
    /// `x-aviary-note`: free text.
    var note: String?
    /// `x-aviary-spec`: numbers that group related keys. No program reads their meaning.
    var spec: String?
    /// `x-aviary-allowed-keys`: per level letter, the key paths that level may set.
    var allowedKeys: [String: [String]]?
    /// `x-aviary-key-pattern`: the pattern every key of a map must match.
    var keyPattern: String?
    /// `x-aviary-policy`: `policy` (a policy may name the key) or `preference` (it may not).
    var policyClass: String?
    /// `x-aviary-merge`: `add`, `ceiling` or `replace`, on a list key of class policy.
    var merge: String?
    /// `x-aviary-applies`: the places where the key has a meaning, `mac`, `cluster` or `both`.
    var applies: String?
    /// `x-aviary-part`: `run` (every run) or `agent` (only a run of an agent).
    var part: String?
    /// `x-aviary-order`: which of two values is the stricter one (see `PolicyFacts`).
    var order: SchemaJSON?
    /// `x-aviary-order-why`: one line saying why that order holds, or why there is none.
    var orderWhy: String?
    /// `x-aviary-title`: the short title of the key in the settings pages.
    var title: String?
    /// `x-aviary-group`: the group of the key in the settings pages.
    var group: String?
    /// `x-aviary-help`: one line saying what the key does and its effect.
    var help: String?

    /// These annotations with every field that `site` sets taken from `site`.
    func overlaid(by site: SchemaAnnotations) -> SchemaAnnotations {
        SchemaAnnotations(
            levels: site.levels ?? levels,
            keyClass: site.keyClass ?? keyClass,
            hint: site.hint ?? hint,
            note: site.note ?? note,
            spec: site.spec ?? spec,
            allowedKeys: site.allowedKeys ?? allowedKeys,
            keyPattern: site.keyPattern ?? keyPattern,
            policyClass: site.policyClass ?? policyClass,
            merge: site.merge ?? merge,
            applies: site.applies ?? applies,
            part: site.part ?? part,
            order: site.order ?? order,
            orderWhy: site.orderWhy ?? orderWhy,
            title: site.title ?? title,
            group: site.group ?? group,
            help: site.help ?? help
        )
    }
}

/// One named member of an object node.
struct SchemaProperty {
    let name: String
    let node: SchemaNode
    let isRequired: Bool
}

/// One schema object, with every `$ref` below it resolved.
final class SchemaNode {
    /// Where the definition is written: the target of a `$ref`, or the node itself.
    let location: SchemaLocation
    /// Where this node was reached; equal to `location` unless it came through a `$ref`.
    let site: SchemaLocation
    /// The `$ref` text at `site`, when the node came through one.
    let reference: String?
    /// The definition at `location` without the site's overlay, when the node came through a
    /// `$ref`; nil otherwise.
    let definition: SchemaNode?
    let type: SchemaType?
    /// Sorted by name.
    let properties: [SchemaProperty]
    let additionalProperties: AdditionalProperties
    let items: SchemaNode?
    /// The `enum` values in the order the schema lists them.
    let enumValues: [SchemaJSON]?
    let constValue: SchemaJSON?
    let minimum: SchemaJSON?
    let maximum: SchemaJSON?
    let maxItems: SchemaJSON?
    let pattern: String?
    let defaultValue: SchemaJSON?
    let annotations: SchemaAnnotations

    init(
        location: SchemaLocation,
        site: SchemaLocation,
        reference: String?,
        definition: SchemaNode?,
        type: SchemaType?,
        properties: [SchemaProperty],
        additionalProperties: AdditionalProperties,
        items: SchemaNode?,
        enumValues: [SchemaJSON]?,
        constValue: SchemaJSON?,
        minimum: SchemaJSON?,
        maximum: SchemaJSON?,
        maxItems: SchemaJSON?,
        pattern: String?,
        defaultValue: SchemaJSON?,
        annotations: SchemaAnnotations
    ) {
        self.location = location
        self.site = site
        self.reference = reference
        self.definition = definition
        self.type = type
        self.properties = properties
        self.additionalProperties = additionalProperties
        self.items = items
        self.enumValues = enumValues
        self.constValue = constValue
        self.minimum = minimum
        self.maximum = maximum
        self.maxItems = maxItems
        self.pattern = pattern
        self.defaultValue = defaultValue
        self.annotations = annotations
    }

    /// The node as reached from `site` through `reference`, with the site's `default` and
    /// annotations laid over this definition.
    func referenced(
        from site: SchemaLocation,
        reference: String,
        defaultValue siteDefault: SchemaJSON?,
        annotations siteAnnotations: SchemaAnnotations
    ) -> SchemaNode {
        SchemaNode(
            location: location,
            site: site,
            reference: reference,
            definition: definition ?? self,
            type: type,
            properties: properties,
            additionalProperties: additionalProperties,
            items: items,
            enumValues: enumValues,
            constValue: constValue,
            minimum: minimum,
            maximum: maximum,
            maxItems: maxItems,
            pattern: pattern,
            defaultValue: siteDefault ?? defaultValue,
            annotations: annotations.overlaid(by: siteAnnotations)
        )
    }

    func property(named name: String) -> SchemaNode? {
        properties.first { $0.name == name }?.node
    }
}

/// One file of schemas/.
struct SchemaFile {
    /// Such as `config-global-v1.schema.json`.
    let fileName: String
    /// The `$id`.
    let id: String
    let root: SchemaNode
    /// The `$defs` of the file, sorted by name.
    let definitions: [(name: String, node: SchemaNode)]

    /// The `kind` the file describes (the `const` of its `kind` property), such as `Global`,
    /// or nil for files that are not a configuration kind (`defs-v1`, `rule`).
    var kind: String? {
        root.property(named: "kind")?.constValue?.stringValue
    }
}

/// Every file of schemas/, sorted by file name.
struct SchemaSet {
    let files: [SchemaFile]

    /// The files that describe a configuration kind, sorted by kind name.
    var kindFiles: [SchemaFile] {
        files.filter { $0.kind != nil }.sorted { ($0.kind ?? "") < ($1.kind ?? "") }
    }
}
