import Foundation
import Testing

/// Checks the four kind schemas of spec 13.2 (Global, Agent, Project, BaseImage) against the
/// key reference of 13.4 and the examples of 13.5. Uses the helpers in `SchemaFileTests`.
@Suite struct SchemaKindTests {
    typealias JSONValue = SchemaFileTests.JSONValue
    typealias SchemaSet = SchemaFileTests.SchemaSet

    static let defsFile = "defs-v1.schema.json"

    /// Kind name, schema file, and the level of 13.3 that the kind's `run` sections set.
    /// A Project file sets the Project level in `run` and in `agents.<agent-id>.run`.
    static let kinds: [(kind: String, file: String, level: String?)] = [
        ("Global", "config-global-v1.schema.json", "G"),
        ("Agent", "config-agent-v1.schema.json", "A"),
        ("Project", "config-project-v1.schema.json", "P"),
        ("BaseImage", "config-baseimage-v1.schema.json", nil),
    ]

    /// The provisioning keys of `image` that a BaseImage file holds at its top level: the
    /// keys of the Provision step of spec 8.4 (step 5). Spec is silent on the exact list.
    static let baseImageKeys: Set<String> = [
        "image.packages", "image.runtimes", "image.tools", "image.users", "image.env",
        "image.files", "image.steps",
    ]

    /// Where the shared `run` and `image` definitions are mounted in each kind (13.2).
    static let expectedRunMounts: [String: [String]] = [
        "Global": ["run"], "Agent": ["run"], "Project": ["agents.*.run", "run"], "BaseImage": [],
    ]
    static let expectedImageMounts: [String: [String]] = [
        "Global": [], "Agent": [], "Project": ["image"], "BaseImage": [],
    ]

    @Test func everyKindFileDeclaresItsKindAndRequiredHeader() throws {
        let set = try SchemaSet.load()
        for (kind, file, _) in Self.kinds {
            let root = try #require(set.files[file], "missing schemas/\(file)")
            #expect(root["$id"] == .string(SchemaFileTests.idBase + file))
            #expect(root["properties"]?["kind"]?["const"] == .string(kind), "\(file): kind")
            #expect(root["properties"]?["schema"]?["type"] == .string("integer"), "\(file)")
            guard case .array(let required)? = root["required"] else {
                Issue.record("\(file): no required list")
                continue
            }
            #expect(required.contains(.string("schema")), "\(file): schema not required")
            #expect(required.contains(.string("kind")), "\(file): kind not required")
        }
    }

    @Test func sharedSectionsAreMountedWhere13Point2PutsThem() throws {
        let set = try SchemaSet.load()
        for (kind, file, _) in Self.kinds {
            let mounts = try Self.mounts(in: file, set: set)
            #expect(mounts.run == Self.expectedRunMounts[kind], "\(kind): run sections")
            #expect(mounts.image == Self.expectedImageMounts[kind], "\(kind): image section")
        }
    }

    /// Every key of the 13.4 fixture is allowed in each kind whose level allows it, and only
    /// there. A Run-only key is in no file at all.
    @Test func everyFixtureKeyAppearsInTheKindsItsLevelsAllowAndOnlyThere() throws {
        let set = try SchemaSet.load()
        let rows = try SchemaFileTests.KeyReference.load()
        #expect(rows.count == 45)
        var permitted: [String: Set<String>] = [:]
        for (kind, file, level) in Self.kinds {
            permitted[kind] = try Self.permittedKeys(in: file, level: level, set: set)
        }
        for row in rows {
            var expected: Set<String> = []
            if row.key.hasPrefix("run.") {
                if row.levels.contains("G") { expected.insert("Global") }
                if row.levels.contains("A") { expected.insert("Agent") }
                if row.levels.contains("P") { expected.insert("Project") }
            } else if row.key.hasPrefix("image.") {
                if row.levels.contains("P") { expected.insert("Project") }
                if Self.baseImageKeys.contains(row.key) { expected.insert("BaseImage") }
            } else {
                Issue.record("\(row.key): neither a run nor an image key")
            }
            let actual = Set(permitted.filter { $0.value.contains(row.key) }.map(\.key))
            #expect(actual == expected, "\(row.key): allowed in \(actual.sorted())")
        }
        let known = Set(rows.map(\.key)).union(SchemaFileTests.amendmentKeys.keys)
        for (key, levels) in SchemaFileTests.amendmentKeys {
            var expected: Set<String> = []
            if levels.contains("G") { expected.insert("Global") }
            if levels.contains("A") { expected.insert("Agent") }
            if levels.contains("P") { expected.insert("Project") }
            let actual = Set(permitted.filter { $0.value.contains(key) }.map(\.key))
            #expect(actual == expected, "\(key): allowed in \(actual.sorted())")
        }
        for (kind, keys) in permitted {
            #expect(keys.isSubset(of: known), "\(kind): \(keys.subtracting(known).sorted())")
        }
        #expect(!permitted.values.contains { $0.contains("run.image.version") })
    }

    /// Every key a kind allows is really there in the schema tree, with the class of its key.
    @Test func everyAllowedKeyResolvesInItsKind() throws {
        let set = try SchemaSet.load()
        for (_, file, level) in Self.kinds {
            let mounts = try Self.mounts(in: file, set: set)
            let keys = try Self.permittedKeys(in: file, level: level, set: set)
            for key in keys {
                let section = String(key.prefix { $0 != "." })
                let rest = key.dropFirst(section.count + 1).split(separator: ".").map(String.init)
                var places: [[String]] = []
                if section == "run" {
                    places = mounts.run.map { $0.split(separator: ".").map(String.init) + rest }
                } else if mounts.image.isEmpty {
                    places = [rest]  // BaseImage: provisioning keys at the top level
                } else {
                    places = mounts.image.map { $0.split(separator: ".").map(String.init) + rest }
                }
                for place in places {
                    let node = Self.descend(place, in: file, set: set)
                    #expect(node != nil, "\(file): \(key) at \(place.joined(separator: "."))")
                    #expect(node?["x-aviary-class"] == .string(section), "\(file): \(key) class")
                }
            }
        }
    }

    /// Image-class and run-class keys are disjoint (13.2): no key path in any kind carries both
    /// classes, and no class annotation contradicts the class of the section around it.
    @Test func imageAndRunKeyClassesAreDisjoint() throws {
        let set = try SchemaSet.load()
        var classes: [String: Set<String>] = [:]
        for (kind, file, _) in Self.kinds {
            let root = try #require(set.files[file])
            Self.classify(
                root, file: file, path: kind, inherited: nil, depth: 0, set: set,
                into: &classes)
        }
        let run = Set(classes.filter { $0.value.contains("run") }.map(\.key))
        let image = Set(classes.filter { $0.value.contains("image") }.map(\.key))
        #expect(run.isDisjoint(with: image), "\(run.intersection(image).sorted())")
        #expect(run.contains("Project.agents.*.run.network.allow"))
        #expect(image.contains("BaseImage.packages"))
        for (path, found) in classes {
            #expect(found.count == 1, "\(path): classes \(found.sorted())")
            #expect(found.isSubset(of: ["run", "image"]), "\(path): \(found.sorted())")
        }
    }

    /// The examples of 13.5, converted by hand to JSON with Aviary paths.
    static let examples = [
        "global-config.json", "agent-codex.json", "project-payments-api-3f9a2c.json",
        "project-web-app-91c2e0.json", "project-ios-app-77d1b4.json",
        "baseimage-company-base.json",
    ]

    /// Problems the examples have on purpose: 13.5 writes placeholders for two hashes.
    static let knownExampleProblems: [String: [String]] = [
        "project-payments-api-3f9a2c.json": [
            "image.tools[0].sha256", "image.tools[1].sha256",
        ]
    ]

    @Test(arguments: SchemaKindTests.examples)
    func exampleHasNoKeyTheSchemaLacks(name: String) throws {
        let set = try SchemaSet.load()
        let url = SchemaFileTests.repositoryRoot.appending(
            path: "tests/fixtures/config/examples/\(name)")
        let value = try JSONValue(JSONSerialization.jsonObject(with: Data(contentsOf: url)))
        guard case .string(let kind)? = value["kind"],
            let file = Self.kinds.first(where: { $0.kind == kind })?.file,
            let root = set.files[file]
        else {
            Issue.record("\(name): no known kind")
            return
        }
        let problems = set.validate(value, against: root, file: file, path: "")
        let unknown = problems.filter { $0.contains("unknown key") }
        #expect(unknown.isEmpty, "\(name): \(unknown)")
        let unknownMapKeys = Self.mapKeyProblems(value, against: root, file: file, set: set)
        #expect(unknownMapKeys.isEmpty, "\(name): \(unknownMapKeys)")
        let expected = (Self.knownExampleProblems[name] ?? []).map { ".\($0): does not match" }
        let unexpected = problems.filter { problem in
            !expected.contains { problem.hasPrefix($0) }
        }
        #expect(unexpected.isEmpty, "\(name): \(unexpected)")
        #expect(problems.count == expected.count, "\(name): \(problems)")
    }

    @Test func examplesCoverEveryKind() throws {
        var kinds: Set<String> = []
        for name in Self.examples {
            let url = SchemaFileTests.repositoryRoot.appending(
                path: "tests/fixtures/config/examples/\(name)")
            let value = try JSONValue(JSONSerialization.jsonObject(with: Data(contentsOf: url)))
            if case .string(let kind)? = value["kind"] { kinds.insert(kind) }
        }
        #expect(kinds == Set(Self.kinds.map(\.kind)))
    }
}

// MARK: - Helpers

extension SchemaKindTests {

    typealias Mounts = (run: [String], image: [String])

    /// Dotted paths in `file` whose node refers to the shared `run` or `image` definition.
    /// `*` stands for a key of an `additionalProperties` map. References are not followed.
    static func mounts(in file: String, set: SchemaSet) throws -> Mounts {
        let root = try #require(set.files[file])
        var run: [String] = []
        var image: [String] = []
        func visit(_ node: JSONValue, _ path: [String]) {
            if case .string(let ref)? = node["$ref"] {
                if ref == "\(defsFile)#/$defs/run" { run.append(path.joined(separator: ".")) }
                if ref == "\(defsFile)#/$defs/image" { image.append(path.joined(separator: ".")) }
            }
            if case .object(let props)? = node["properties"] {
                for (name, child) in props { visit(child, path + [name]) }
            }
            if let extra = node["additionalProperties"], case .object = extra {
                visit(extra, path + ["*"])
            }
        }
        visit(root, [])
        return (run.sorted(), image.sorted())
    }

    /// The 13.4 keys `file` allows: the allowed keys of the kind's level at each `run` section,
    /// the Project-level image keys at an `image` section, and the image keys a BaseImage
    /// file refers to one by one at its top level.
    static func permittedKeys(in file: String, level: String?, set: SchemaSet) throws
        -> Set<String>
    {
        let root = try #require(set.files[file])
        let mounts = try mounts(in: file, set: set)
        var keys: Set<String> = []
        func allowed(_ section: String, _ level: String) throws -> [String] {
            let def = try #require(set.resolve("#/$defs/\(section)", from: defsFile))
            guard case .array(let list)? = def.node["x-aviary-allowed-keys"]?[level] else {
                Issue.record("\(section): no allowed keys for \(level)")
                return []
            }
            return list.compactMap { if case .string(let key) = $0 { key } else { nil } }
        }
        if !mounts.run.isEmpty {
            let level = try #require(level, "\(file): run section without a level")
            keys.formUnion(try allowed("run", level))
        }
        if !mounts.image.isEmpty { keys.formUnion(try allowed("image", "P")) }
        let prefix = "\(defsFile)#/$defs/image/properties/"
        if case .object(let props)? = root["properties"] {
            for case .string(let ref)? in props.values.map({ $0["$ref"] })
            where ref.hasPrefix(prefix) {
                keys.insert("image." + ref.dropFirst(prefix.count))
            }
        }
        return keys
    }

    /// The schema node at `path` in `file`, following references; `*` steps into an
    /// `additionalProperties` map. A reference is followed while its node has no members and
    /// no class of its own, so the result is the node that carries the key's annotations.
    static func descend(_ path: [String], in file: String, set: SchemaSet) -> JSONValue? {
        guard var current = set.resolve("#", from: file) else { return nil }
        func follow() -> Bool {
            var hops = 0
            while case .string(let ref)? = current.node["$ref"],
                current.node["properties"] == nil, current.node["additionalProperties"] == nil,
                current.node["x-aviary-class"] == nil
            {
                guard hops < 8, let next = set.resolve(ref, from: current.file) else {
                    return false
                }
                current = next
                hops += 1
            }
            return true
        }
        for name in path {
            guard follow() else { return nil }
            if case .string(let ref)? = current.node["$ref"], current.node["properties"] == nil,
                let next = set.resolve(ref, from: current.file)
            {
                current = next
            }
            let child =
                name == "*"
                ? current.node["additionalProperties"] : current.node["properties"]?[name]
            guard let child else { return nil }
            current = (current.file, child)
        }
        return follow() ? current.node : nil
    }

    /// Records the class of every key path reached from `node`, following references, and
    /// flags a class annotation that differs from the class of the section around it.
    static func classify(
        _ node: JSONValue, file: String, path: String, inherited: String?, depth: Int,
        set: SchemaSet, into classes: inout [String: Set<String>]
    ) {
        guard depth < 40 else {
            Issue.record("\(path): too deep")
            return
        }
        var own = inherited
        if case .string(let declared)? = node["x-aviary-class"] {
            if let inherited, inherited != declared {
                Issue.record("\(path): class \(declared) inside \(inherited)")
            }
            own = declared
        }
        if let own { classes[path, default: []].insert(own) }
        if case .string(let ref)? = node["$ref"], let target = set.resolve(ref, from: file) {
            classify(
                target.node, file: target.file, path: path, inherited: own, depth: depth + 1,
                set: set, into: &classes)
        }
        if case .object(let props)? = node["properties"] {
            for (name, child) in props {
                classify(
                    child, file: file, path: "\(path).\(name)", inherited: own,
                    depth: depth + 1, set: set, into: &classes)
            }
        }
        for (key, suffix) in [("additionalProperties", ".*"), ("items", "[]")] {
            if let child = node[key], case .object = child {
                classify(
                    child, file: file, path: path + suffix, inherited: own, depth: depth + 1,
                    set: set, into: &classes)
            }
        }
    }

    /// Map keys that break an `x-aviary-key-pattern`, which the shared validator does not
    /// check (for example an agent id under `agents`).
    static func mapKeyProblems(
        _ value: JSONValue, against schema: JSONValue, file: String, set: SchemaSet,
        path: String = ""
    ) -> [String] {
        var schema = schema
        var file = file
        var hops = 0
        while case .string(let ref)? = schema["$ref"], hops < 8,
            let target = set.resolve(ref, from: file)
        {
            if schema["properties"] != nil || schema["additionalProperties"] != nil { break }
            schema = target.node
            file = target.file
            hops += 1
        }
        var problems: [String] = []
        switch value {
        case .object(let members):
            if case .string(let pattern)? = schema["x-aviary-key-pattern"] {
                let regex = try? NSRegularExpression(pattern: pattern)
                for name in members.keys {
                    let range = NSRange(name.startIndex..., in: name)
                    if regex?.firstMatch(in: name, range: range) == nil {
                        problems.append("\(path).\(name): key does not match \(pattern)")
                    }
                }
            }
            for (name, member) in members {
                let child = schema["properties"]?[name] ?? schema["additionalProperties"]
                if let child, case .object = child {
                    problems += mapKeyProblems(
                        member, against: child, file: file, set: set, path: "\(path).\(name)")
                }
            }
        case .array(let items):
            if let child = schema["items"] {
                for (index, item) in items.enumerated() {
                    problems += mapKeyProblems(
                        item, against: child, file: file, set: set, path: "\(path)[\(index)]")
                }
            }
        default:
            break
        }
        return problems
    }
}
