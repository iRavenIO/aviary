import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The Policy kind and the policy annotations of the schemas.
@Suite struct PolicySchemaTests {
    /// The policy, with its allow forms.
    static let fixture = #"""
        {"schema": 1, "kind": "Policy", "id": "acme-engineering", "version": 12,
         "force": {
           "run": {"network": {"recordBodies": true, "deny": ["*.pastebin.com"]}},
           "failClosed": true},
         "defaults": {"run": {"profile": "strict"}, "image": {"base": "ubuntu"}},
         "allow": {
           "run.profile": ["strict", "open-network"],
           "run.vm.cpus": {"max": 8},
           "run.network.allow": {"hosts": ["*.acme.example", "api.anthropic.com"]}}}
        """#

    static func table() -> [(kind: ConfigKind, info: ConfigKeyInfo)] {
        ConfigKind.allCases.flatMap { kind in
            ConfigKeyTable.keys(for: kind).map { (kind, $0) }
        }
    }

    static func info(_ path: String, in kind: ConfigKind) throws -> ConfigKeyInfo {
        try #require(ConfigKeyTable.keys(for: kind).first { $0.path == path }, "\(kind) \(path)")
    }

    @Test func fixturePolicyValidates() throws {
        let document = try SchemaPassTests.json(Self.fixture)
        #expect(SchemaPass.check(document).map { $0.render() } == [])
        #expect(SchemaPass.check(document, expectedKind: .policy).isEmpty)
        #expect(SchemaPass.level(of: .policy) == nil)
    }

    @Test func policyHeaderIsChecked() throws {
        func problems(_ text: String) throws -> [String: String] {
            let found = SchemaPass.check(try SchemaPassTests.json(text))
            return Dictionary(found.map { ($0.keyPath, $0.problem) }) { first, _ in first }
        }
        let bad = try problems(
            #"{"schema": 1, "kind": "Policy", "id": "Acme_1", "version": 0, "extra": 1}"#)
        #expect(Set(bad.keys) == ["id", "version", "extra"])
        let bare = try SchemaPassTests.json(#"{"schema": 1, "kind": "Policy"}"#)
        let missing = SchemaPass.check(bare).map(\.problem)
        #expect(missing.contains("missing required key `id`"))
        #expect(missing.contains("missing required key `version`"))
        let tooLong = String(repeating: "a", count: 64)
        #expect(
            try problems(#"{"schema": 1, "kind": "Policy", "id": "\#(tooLong)", "version": 1}"#)
                .keys.contains("id"))
        #expect(
            try problems(#"{"schema": 1, "kind": "Policy", "id": "a-1", "version": 1}"#).isEmpty)
        // A policy does not name the project.
        let project = try problems(
            #"{"schema": 1, "kind": "Policy", "id": "a", "version": 1, "force": {"project": {}}}"#)
        #expect(project.keys.contains("force.project"))
    }

    @Test func policyIsNoLevelAndHasNoKindFolder() throws {
        let root = ConfigRoot(path: "/tmp/aviary-policy-test")
        #expect(root.kindFolderPath(.policy) == nil)
        #expect(SchemaPass.level(of: .policy) == nil)
        #expect(ConfigKind(rawValue: "Policy") == .policy)
    }

    /// The keys with no class. A key with levels has a class of its own or of an ancestor
    /// row, or it is a structure row whose descendants have one (a section or a map).
    @Test func everyKeyWithLevelsHasAClassOrIsStructure() {
        let identity: Set<String> = [
            "schema", "kind", "project.id", "project.name", "project.path", "id", "definition",
            "name", "os", "from", "agents", "baseImage.version",
        ]
        for kind in ConfigKind.allCases where kind != .policy {
            let rows = ConfigKeyTable.keys(for: kind)
            let classes = Dictionary(uniqueKeysWithValues: rows.map { ($0.path, $0.policyClass) })
            for info in rows where !info.levels.isEmpty {
                if identity.contains(info.path) { continue }
                var own = info.policyClass
                var parts = info.path.split(separator: ".").map(String.init)
                while own == nil, parts.count > 1 {
                    parts.removeLast()
                    own = classes[parts.joined(separator: ".")] ?? nil
                }
                let hasDescendant = rows.contains {
                    $0.path.hasPrefix(info.path + ".") && $0.policyClass != nil
                }
                #expect(own != nil || hasDescendant, "\(kind) \(info.path) has no policy class")
            }
        }
    }

    /// Every list key of class policy declares a merge rule, but for the two lists
    /// There is no merge rule for `run.network.disable` (never drops a policy rule) and
    /// `image.users`.
    @Test func everyPolicyListKeyHasAMergeRule() {
        let noRule: Set<String> = ["run.network.disable", "image.users"]
        let lists = Set(Self.table().filter { $0.info.merge != nil }.map(\.info.path))
        #expect(lists.count >= 14)
        for (kind, info) in Self.table() where info.policyClass == .policy && kind != .policy {
            if info.merge == nil, !noRule.contains(info.path) {
                // Scalar keys have a default that is not a list, or none.
                if case .array? = info.defaultValue {
                    Issue.record("\(kind) \(info.path) is a policy list with no merge rule")
                }
            }
        }
        #expect(Self.table().allSatisfy { $0.info.merge == nil || $0.info.policyClass == .policy })
    }

    @Test func spotChecksOfClassAndMerge() throws {
        let deny = try Self.info("run.network.deny", in: .global)
        #expect(deny.policyClass == .policy && deny.merge == .add)
        let allow = try Self.info("run.network.allow", in: .project)
        #expect(allow.policyClass == .policy && allow.merge == .ceiling)
        let args = try Self.info("run.agent.args", in: .agent)
        #expect(args.policyClass == .policy && args.merge == .replace)
        let terminal = try Self.info("app.terminalApp", in: .global)
        #expect(terminal.policyClass == .preference && terminal.merge == nil)
        let failClosed = try Self.info("failClosed", in: .project)
        #expect(failClosed.policyClass == .policy)
        let base = try Self.info("image.base", in: .project)
        #expect(base.policyClass == .policy)
        let os = try Self.info("image.os", in: .project)
        #expect(os.policyClass == .preference)
        let hosts = try Self.info("mcp.servers.*.hosts", in: .project)
        #expect(hosts.merge == .ceiling)
        // A structure key carries no class.
        #expect(try Self.info("run.network", in: .global).policyClass == nil)
        // The Policy kind itself: its own header keys carry none.
        #expect(try Self.info("version", in: .policy).policyClass == nil)
    }
}
