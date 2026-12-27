import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The one check: each kind of change refused when the policy
/// forbids it, passed when it allows it, and every change passed with no policy.
@Suite struct PolicyGateTests {
    typealias P = PolicyFoldTests

    static let mark = SourceMark(file: "/test/file.yaml", line: 1, column: 1)

    static func node(_ json: String) throws -> ConfigNode {
        try NodeBuilder.json(json, file: "/test/file.yaml")
    }

    static func policy() throws -> PolicyDocument {
        try P.policy(
            force: #"""
                {"run": {"network": {"mode": "allowlist", "deny": ["evil.example"]},
                         "agent": {"skipPermissions": false, "args": ["--safe"]}}}
                """#,
            allow: #"""
                {"run.profile": ["strict", "open-network"],
                 "run.vm.cpus": {"min": 2, "max": 8},
                 "run.network.allow": {"hosts": ["*.acme.example", "api.anthropic.com"]}}
                """#)
    }

    /// The refusal names the policy's id and version.
    static func expectRefusal(_ body: () throws(AviaryError) -> Void) {
        do {
            try body()
            Issue.record("the change was not refused")
        } catch {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("acme") && error.message.contains("version 7"))
        }
    }

    // MARK: Single keys

    @Test func aForcedModeRefusesAnotherModeAndPassesItsOwn() throws {
        let policy = try Self.policy()
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkSet(PolicyGate.networkModePath, to: .string("open"), under: policy)
        }
        try PolicyGate.checkSet(PolicyGate.networkModePath, to: .string("allowlist"), under: policy)
    }

    @Test func aForcedPermissionRefusesSkip() throws {
        let policy = try Self.policy()
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkSet(PolicyGate.skipPermissionsPath, to: .bool(true), under: policy)
        }
        try PolicyGate.checkSet(PolicyGate.skipPermissionsPath, to: .bool(false), under: policy)
    }

    @Test func aSetAndARangeRefuseOutsideValues() throws {
        let policy = try Self.policy()
        let profile = KeyPath(keys: "run", "profile")
        let cpus = KeyPath(keys: "run", "vm", "cpus")
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkSet(profile, to: .string("full-access"), under: policy)
        }
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkSet(cpus, to: .int(32), under: policy)
        }
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkSet(cpus, to: .int(1), under: policy)
        }
        try PolicyGate.checkSet(profile, to: .string("strict"), under: policy)
        try PolicyGate.checkSet(cpus, to: .int(4), under: policy)
    }

    @Test func removingAKeyIsNeverRefused() throws {
        try PolicyGate.checkSet(PolicyGate.networkModePath, to: nil, under: try Self.policy())
    }

    @Test func aReplaceListMustEqualTheForcedListAndAnAddListMayDiffer() throws {
        let policy = try Self.policy()
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkSet(
                KeyPath(keys: "run", "agent", "args"), to: try! Self.node(#"["--yolo"]"#),
                under: policy)
        }
        // Rule add: the fold keeps the forced entry whatever the person's list holds.
        try PolicyGate.checkSet(
            KeyPath(keys: "run", "network", "deny"), to: try Self.node(#"["other.example"]"#),
            under: policy)
    }

    // MARK: Network rules

    @Test func aRuleOutsideTheCeilingIsRefused() throws {
        let policy = try Self.policy()
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkAddNetworkRule(host: "exfil.example.net", under: policy)
        }
        // `*.d` matches subdomains only, not `d` itself.
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkAddNetworkRule(host: "acme.example", under: policy)
        }
        try PolicyGate.checkAddNetworkRule(host: "git.acme.example", under: policy)
        try PolicyGate.checkAddNetworkRule(host: "API.Anthropic.com", under: policy)
    }

    @Test func aForcedBlockedModeRefusesEveryRule() throws {
        let policy = try P.policy(force: #"{"run": {"network": {"mode": "blocked"}}}"#)
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkAddNetworkRule(host: "api.anthropic.com", under: policy)
        }
    }

    @Test func aForcedReplaceListTakesNoEntry() throws {
        let policy = try Self.policy()
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkAddEntry(
                ConfigNode(.string("--more"), mark: Self.mark),
                toList: KeyPath(keys: "run", "agent", "args"), under: policy)
        }
    }

    // MARK: Whole files

    @Test func aFileWithAForcedKeyChangedIsRefused() throws {
        let file = try Self.node(#"{"run": {"network": {"mode": "open"}}}"#)
        Self.expectRefusal { () throws(AviaryError) in
            try PolicyGate.checkFile(file, under: try! Self.policy())
        }
    }

    @Test func aFileWithAValueOutsideAllowIsRefused() throws {
        let policy = try Self.policy()
        for json in [
            #"{"run": {"profile": "full-access"}}"#,
            #"{"run": {"vm": {"cpus": 64}}}"#,
            #"{"run": {"network": {"allow": [{"host": "api.anthropic.com"}, {"host": "x.io"}]}}}"#,
            #"{"run": {"network": {"allow": "not-a-list"}}}"#,
        ] {
            let file = try Self.node(json)
            Self.expectRefusal { () throws(AviaryError) in
                try PolicyGate.checkFile(file, under: policy)
            }
        }
    }

    @Test func aFileWithinThePolicyPasses() throws {
        let file = try Self.node(
            #"""
            {"schema": 1, "kind": "Global",
             "run": {"profile": "strict", "vm": {"cpus": 4},
                     "network": {"mode": "allowlist", "deny": ["mine.example"],
                                 "allow": [{"host": "npm.acme.example"}]},
                     "agent": {"skipPermissions": false, "args": ["--safe"]}}}
            """#)
        try PolicyGate.checkFile(file, under: try Self.policy())
    }

    // MARK: No policy

    @Test func noPolicyPassesEverything() throws {
        try PolicyGate.checkSet(PolicyGate.networkModePath, to: .string("open"), under: nil)
        try PolicyGate.checkSet(PolicyGate.skipPermissionsPath, to: .bool(true), under: nil)
        try PolicyGate.checkSet(PolicyGate.mcpWayPath("github"), to: .string("host"), under: nil)
        try PolicyGate.checkAddNetworkRule(host: "exfil.example.net", under: nil)
        try PolicyGate.checkFile(
            try Self.node(#"{"run": {"network": {"mode": "open"}, "vm": {"cpus": 64}}}"#),
            under: nil)
    }

    // MARK: Features and access

    @Test func aPolicyPathIsNeverAWriteTarget() {
        let paths: [String?] = ["/Users/me/.aviary/policy.yaml", "/Library/Aviary/policy.yaml"]
        for target in [
            "/Users/me/.aviary/policy.yaml", "/Users/me/.aviary/./policy.yaml",
            "/Library/Aviary/policy.yaml",
        ] {
            do {
                try PolicyGate.checkWriteTarget(target, policyPaths: paths)
                Issue.record("a policy path was accepted: \(target)")
            } catch {
                #expect(error.message.contains("policy file"))
            }
        }
        #expect(throws: Never.self) {
            try PolicyGate.checkWriteTarget("/Users/me/.aviary/config.yaml", policyPaths: paths)
        }
    }

    // MARK: A run's own policy

    @Test func aLivingRunKeepsItsStartPolicy() throws {
        let started = ActivePolicy(
            document: try Self.policy(), source: .person, path: "/p", sha384: "x", notices: [])
        #expect(RunStartPolicy.living(started).document { nil }?.id == "acme")
        #expect(RunStartPolicy.living(nil).document { try! Self.policy() } == nil)
        #expect(RunStartPolicy.notLiving.document { try! Self.policy() }?.id == "acme")
    }
}
