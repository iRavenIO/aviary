import AviaryKit
import Foundation

/// The effective configuration of one run (spec 13.3): the folded tree, frozen at run start,
/// with its canonical JSON, its `configHash` and the origin of every key. Code reads
/// configuration only through this value (spec 15.7).
///
/// The value is immutable. Its stored forms are computed once, when it is made:
/// - `canonicalJSON`: the tree as RFC 8785 JSON (ruling Q8). Marks, file paths, origins and the
///   order of mapping keys are not part of it, and nothing in it depends on the clock, so the
///   same configuration gives the same bytes on every run. This is the `effectiveConfig` column
///   of `runs` (spec 13.10).
/// - `configHash`: the SHA-256 of `canonicalJSON`, as lowercase hex (the `configHash` column).
/// - `originsJSON`: the origin of every key, as RFC 8785 JSON (the `configOrigins` column). It
///   holds file paths and marks, so it is kept apart from the hash.
///
/// Spec 13.8 allows one change after the freeze: an allow rule added through Allow during the
/// run. `addingAllowRule(_:writtenAt:)` is that one path, and it returns a new value; this one
/// never changes. Applying any other change to a running run is spec TODO-9 and has no path.
///
/// Known limit (amendment B7, question Q14, open): the Standard VM profile's memory default
/// depends on the Mac's physical memory, so identical files give a different `configHash` on a
/// Mac with a different amount of memory.
public struct EffectiveConfig: Sendable, Equatable {
    /// The effective tree. Values keep the marks of the file they came from; the hash ignores
    /// them.
    public let tree: ConfigNode
    /// The origin record of every key.
    public let origins: EffectiveOrigins
    /// The tree as RFC 8785 canonical JSON.
    public let canonicalJSON: Data
    /// The SHA-256 of `canonicalJSON`, 64 lowercase hex characters.
    public let configHash: String
    /// The origin of every key as RFC 8785 JSON (see `originsJSONValue(of:)` for its shape).
    public let originsJSON: Data
    /// The ids of the allow rules added during the run (spec 13.8), oldest first. Empty for a
    /// value straight from the builder.
    public let allowRulesAddedDuringRun: [String]

    /// The whole tree read through the Global type, whose sections cover every top-level key of
    /// the effective tree except `image`: `run`, `vm`, `images`, `storage`, `security`, `app`,
    /// `agents`, `integrations` and `advanced`.
    public let settings: ConfigGlobal
    /// The build settings (`image`), or an empty value when the tree has none.
    public let image: ConfigImage

    /// The run settings (`run`), or an empty value when the tree has none.
    public var run: ConfigRun { settings.run ?? ConfigRun() }

    /// Freezes `tree` and `origins`: computes the stored forms and reads the typed view.
    /// Throws `configInvalid` when a value does not match its generated type, with a diagnostic
    /// at the value's mark, and `internal` when the tree cannot be written as JSON.
    init(tree: ConfigNode, origins: EffectiveOrigins, addedAllowRules: [String] = [])
        throws(AviaryError)
    {
        let json = try Self.jsonValue(of: tree)
        let canonical = try CanonicalJSON.encode(json)
        self.tree = tree
        self.origins = origins
        self.canonicalJSON = canonical
        self.configHash = ContentHash.sha256Hex(canonical)
        self.originsJSON = try CanonicalJSON.encode(Self.originsJSONValue(of: origins))
        self.allowRulesAddedDuringRun = addedAllowRules
        self.settings = try Self.decode(ConfigGlobal.self, from: canonical, tree: tree, at: [])
        if let imageNode = tree["image"] {
            let imageJSON = try CanonicalJSON.encode(Self.jsonValue(of: imageNode))
            self.image = try Self.decode(
                ConfigImage.self, from: imageJSON, tree: tree, at: [.key("image")])
        } else {
            self.image = ConfigImage()
        }
    }

    /// The effective value at `path`, or `nil`.
    public func value(at path: KeyPath) -> ConfigNode? { tree.node(at: path) }

    /// The canonical JSON as text.
    public var canonicalJSONString: String { String(decoding: canonicalJSON, as: UTF8.self) }

    /// The origins JSON as text.
    public var originsJSONString: String { String(decoding: originsJSON, as: UTF8.self) }

    // MARK: Hash

    /// The RFC 8785 bytes of `tree`, marks left out.
    public static func canonicalJSON(of tree: ConfigNode) throws(AviaryError) -> Data {
        try CanonicalJSON.encode(jsonValue(of: tree))
    }

    /// The SHA-256 of the RFC 8785 bytes of `tree`, as `configHash` computes it.
    public static func configHash(of tree: ConfigNode) throws(AviaryError) -> String {
        ContentHash.sha256Hex(try canonicalJSON(of: tree))
    }

    /// `node` as JSON: mappings become objects, sequences arrays, and every mark is dropped.
    /// Throws `internal` for an integer without an exact double (RFC 8785 numbers are doubles)
    /// and, when the bytes are written, for a number that is not finite.
    public static func jsonValue(of node: ConfigNode) throws(AviaryError) -> JSONValue {
        switch node.value {
        case .null:
            return .null
        case .bool(let flag):
            return .bool(flag)
        case .int(let integer):
            guard let exact = JSONValue(exactly: integer) else {
                throw AviaryError(
                    .internal,
                    message:
                        "The integer \(integer) at \(node.mark) has no exact JSON number "
                        + "(RFC 8785 uses doubles).")
            }
            return exact
        case .float(let number):
            return .number(number)
        case .string(let text):
            return .string(text)
        case .sequence(let items):
            var out: [JSONValue] = []
            out.reserveCapacity(items.count)
            for item in items {
                out.append(try jsonValue(of: item))
            }
            return .array(out)
        case .mapping(let entries):
            var out: [String: JSONValue] = [:]
            out.reserveCapacity(entries.count)
            for entry in entries {
                out[entry.key] = try jsonValue(of: entry.value)
            }
            return .object(out)
        }
    }

    // MARK: Origins

    /// The origins as JSON: one object member per path that has a record, named by the path's
    /// text form (`run.network.mode`, `run.network.deny[2]`). Each record is
    ///
    ///     {"level": "global", "file": "...", "line": 3, "column": 9,
    ///      "keyFile": "...", "keyLine": 3, "keyColumn": 3,      (absent for list elements)
    ///      "profile": "strict",                                  (absent unless a profile set it)
    ///      "overridden": [{"level": ..., "file": ..., ..., "value": <the replaced value>}],
    ///      "notApplicable": {"reason": "direct writes", "because": "run.filesystem.mode"}}
    ///                                                            (absent unless not applicable)
    // Spec is silent on the shape of configOrigins; this one holds everything EffectiveOrigins
    // records, so the effective view (spec 4.6) can be drawn from a stored run.
    public static func originsJSONValue(of origins: EffectiveOrigins) throws(AviaryError)
        -> JSONValue
    {
        var out: [String: JSONValue] = [:]
        for (path, record) in origins.all {
            var member = originMembers(record.origin)
            var overridden: [JSONValue] = []
            for value in record.overridden {
                var item = originMembers(value.origin)
                item["value"] = try jsonValue(of: value.value)
                overridden.append(.object(item))
            }
            member["overridden"] = .array(overridden)
            if let notApplicable = record.notApplicable {
                member["notApplicable"] = .object([
                    "reason": .string(notApplicable.reason),
                    "because": .string(notApplicable.because.description),
                ])
            }
            out[path.description] = .object(member)
        }
        return .object(out)
    }

    private static func originMembers(_ origin: ValueOrigin) -> [String: JSONValue] {
        var out: [String: JSONValue] = [
            "level": .string(origin.level.rawValue),
            "file": .string(origin.mark.file),
            "line": .number(Double(origin.mark.line)),
            "column": .number(Double(origin.mark.column)),
        ]
        if let keyMark = origin.keyMark {
            out["keyFile"] = .string(keyMark.file)
            out["keyLine"] = .number(Double(keyMark.line))
            out["keyColumn"] = .number(Double(keyMark.column))
        }
        if let profile = origin.profile {
            out["profile"] = .string(profile.rawValue)
        }
        return out
    }

    // MARK: Typed view

    private static func decode<T: Decodable>(
        _ type: T.Type, from data: Data, tree: ConfigNode, at base: [KeyPath.Component]
    ) throws(AviaryError) -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch let error as DecodingError {
            throw typeMismatch(error, tree: tree, base: base)
        } catch {
            throw AviaryError(
                .internal, message: "The effective configuration cannot be read: \(error)")
        }
    }

    /// A `configInvalid` error at the value the decoder could not read. Whole validation
    /// (spec 13.7) refuses such values first; this keeps a value that slipped past it from
    /// reaching code that reads the configuration.
    private static func typeMismatch(
        _ error: DecodingError, tree: ConfigNode, base: [KeyPath.Component]
    ) -> AviaryError {
        let codingPath: [any CodingKey]
        let detail: String
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context),
            .keyNotFound(_, let context), .dataCorrupted(let context):
            codingPath = context.codingPath
            detail = context.debugDescription
        @unknown default:
            codingPath = []
            detail = "\(error)"
        }
        let components =
            base
            + codingPath.map { key -> KeyPath.Component in
                if let index = key.intValue { return .index(index) }
                return .key(key.stringValue)
            }
        let path = KeyPath(components)
        let mark = tree.locateNearest(path).located.valueMark
        let diagnostic = Diagnostic(
            filePath: mark.file, line: mark.line, column: mark.column,
            keyPath: path.description,
            problem: "the effective value does not match its schema type (\(detail))")
        return AviaryError.configInvalid([diagnostic])
    }
}

// MARK: - The one change after the freeze

extension EffectiveConfig {
    /// This configuration with `rule` added to `run.network.allow`: the one change spec 13.8
    /// allows after the freeze, for an allow rule added through Allow during the run (spec
    /// 10.11). This value is left as it is; the new value has its own canonical JSON, hash and
    /// origins.
    ///
    /// - Parameters:
    ///   - rule: the rule Allow wrote. It must have an `id`.
    ///   - origin: where Allow wrote it: the level of the chosen file (Project or Agent, spec
    ///     10.11) and the marks of the rule and of its `allow` key in that file.
    ///
    /// A rule whose `id` equals an effective rule's id replaces that rule in place, and the
    /// replaced rule joins the element's overridden values, as a same-id rule of a later level
    /// does in the fold (spec 13.3). Otherwise the rule is added at the end of the list.
    // Spec is silent on a same-id rule added during a run; it arrives after every level, so it
    // is treated as the latest. Spec is also silent on run.network.disable for such a rule: the
    // person asked for it by name, so it is added even when its id is listed there.
    public func addingAllowRule(_ rule: ConfigRule, writtenAt origin: ValueOrigin)
        throws(AviaryError) -> EffectiveConfig
    {
        guard let id = rule.id, !id.isEmpty else {
            throw AviaryError(
                .internal, message: "An allow rule added during a run needs an id (spec 13.3).")
        }
        let ruleNode = Self.node(of: try CanonicalJSON.jsonValue(of: rule), mark: origin.mark)
        let allowKey = PrecedenceFold.allowKey
        let existing = tree.node(at: allowKey)
        guard existing == nil || existing?.sequence != nil else {
            throw AviaryError(
                .internal, message: "run.network.allow in the effective configuration is no list.")
        }
        var elements = existing?.sequence ?? []

        var records: [KeyPath: KeyOrigin] = [:]
        for (path, record) in origins.all {
            records[path] = record
        }
        let elementOrigin = ValueOrigin(
            level: origin.level, mark: origin.mark, keyMark: nil, profile: nil)
        if let index = elements.firstIndex(where: { $0["id"]?.string == id }) {
            let path = allowKey.appending(index: index)
            var overridden = records[path]?.overridden ?? []
            if let old = records[path] {
                overridden.append(OverriddenValue(origin: old.origin, value: elements[index]))
            }
            elements[index] = ruleNode
            records[path] = KeyOrigin(
                origin: elementOrigin, overridden: overridden, notApplicable: nil)
        } else {
            records[allowKey.appending(index: elements.count)] = KeyOrigin(
                origin: elementOrigin, overridden: [], notApplicable: nil)
            elements.append(ruleNode)
        }
        // The list's own record names the latest level that wrote it, as in the fold.
        let listRecord = records[allowKey]
        if listRecord == nil || (listRecord?.level ?? .default) <= origin.level {
            records[allowKey] = KeyOrigin(
                origin: ValueOrigin(
                    level: origin.level, mark: origin.mark, keyMark: origin.keyMark,
                    profile: nil),
                overridden: [], notApplicable: listRecord?.notApplicable)
        }
        let listMark = records[allowKey]?.origin.mark ?? origin.mark
        let newTree = Self.replacing(
            tree, keys: ["run", "network", "allow"][...],
            with: ConfigNode(.sequence(elements), mark: listMark),
            keyMark: origin.keyMark ?? origin.mark, createdMark: origin.mark)

        // An empty mapping on the way to the list had a record of its own; now it holds the
        // list, and a non-empty mapping has none.
        records[KeyPath(keys: "run")] = nil
        records[KeyPath(keys: "run", "network")] = nil
        var ordered: [(KeyPath, KeyOrigin)] = []
        newTree.walk { path, _ in
            if let record = records[path] { ordered.append((path, record)) }
        }
        return try EffectiveConfig(
            tree: newTree, origins: EffectiveOrigins(ordered),
            addedAllowRules: allowRulesAddedDuringRun + [id])
    }

    /// `json` as a tree whose every node carries `mark`. Object members come out sorted by name
    /// so the same value always gives the same tree.
    static func node(of json: JSONValue, mark: SourceMark) -> ConfigNode {
        switch json {
        case .null:
            return ConfigNode(.null, mark: mark)
        case .bool(let flag):
            return ConfigNode(.bool(flag), mark: mark)
        case .number(let number):
            if number.rounded() == number, let integer = Int(exactly: number) {
                return ConfigNode(.int(integer), mark: mark)
            }
            return ConfigNode(.float(number), mark: mark)
        case .string(let text):
            return ConfigNode(.string(text), mark: mark)
        case .array(let items):
            return ConfigNode(.sequence(items.map { node(of: $0, mark: mark) }), mark: mark)
        case .object(let members):
            let entries = members.keys.sorted().map { key in
                ConfigNode.Entry(
                    key: key, keyMark: mark, value: node(of: members[key] ?? .null, mark: mark))
            }
            return ConfigNode(.mapping(entries), mark: mark)
        }
    }

    /// `node` with the value at `keys` set to `value`. Missing mappings on the way are created
    /// with `createdMark`; a new last key gets `keyMark`. A step that meets a value that is not
    /// a mapping is replaced by a mapping, which cannot happen for `run.network` in a folded
    /// tree.
    private static func replacing(
        _ node: ConfigNode, keys: ArraySlice<String>, with value: ConfigNode,
        keyMark: SourceMark, createdMark: SourceMark
    ) -> ConfigNode {
        guard let key = keys.first else { return value }
        let entries = node.entries ?? []
        let rest = keys.dropFirst()
        if let index = entries.firstIndex(where: { $0.key == key }) {
            var changed = entries
            let old = entries[index]
            changed[index] = ConfigNode.Entry(
                key: key, keyMark: old.keyMark,
                value: replacing(
                    old.value, keys: rest, with: value, keyMark: keyMark,
                    createdMark: createdMark))
            return ConfigNode(.mapping(changed), mark: node.mark)
        }
        let child = replacing(
            ConfigNode(.mapping([]), mark: createdMark), keys: rest, with: value,
            keyMark: keyMark, createdMark: createdMark)
        let entry = ConfigNode.Entry(
            key: key, keyMark: rest.isEmpty ? keyMark : createdMark, value: child)
        let mark = node.entries == nil ? createdMark : node.mark
        return ConfigNode(.mapping(entries + [entry]), mark: mark)
    }
}
