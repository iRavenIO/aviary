import AviaryConfig
import AviaryKit
import Foundation
import Testing

@testable import aviary

/// `aviary config keys`, on a fixture folder; no real configuration is read.
@Suite struct ConfigKeysCommandTests {
    static let none = ["AVIARY_SYSTEM_POLICY": ""]

    static var expected: [String] {
        var seen = Set<String>()
        return (ConfigKeyTable.keys(for: .global) + ConfigKeyTable.keys(for: .project))
            .filter { $0.policyClass != nil && !$0.path.hasPrefix("agents.*.run.") }
            .map(\.path).filter { seen.insert($0).inserted }
    }

    @Test func everyPolicyAndPreferenceKeyIsListed() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let result = await sandbox.run(
            ["config", "keys", "--root", sandbox.root], environment: Self.none)
        #expect(result.status == ExitStatus.valid, "\(result.error)")
        let lines = result.output.split(separator: "\n").map { $0.split(separator: " ").first }
        for path in Self.expected {
            #expect(lines.contains { $0 == Substring(path) }, "missing \(path)")
        }
    }

    @Test func jsonListsEveryKeyWithPolicyFacts() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(
            """
            {"schema": 1, "kind": "Policy", "id": "acme", "version": 3,
             "force": {"run": {"network": {"recordBodies": true}}}}
            """, to: sandbox.root + "/policy.yaml")
        let result = await sandbox.run(
            ["config", "keys", "--json", "--root", sandbox.root], environment: Self.none)
        #expect(result.status == ExitStatus.valid, "\(result.error)")
        let items = try #require(
            try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [[String: Any]])
        let paths = items.compactMap { $0["path"] as? String }
        #expect(Set(paths) == Set(Self.expected))
        let forced = items.first { $0["path"] as? String == "run.network.recordBodies" }
        #expect(forced?["source"] as? String == "POLICY")
        #expect(forced?["locked"] as? Bool == true)
    }

    private func items(_ sandbox: CLISandbox) async throws -> [[String: Any]] {
        let result = await sandbox.run(
            ["config", "keys", "--json", "--root", sandbox.root], environment: Self.none)
        #expect(result.status == ExitStatus.valid, "\(result.error)")
        return try #require(
            try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [[String: Any]])
    }

    // A policy sets run keys under `run` only (N1 to D of P3-4).
    @Test func noPerAgentRunKeyIsListed() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let paths = try await items(sandbox).compactMap { $0["path"] as? String }
        #expect(!paths.isEmpty)
        #expect(!paths.contains { $0.hasPrefix("agents.*.run.") })
    }

    // The default column is the built-in value in effect, not the schema's default.
    @Test func theDefaultIsTheBuiltInValue() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let row = try #require(
            try await items(sandbox).first {
                $0["path"] as? String == "run.network.registry.cooldownDays"
            })
        #expect(row["defaultValue"] as? String == "0")
    }

    // A policy that forces one entry of a `*` key shows it forced.
    @Test func aWildcardKeyShowsTheForcedEntry() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try sandbox.write(
            """
            {"schema": 1, "kind": "Policy", "id": "acme", "version": 3,
             "force": {"agents": {"codex": {"enabled": false}}}}
            """, to: sandbox.root + "/policy.yaml")
        let row = try #require(
            try await items(sandbox).first { $0["path"] as? String == "agents.*.enabled" })
        #expect(row["source"] as? String == "POLICY")
        #expect(row["locked"] as? Bool == true)
    }

    @Test func builtInPrintsTheListsOfBuiltInLists() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let table = await sandbox.run(
            ["config", "keys", "--built-in", "--root", sandbox.root], environment: Self.none)
        #expect(table.status == ExitStatus.valid, "\(table.error)")
        let lines = Set(
            table.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        for word in BuiltInLists.protectedDefaults.map(\.pattern) + BuiltInLists.vmLocal
            + BuiltInLists.blockedCountries
        {
            #expect(lines.contains(word), "missing \(word)")
        }
        let json = await sandbox.run(
            ["config", "keys", "--built-in", "--json", "--root", sandbox.root],
            environment: Self.none)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(json.output.utf8)) as? [String: Any])
        #expect(
            object["protectedPatterns"] as? [String]
                == BuiltInLists.protectedDefaults.map(\.pattern))
        #expect(object["vmLocalFolders"] as? [String] == BuiltInLists.vmLocal)
        #expect(object["blockedCountries"] as? [String] == BuiltInLists.blockedCountries)
        let excludes = try #require(object["excludes"] as? [[String: Any]])
        #expect(
            excludes.compactMap { $0["pattern"] as? String } == BuiltInLists.excludes.map(\.pattern)
        )
    }
}
