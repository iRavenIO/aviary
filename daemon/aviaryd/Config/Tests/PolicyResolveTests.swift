import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// A run resolved with a policy: the stamp, the policy kept whole, the
/// forced value, a refusal for an invalid policy, and today's result without one.
@Suite struct PolicyResolveTests {
    typealias S = PolicySourceTests

    static let resolver = RunConfigResolver(physicalMemory: 16 << 30)

    static func resolve(_ fs: S.FakeFileSystem, overrides: ConfigNode? = nil)
        throws(AviaryError) -> RunConfigResolver.Resolved
    {
        try resolver.resolve(
            S.loader(fs).load(), projectFolder: nil, runOverrides: overrides)
    }

    @Test func activePolicyGivesStampDocumentAndForcedValue() throws {
        let flag = try NodeBuilder.json(
            #"{"run": {"network": {"mode": "open"}}}"#, file: "/test/run.flags")
        let resolved = try Self.resolve(S.both(), overrides: flag)
        let stamp = try #require(resolved.policyStamp)
        #expect(stamp.id == "acme-admin" && stamp.version == 4 && stamp.source == .system)
        #expect(stamp.sha384.count == 96)
        #expect(resolved.policy?.document.id == "acme-admin")
        #expect(resolved.config.tree["run"]?["network"]?["mode"]?.string == "allowlist")
    }

    @Test func invalidPolicyRefusesWithItsDiagnostics() {
        let fs = S.both()
        fs.items[S.systemPath]?.data = Data("schema: 1\nkind: Policy\nid: BAD ID\n".utf8)
        do {
            _ = try Self.resolve(fs)
            Issue.record("resolved with an invalid policy")
        } catch {
            #expect(error.code == .configInvalid)
            #expect(!error.diagnostics.isEmpty)
        }
    }

    /// A preset no run can start with stops the run that uses it, by name, and no other.
    @Test(arguments: [
        (
            "defaults: {run: {guest: {user: root}}}", "defaults.run.guest.user",
            #"{"run": {"guest": {"user": "agent"}}}"#
        ),
        (
            "defaults: {run: {profile: full-access}}", "defaults.run.profile",
            #"{"run": {"profile": "strict"}}"#
        ),
        (
            "defaults: {run: {ports: [\"80\"]}}", "defaults.run.ports[0]",
            #"{"run": {"ports": []}}"#
        ),
        (
            "defaults: {run: {network: {allowPrivate: [8.8.8.0/24]}}}",
            "defaults.run.network.allowPrivate[0]", nil
        ),
        ("allow: {run.guest.user: [root]}", "allow.run.guest.user", nil),
    ])
    func aPresetStopsOnlyTheRunThatUsesIt(_ body: String, _ key: String, _ own: String?) throws {
        let fs = S.both()
        fs.items[S.systemPath]?.data = Data(
            "schema: 1\nkind: Policy\nid: acme\nversion: 3\n\(body)\n".utf8)
        do {
            _ = try Self.resolve(fs)
            Issue.record("a run started with \(key)")
        } catch {
            #expect(error.code == .configInvalid)
            #expect(error.message.contains("the policy acme (version 3)"), "\(error.message)")
            #expect(error.message.contains(key + ":"), "\(error.message)")
            #expect(error.diagnostics.contains { $0.keyPath == key && $0.severity == .error })
        }
        guard let own else { return }
        // JSON is YAML too: a flag of the run and, for a key it may set, the Global file.
        let flag = try NodeBuilder.json(own, file: "/test/run.flags")
        #expect(try Self.resolve(fs, overrides: flag).policy?.document.id == "acme")
        if key.contains("ports") { return }
        fs.items[S.root + "/config.yaml"] = .init(
            kind: .file, owner: 501,
            data: Data("schema: 1\nkind: Global\n\(own.dropFirst().dropLast())\n".utf8))
        let resolved = try Self.resolve(fs)
        #expect(resolved.policy?.document.id == "acme")
    }

    @Test func noPolicyGivesTodaysResult() throws {
        let snapshot = S.loader(S.FakeFileSystem()).load()
        let resolved = try Self.resolver.resolve(snapshot, projectFolder: nil)
        let today = try RunConfigResolver.builder.build(
            Self.resolver.levels(global: snapshot.global, project: nil, runOverrides: nil))
        #expect(resolved.output == today)
        #expect(resolved.policy == nil && resolved.policyStamp == nil)
    }
}
