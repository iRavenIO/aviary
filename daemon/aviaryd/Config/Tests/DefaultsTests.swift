import Foundation
import Testing

@testable import AviaryConfig

/// Checks the built-in defaults (level 1) against the key reference
/// (`tests/fixtures/config/key-reference-13.4.txt`) and the `default` keywords of the schema
/// files, both read from the repository, and the built-in lists.
@Suite struct DefaultsTests {
    typealias JSONValue = SchemaFileTests.JSONValue

    static let gib: UInt64 = 1 << 30
    /// A machine where the Standard profile is not lowered (40% is above 12 GB).
    static let largeMac = 64 * gib
    static let smallMac = 16 * gib

    // MARK: Key reference and schemas

    @Test func everyKeyReferenceDefaultIsBuiltInAndNoOtherKeyIs() throws {
        let tree = BuiltInDefaults.tree(physicalMemory: Self.largeMac)
        let rows = try SchemaFileTests.KeyReference.load()
        #expect(rows.count == 45)
        for row in rows {
            let node = tree.node(at: try KeyPath(parsing: row.key))
            if let expected = row.defaultValue {
                #expect(node.map(Self.json) == expected, "\(row.key)")
            } else {
                #expect(node == nil, "\(row.key) has no default in 13.4 but is built in")
            }
        }
    }

    @Test func everySchemaDefaultIsBuiltInWithTheSameValue() throws {
        let tree = BuiltInDefaults.tree(physicalMemory: Self.largeMac)
        let defaults = try Self.schemaDefaults(tree: tree)
        // 25 Global-only, 25 run and 5 image defaults: a guard that the walk reached them all.
        #expect(defaults.count >= 55)
        for (path, expected) in defaults {
            let node = tree.node(at: try KeyPath(parsing: path))
            #expect(node.map(Self.json) == expected, "\(path)")
        }
    }

    @Test func everyBuiltInValueHasASchemaDefault() throws {
        let tree = BuiltInDefaults.tree(physicalMemory: Self.largeMac)
        let covered = Set(try Self.schemaDefaults(tree: tree).map(\.path))
        for path in Self.leafPaths(tree) {
            let keys = path.split(separator: ".").map(String.init)
            let hit = (1...keys.count).contains {
                covered.contains(keys[0..<$0].joined(separator: "."))
            }
            #expect(hit, "\(path) is built in but no schema gives it a default")
        }
    }

    /// The Standard memory depends on the machine; the schema can only hold
    /// the 12 GB. On a 16 GB Mac that is the one value that differs.
    @Test func onlyStandardMemoryDependsOnTheMachine() {
        let large = BuiltInDefaults.tree(physicalMemory: Self.largeMac)
        let small = BuiltInDefaults.tree(physicalMemory: Self.smallMac)
        var differing: [String] = []
        for path in Self.leafPaths(large) {
            let key = try? KeyPath(parsing: path)
            let a = key.flatMap { large.node(at: $0) }.map(Self.json)
            let b = key.flatMap { small.node(at: $0) }.map(Self.json)
            if a != b { differing.append(path) }
        }
        #expect(differing == ["vm.profiles.standard.memory"])
        let memory = KeyPath(keys: "vm", "profiles", "standard", "memory")
        #expect(small.node(at: memory)?.string == "6GB")
        #expect(large.node(at: memory)?.string == "12GB")
    }

    // MARK: Standard memory

    @Test func standardMemoryIsTheSmallerOf12GBAnd40Percent() {
        let cases: [(UInt64, Int)] = [
            (16, 6), (64, 12), (8, 3), (24, 9), (30, 12), (29, 11), (32, 12), (128, 12), (2, 1),
        ]
        for (physical, expected) in cases {
            #expect(
                BuiltInDefaults.standardMemoryGB(physicalMemory: physical * Self.gib) == expected,
                "\(physical) GB")
        }
        #expect(BuiltInDefaults.standardMemoryGB(physicalMemory: 0) == 1)
        #expect(BuiltInDefaults.standardMemoryGB(physicalMemory: .max) == 12)
    }

    @Test func smallAndLargeProfilesFollowSection8_11() {
        let profiles = BuiltInDefaults.vmProfiles(physicalMemory: Self.smallMac)
        #expect(
            profiles == [
                BuiltInVMProfile(name: "small", cpus: 2, memoryGB: 4),
                BuiltInVMProfile(name: "standard", cpus: 4, memoryGB: 6),
                BuiltInVMProfile(name: "large", cpus: 8, memoryGB: 24),
            ])
        #expect(profiles.map(\.memory) == ["4GB", "6GB", "24GB"])
    }

    // MARK: Shape and marks

    /// Level one is the open-network profile.
    @Test func levelOneIsTheOpenNetworkProfile() {
        let tree = BuiltInDefaults.tree(physicalMemory: Self.smallMac)
        #expect(tree.node(at: KeyPath(keys: "run", "profile"))?.string == "open-network")
        #expect(tree.node(at: KeyPath(keys: "run", "network", "mode"))?.string == "open")
        let expansion = SecurityProfile.openNetwork.expansion
        #expect(expansion.count == 4)
        for (key, value) in expansion {
            #expect(tree.node(at: key)?.string == value, "\(key)")
        }
    }

    @Test func everyMarkPointsIntoTheBuiltInFileInWritingOrder() {
        let tree = BuiltInDefaults.tree(physicalMemory: Self.smallMac)
        var lastKeyLine = 0
        var keyCount = 0
        tree.walk { path, located in
            #expect(located.valueMark.file == "<built-in>", "\(path)")
            #expect(located.valueMark.line >= 1 && located.valueMark.column >= 1, "\(path)")
            if let keyMark = located.keyMark {
                #expect(keyMark.file == "<built-in>", "\(path)")
                #expect(keyMark.line > lastKeyLine, "\(path): key lines must increase")
                #expect(keyMark.column == 1 + 2 * (path.components.count - 1), "\(path)")
                lastKeyLine = keyMark.line
                keyCount += 1
            }
        }
        #expect(keyCount > 60)
        let snapshot = KeyPath(keys: "run", "filesystem", "direct", "snapshot")
        let located = tree.locate(snapshot)
        #expect(located?.keyMark?.column == 7)
        #expect(located?.valueMark.column == 7 + "snapshot: ".count)
        #expect(located?.valueMark.line == located?.keyMark?.line)
    }

    @Test func treeIsTheSameEveryTime() {
        let a = BuiltInDefaults.tree(physicalMemory: Self.smallMac)
        let b = BuiltInDefaults.tree(physicalMemory: Self.smallMac)
        #expect(a == b)
        #expect(
            a.keys == [
                "app", "run", "image", "images", "vm", "security", "storage", "agents",
                "advanced", "features", "access", "integrations", "log", "desktop",
            ])
    }

    // MARK: Built-in lists

    @Test func vmLocalIsTheListOfSection9_4() {
        let tree = BuiltInDefaults.tree(physicalMemory: Self.smallMac)
        let expected = [
            "node_modules", ".venv", "venv", "target", ".gradle", "DerivedData", "__pycache__",
            ".pytest_cache",
        ]
        #expect(BuiltInLists.vmLocal == expected)
        let node = tree.node(at: KeyPath(keys: "run", "filesystem", "vmLocal"))
        #expect(node?.sequence?.compactMap(\.string) == expected)
    }

    @Test func protectedDefaultsAreTheListOfSection9_7() {
        let list = BuiltInLists.protectedDefaults
        let counts = Dictionary(grouping: list, by: \.group).mapValues(\.count)
        #expect(counts[.agentAndEditor] == 10)
        #expect(counts[.gitAndCI] == 12)
        #expect(counts[.buildAndRun] == 17)
        #expect(counts[.dependencyLocks] == 12)
        #expect(Set(list.map(\.pattern)).count == list.count, "a pattern is listed twice")
        #expect(list.filter(\.directMountOnly).map(\.pattern) == [".git/hooks/**", ".git/config"])
        for pattern in ["CLAUDE.md", ".mcp.json", "lefthook.yml", "compose*.yml", "Podfile.lock"] {
            #expect(list.contains { $0.pattern == pattern }, "\(pattern)")
        }
        #expect(
            BuiltInLists.protectedConditions == [
                .gainsExecutableBit, .symlink, .hiddenCharacters,
            ])
    }

    @Test func excludesAreTheListOfSection9_11AndUnremovable() {
        let list = BuiltInLists.excludes
        #expect(list.count == 16)
        let allUnremovable = list.allSatisfy { $0.unremovable }
        #expect(allUnremovable)
        #expect(Set(list.map(\.pattern)).count == list.count, "a pattern is listed twice")
        let envStar = list.first { $0.pattern == ".env.*" }
        #expect(envStar?.exceptions == [".env.example", ".env.sample", ".env.template"])
        #expect(
            list.filter(\.onlyWithAuthToken).map(\.pattern) == [".npmrc", ".pypirc", ".yarnrc.yml"])
        for pattern in [".env", "*.pem", "*.keystore", "id_ed25519*", ".git-credentials"] {
            #expect(list.contains { $0.pattern == pattern }, "\(pattern)")
        }
    }

    // MARK: Helpers

    /// A built-in node as a JSON value, to compare with the fixture and schema defaults.
    static func json(_ node: ConfigNode) -> JSONValue {
        switch node.value {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .int(let i): return .int(i)
        case .float(let d): return .number(d)
        case .string(let s): return .string(s)
        case .sequence(let items): return .array(items.map(json))
        case .mapping(let entries):
            var object: [String: JSONValue] = [:]
            for entry in entries { object[entry.key] = json(entry.value) }
            return .object(object)
        }
    }

    /// Paths of the scalar values, sequences and empty mappings of `tree`, which are its
    /// leaves for the purpose of a default.
    static func leafPaths(_ tree: ConfigNode) -> [String] {
        var out: [String] = []
        tree.walk { path, located in
            guard !path.isRoot,
                !path.components.contains(where: { if case .index = $0 { true } else { false } })
            else { return }
            if let entries = located.node.entries, !entries.isEmpty { return }
            out.append(path.description)
        }
        return out
    }

    /// Every `default` of the Global schema, and of the Project schema's `image` section, by
    /// dotted key path. A map with open keys (`agents`) contributes its entry defaults once
    /// for each key the built-in tree has under it.
    static func schemaDefaults(tree: ConfigNode) throws -> [(path: String, value: JSONValue)] {
        let set = try SchemaFileTests.SchemaSet.load()
        var out: [(path: String, value: JSONValue)] = []
        let global = "config-global-v1.schema.json"
        let project = "config-project-v1.schema.json"
        guard let globalRoot = set.files[global],
            let image = set.files[project]?["properties"]?["image"]
        else {
            Issue.record("schema files are missing")
            return []
        }
        collect(globalRoot, file: global, path: [], set: set, tree: tree, into: &out)
        collect(image, file: project, path: ["image"], set: set, tree: tree, into: &out)
        return out
    }

    private static func collect(
        _ schema: JSONValue, file: String, path: [String], set: SchemaFileTests.SchemaSet,
        tree: ConfigNode, into out: inout [(path: String, value: JSONValue)]
    ) {
        if let value = schema["default"] { out.append((path.joined(separator: "."), value)) }
        var current = (file: file, node: schema)
        var hops = 0
        while current.node["properties"] == nil, current.node["additionalProperties"] == nil,
            case .string(let ref)? = current.node["$ref"], hops < 8,
            let next = set.resolve(ref, from: current.file)
        {
            current = next
            hops += 1
        }
        if case .object(let properties)? = current.node["properties"] {
            for (name, child) in properties {
                collect(
                    child, file: current.file, path: path + [name], set: set, tree: tree,
                    into: &out)
            }
        }
        if case .object = current.node["additionalProperties"],
            let template = current.node["additionalProperties"],
            let present = tree.node(at: KeyPath(path.map { .key($0) }))
        {
            for name in present.keys {
                collect(
                    template, file: current.file, path: path + [name], set: set, tree: tree,
                    into: &out)
            }
        }
    }
}
