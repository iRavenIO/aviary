import Foundation
import Testing

/// Checks the JSON Schema files in `schemas/` against the key reference
/// (`tests/fixtures/config/key-reference-13.4.txt`) and the Settings keys.
@Suite struct SchemaFileTests {
    static let draft = "https://json-schema.org/draft/2020-12/schema"
    static let idBase = "https://iraven.io/aviary/schemas/"
    static let ownFiles = [
        "defs-v1.schema.json", "rule.schema.json", "config-global-v1.schema.json",
    ]

    /// The keyword subset the schema generator accepts, plus the
    /// document keywords. Any `x-aviary-` annotation is accepted as well.
    static let knownKeywords: Set<String> = [
        "$schema", "$id", "$defs", "$ref", "type", "properties", "additionalProperties",
        "required", "enum", "const", "items", "minimum", "maximum", "maxItems", "pattern",
        "default",
    ]

    @Test func everyFileParsesAndDeclaresDraftAndId() throws {
        let set = try SchemaSet.load()
        for name in Self.ownFiles {
            #expect(set.files[name] != nil, "missing schemas/\(name)")
        }
        for (name, root) in set.files {
            #expect(root["$schema"] == .string(Self.draft), "\(name): $schema")
            #expect(root["$id"] == .string(Self.idBase + name), "\(name): $id")
        }
    }

    @Test func everyObjectIsClosed() throws {
        let set = try SchemaSet.load()
        for (name, root) in set.files {
            set.walk(root, path: name) { node, path in
                guard case .object(let keys) = node else { return }
                if keys["properties"] != nil {
                    #expect(keys["type"] == .string("object"), "\(path): type object")
                    #expect(keys["additionalProperties"] == .bool(false), "\(path): not closed")
                }
                if keys["type"] == .string("object") {
                    #expect(keys["additionalProperties"] != nil, "\(path): open object")
                }
            }
        }
    }

    @Test func onlyKnownKeywordsAreUsed() throws {
        let set = try SchemaSet.load()
        for (name, root) in set.files {
            set.walk(root, path: name) { node, path in
                guard case .object(let keys) = node else { return }
                for key in keys.keys where !key.hasPrefix("x-aviary-") {
                    #expect(Self.knownKeywords.contains(key), "\(path): keyword \(key)")
                }
            }
        }
    }

    @Test func everyReferenceResolvesAndEveryPatternCompiles() throws {
        let set = try SchemaSet.load()
        for (name, root) in set.files {
            set.walk(root, path: name) { node, path in
                if case .string(let ref)? = node["$ref"] {
                    #expect(set.resolve(ref, from: name) != nil, "\(path): $ref \(ref)")
                }
                for key in ["pattern", "x-aviary-key-pattern"] {
                    if case .string(let pattern)? = node[key] {
                        #expect(
                            (try? NSRegularExpression(pattern: pattern)) != nil,
                            "\(path): \(key) does not compile")
                    }
                }
            }
        }
    }

    @Test func everyDefaultSatisfiesItsOwnSchema() throws {
        let set = try SchemaSet.load()
        for (name, root) in set.files {
            set.walk(root, path: name) { node, path in
                guard let value = node["default"] else { return }
                let problems = set.validate(value, against: node, file: name, path: path)
                #expect(problems.isEmpty, "\(problems)")
            }
        }
    }

    @Test func globalKeysOfTheFixtureMatchTheGlobalSchema() throws {
        let set = try SchemaSet.load()
        let rows = try KeyReference.load().filter { $0.levels.contains("G") }
        #expect(rows.count == 23)
        for row in rows {
            let found = set.node(at: row.key, file: "config-global-v1.schema.json")
            let node = try #require(found, "\(row.key) is missing from the Global schema")
            #expect(node["x-aviary-levels"] == Self.levels(of: row), "\(row.key): levels")
            #expect(node["default"] == row.defaultValue, "\(row.key): default")
        }
    }

    /// Keys added after the first key table, with their levels. They are not in the
    /// fixture, so the checks against it leave them out and check them here.
    static let amendmentKeys: [String: [String]] = [
        //
        "run.agent.model": ["A", "P"], "run.agent.effort": ["A", "P"],
        //
        "run.ports": ["P", "R"],
        "run.network.blockAddresses": ["G", "A", "P", "R"],
        "run.network.blockCountries": ["G", "A", "P", "R"],
        //
        "run.agent.mcp.allow": ["P", "R"],
        // The run's sign-in way.
        "run.agent.signIn": ["G", "A", "P", "R"],
        //
        "run.agent.hookSet": ["G", "P"],
        // Sift on the agent's tool results.
        "run.context.sift": ["G", "P", "R"],
        //
        "run.agent.subagents": ["G", "P"],
        //
        "run.agent.fold": ["G", "P"],
        // Files changed on the Mac reach the workspace.
        "run.filesystem.syncFromMac": ["G", "P", "R"],
        // Runs that stay on.
        "run.keepRunning": ["P", "R"],
        "run.restart": ["P", "R"],
        // The longest run.
        "run.maxMinutes": ["G", "P"],
        // The most calls to a model.
        "run.maxModelCalls": ["G", "P"],
        // Not P for the address: a project's file could send the key to another host.
        "run.agent.modelGateway.address": ["G", "R"],
        "run.agent.modelGateway.ceiling": ["G", "P", "R"],
    ]

    /// Keys of the key table fixture whose levels changed later, with their levels now.
    static let amendedLevels: [String: [String]] = [
        // The bypass list gains level R.
        "run.network.tlsPassthrough": ["G", "A", "P", "R"]
    ]

    /// The levels `row` has now: the fixture's, or the later ones.
    static func levels(of row: KeyReference) -> JSONValue {
        guard let amended = amendedLevels[row.key] else { return row.levelsJSON }
        return .array(amended.map(JSONValue.string))
    }

    @Test func everyFixtureKeyIsInTheSharedDefinitions() throws {
        let set = try SchemaSet.load()
        let rows = try KeyReference.load()
        #expect(rows.count == 45)
        for row in rows {
            let section = String(row.key.prefix { $0 != "." })
            let found = set.node(
                at: String(row.key.dropFirst(section.count + 1)),
                within: "#/$defs/\(section)", file: "defs-v1.schema.json")
            let node = try #require(found, "\(row.key) is missing from defs-v1")
            #expect(node["x-aviary-levels"] == Self.levels(of: row), "\(row.key): levels")
            #expect(node["default"] == row.defaultValue, "\(row.key): default")
            #expect(node["x-aviary-class"] == .string(section), "\(row.key): class")
        }
        for section in ["run", "image"] {
            let def = try #require(set.resolve("#/$defs/\(section)", from: "defs-v1.schema.json"))
            for level in ["G", "A", "P", "R"] {
                let expected = rows.filter { $0.key.hasPrefix(section + ".") }
                    .filter { (Self.amendedLevels[$0.key] ?? $0.levels).contains(level) }
                    .map { JSONValue.string($0.key) }
                let allowed = def.node["x-aviary-allowed-keys"]?[level]
                let amended = Self.amendmentKeys.filter { $0.key.hasPrefix(section + ".") }
                    .filter { $0.value.contains(level) }.keys
                var listed: [JSONValue] = []
                if case .array(let all)? = allowed { listed = all }
                for key in amended { #expect(listed.contains(.string(key)), "\(key) at \(level)") }
                #expect(
                    listed.filter { item in !amended.contains { item == .string($0) } } == expected,
                    "\(section): allowed keys of level \(level)")
            }
        }
    }

    @Test func runAndImageKeysCarryTheirClass() throws {
        let set = try SchemaSet.load()
        for section in ["run", "image"] {
            let def = try #require(set.resolve("#/$defs/\(section)", from: "defs-v1.schema.json"))
            #expect(def.node["x-aviary-class"] == .string(section))
            var stack = [(def.node, section)]
            while let (node, path) = stack.popLast() {
                guard case .object(let props)? = node["properties"] else { continue }
                for (name, child) in props {
                    #expect(child["x-aviary-class"] == .string(section), "\(path).\(name)")
                    stack.append((child, "\(path).\(name)"))
                }
            }
        }
    }

    /// The keys that live in Global-only sections, with their defaults.
    static let settingsKeys: [(String, JSONValue?)] = [
        ("app.launchAtLogin", .bool(true)),
        ("app.menuBarIcon", .bool(true)),
        ("app.terminalApp", .string("terminal")),
        ("app.banner", .bool(true)),
        ("images.autoRebuild", .bool(true)),
        ("images.maxAgeDays", .int(14)),
        ("images.keepVersions", .int(2)),
        ("images.concurrentBuilds", .int(1)),
        (
            "vm.profiles",
            .object([
                "small": .object(["cpus": .int(2), "memory": .string("4GB")]),
                "standard": .object(["cpus": .int(4), "memory": .string("12GB")]),
                "large": .object(["cpus": .int(8), "memory": .string("24GB")]),
            ])
        ),
        ("vm.memoryBudgetPercent", .int(75)),
        ("vm.warm.linux", .int(1)),
        ("vm.warm.macos", .int(0)),
        ("storage.root", .string("~/Library/Application Support/Aviary")),
        ("storage.keepRunsDays", .int(0)),
        ("storage.bodyRetentionDays", .int(30)),
        ("storage.workspaceRetentionDays", .int(7)),
        ("storage.undoRetentionDays", .int(30)),
        ("security.terminalFilter", .bool(true)),
        ("security.canaries", .bool(true)),
        ("security.pauseOnCanary", .bool(true)),
        ("integrations.otlpEndpoint", nil),
        ("advanced.logLevel", .string("info")),
        ("advanced.keepVM", .bool(false)),
    ]

    /// The run keys that Settings edits; their levels and defaults are checked from the fixture.
    static let settingsRunKeys = [
        "run.profile", "run.filesystem.mode", "run.guest.user", "run.network.mode",
        "run.vm.profile", "run.changes.apply", "run.changes.openReviewWindow",
        "run.changes.protected", "run.changes.limits", "run.network.registry.cooldownDays",
        "run.network.registry.installScripts", "run.network.recordBodies", "run.network.deny",
        "run.security.exclude",
    ]

    @Test func everySettingsKeyIsInTheGlobalSchema() throws {
        let set = try SchemaSet.load()
        let file = "config-global-v1.schema.json"
        for (key, value) in Self.settingsKeys {
            let node = try #require(set.node(at: key, file: file), "\(key) is missing")
            #expect(node["default"] == value, "\(key): default")
            #expect(node["x-aviary-levels"] == .array([.string("G")]), "\(key): levels")
        }
        for key in Self.settingsRunKeys {
            #expect(set.node(at: key, file: file) != nil, "\(key) is missing")
        }
        let agents = try #require(set.node(at: "agents", file: file))
        #expect(
            agents["additionalProperties"]?["properties"]?["enabled"]?["default"] == .bool(true))
        #expect(set.files[file]?["properties"]?["kind"]?["const"] == .string("Global"))
    }

    @Test(arguments: [
        ("size", "16GB", true), ("size", "20 MB", true), ("size", "100GB", true),
        ("size", "16 gb", false), ("size", "16G", false), ("size", "1.5GB", false),
        ("size", "16  GB", false), ("size", "0GB", false),
        ("pathPattern", "/v1/messages", true), ("pathPattern", "/*/*/info/refs", true),
        ("pathPattern", "/*/*/releases/download/**", true), ("pathPattern", "/**", true),
        ("pathPattern", "/", true), ("pathPattern", "/v1/messages*", false),
        ("pathPattern", "/**/refs", false), ("pathPattern", "v1", false),
        ("pathPattern", "/a//b", false),
        ("hostPattern", "api.anthropic.com", true), ("hostPattern", "*.example.com", true),
        ("hostPattern", "example.*", false), ("hostPattern", "*", false),
        ("hostPattern", "a..b", false),
        ("cidr", "10.0.0.0/8", true), ("cidr", "100.64.0.0/10", true),
        ("cidr", "fc00::/7", true), ("cidr", "10.0.0.0/33", false), ("cidr", "10.0.0.0", false),
        ("cidr", "256.0.0.0/8", false),
        ("sha256", String(repeating: "a", count: 64), true),
        ("sha256", String(repeating: "a", count: 63), false),
        ("sha256", String(repeating: "g", count: 64), false),
        ("folderName", "node_modules", true), ("folderName", "..", false),
        ("folderName", "a/b", false),
    ])
    func sharedPatterns(def: String, value: String, valid: Bool) throws {
        let set = try SchemaSet.load()
        let target = try #require(set.resolve("#/$defs/\(def)", from: "defs-v1.schema.json"))
        let problems = set.validate(
            .string(value), against: target.node, file: target.file, path: def)
        #expect(problems.isEmpty == valid, "\(def) \(value): \(problems)")
    }
}

// MARK: - Fixture and schema helpers, shared with SchemaKindTests

extension SchemaFileTests {

    /// One line of `tests/fixtures/config/key-reference-13.4.txt`.
    struct KeyReference {
        var key: String
        var levels: [String]
        var defaultValue: JSONValue?

        var levelsJSON: JSONValue { .array(levels.map(JSONValue.string)) }

        static func load() throws -> [KeyReference] {
            let url = SchemaFileTests.repositoryRoot.appending(
                path: "tests/fixtures/config/key-reference-13.4.txt")
            let text = try String(contentsOf: url, encoding: .utf8)
            var rows: [KeyReference] = []
            for line in text.split(separator: "\n") where !line.hasPrefix("#") {
                let fields = line.split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                guard fields.count == 5 else { throw FixtureError.badLine(String(line)) }
                let levels = fields[1].split(separator: " ").map(String.init).filter { $0 != "-" }
                var value: JSONValue?
                if fields[2] != "-" {
                    let data = Data(fields[2].utf8)
                    value = try JSONValue(
                        JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed))
                }
                rows.append(KeyReference(key: fields[0], levels: levels, defaultValue: value))
            }
            return rows
        }
    }

    enum FixtureError: Error {
        case badLine(String)
        case notAnObject(String)
    }

    /// The repository root, five levels above this file.
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // drop the file name
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // Config
        .deletingLastPathComponent()  // aviaryd
        .deletingLastPathComponent()  // daemon

    // MARK: JSON values

    /// A JSON value that keeps booleans, integers and other numbers apart.
    indirect enum JSONValue: Equatable, Sendable {
        case null
        case bool(Bool)
        case int(Int)
        case number(Double)
        case string(String)
        case array([JSONValue])
        case object([String: JSONValue])

        init(_ any: Any) {
            switch any {
            case let number as NSNumber:
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    self = .bool(number.boolValue)
                } else if CFNumberIsFloatType(number) {
                    self = .number(number.doubleValue)
                } else {
                    self = .int(number.intValue)
                }
            case let string as String: self = .string(string)
            case let array as [Any]: self = .array(array.map(JSONValue.init))
            case let object as [String: Any]: self = .object(object.mapValues(JSONValue.init))
            default: self = .null
            }
        }

        subscript(key: String) -> JSONValue? {
            if case .object(let keys) = self { return keys[key] }
            return nil
        }
    }

    // MARK: Schema set

    /// The schema files of `schemas/`, with `$ref` resolution and a small validator for the
    /// keyword subset the files use.
    struct SchemaSet: Sendable {
        var files: [String: JSONValue]

        static func load() throws -> SchemaSet {
            let folder = SchemaFileTests.repositoryRoot.appending(path: "schemas")
            var files: [String: JSONValue] = [:]
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            for name in names where name.hasSuffix(".schema.json") {
                let data = try Data(contentsOf: folder.appending(path: name))
                let value = try JSONValue(JSONSerialization.jsonObject(with: data))
                guard case .object = value else { throw FixtureError.notAnObject(name) }
                files[name] = value
            }
            return SchemaSet(files: files)
        }

        /// Resolves `file.json`, `file.json#/pointer` or `#/pointer` relative to `from`.
        func resolve(_ ref: String, from: String) -> (file: String, node: JSONValue)? {
            let parts = ref.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            let file = parts[0].isEmpty ? from : String(parts[0])
            guard var node = files[file] else { return nil }
            if parts.count == 2, !parts[1].isEmpty {
                for token in parts[1].split(separator: "/") {
                    let name = token.replacingOccurrences(of: "~1", with: "/")
                        .replacingOccurrences(of: "~0", with: "~")
                    guard let next = node[name] else { return nil }
                    node = next
                }
            }
            return (file, node)
        }

        /// The schema node of a dotted key path, starting at `within` (a reference) in `file`.
        func node(at keyPath: String, within: String = "#", file: String) -> JSONValue? {
            guard var current = resolve(within, from: file) else { return nil }
            for name in keyPath.split(separator: ".") {
                var hops = 0
                while current.node["properties"] == nil,
                    case .string(let ref)? = current.node["$ref"]
                {
                    guard hops < 8, let next = resolve(ref, from: current.file) else { return nil }
                    current = next
                    hops += 1
                }
                guard let child = current.node["properties"]?[String(name)] else { return nil }
                current = (current.file, child)
            }
            return current.node
        }

        /// Calls `visit` on every schema node, not on `default`, `enum` or `const` values.
        func walk(_ node: JSONValue, path: String, visit: (JSONValue, String) -> Void) {
            visit(node, path)
            guard case .object(let keys) = node else { return }
            for container in ["properties", "$defs"] {
                if case .object(let children)? = keys[container] {
                    for (name, child) in children {
                        walk(child, path: "\(path)/\(container)/\(name)", visit: visit)
                    }
                }
            }
            for single in ["items", "additionalProperties"] {
                if let child = keys[single], case .object = child {
                    walk(child, path: "\(path)/\(single)", visit: visit)
                }
            }
        }

        /// Returns the problems of `value` against `schema`; empty when it is valid.
        func validate(_ value: JSONValue, against schema: JSONValue, file: String, path: String)
            -> [String]
        {
            var problems: [String] = []
            if case .string(let ref)? = schema["$ref"] {
                guard let target = resolve(ref, from: file) else { return ["\(path): bad $ref"] }
                problems += validate(value, against: target.node, file: target.file, path: path)
            }
            if case .string(let type)? = schema["type"], !Self.matches(value, type: type) {
                problems.append("\(path): not of type \(type)")
            }
            if case .array(let options)? = schema["enum"], !options.contains(value) {
                problems.append("\(path): not in enum")
            }
            if let constant = schema["const"], constant != value {
                problems.append("\(path): not the constant")
            }
            if case .string(let pattern)? = schema["pattern"], case .string(let text) = value {
                let regex = try? NSRegularExpression(pattern: pattern)
                let range = NSRange(text.startIndex..., in: text)
                if regex?.firstMatch(in: text, range: range) == nil {
                    problems.append("\(path): does not match \(pattern)")
                }
            }
            if let number = Self.number(value) {
                if let low = schema["minimum"].flatMap(Self.number), number < low {
                    problems.append("\(path): below minimum")
                }
                if let high = schema["maximum"].flatMap(Self.number), number > high {
                    problems.append("\(path): above maximum")
                }
            }
            if case .array(let items) = value, let itemSchema = schema["items"] {
                for (index, item) in items.enumerated() {
                    problems += validate(
                        item, against: itemSchema, file: file, path: "\(path)[\(index)]")
                }
            }
            if case .object(let members) = value {
                problems += validateMembers(members, against: schema, file: file, path: path)
            }
            return problems
        }

        private func validateMembers(
            _ members: [String: JSONValue], against schema: JSONValue, file: String, path: String
        ) -> [String] {
            var problems: [String] = []
            if case .array(let required)? = schema["required"] {
                for case .string(let name) in required where members[name] == nil {
                    problems.append("\(path): missing \(name)")
                }
            }
            for (name, member) in members {
                if let property = schema["properties"]?[name] {
                    problems += validate(
                        member, against: property, file: file, path: "\(path).\(name)")
                } else if let extra = schema["additionalProperties"] {
                    if extra == .bool(false) {
                        problems.append("\(path): unknown key \(name)")
                    } else {
                        problems += validate(
                            member, against: extra, file: file, path: "\(path).\(name)")
                    }
                }
            }
            return problems
        }

        private static func matches(_ value: JSONValue, type: String) -> Bool {
            switch (type, value) {
            case ("null", .null), ("boolean", .bool), ("integer", .int), ("string", .string),
                ("array", .array), ("object", .object), ("number", .int), ("number", .number):
                return true
            default:
                return false
            }
        }

        private static func number(_ value: JSONValue) -> Double? {
            switch value {
            case .int(let int): return Double(int)
            case .number(let double): return double
            default: return nil
            }
        }
    }
}
