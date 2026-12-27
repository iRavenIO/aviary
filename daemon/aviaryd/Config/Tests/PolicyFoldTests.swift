import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The policy in the precedence fold: force,
/// defaults, allow and the list rules, and a nil policy that changes nothing.
@Suite struct PolicyFoldTests {
    typealias T = PrecedenceFoldTests

    static let policyFile = "/test/policy.yaml"

    /// A policy from the JSON of its `force`, `defaults` and `allow`.
    static func policy(
        force: String = "{}", defaults: String = "{}", allow: String = "{}"
    ) throws -> PolicyDocument {
        let text =
            #"{"schema": 1, "kind": "Policy", "id": "acme", "version": 7, "force": "#
            + force + #", "defaults": "# + defaults + #", "allow": "# + allow + "}"
        let parsed = PolicyDocument.parse(
            try NodeBuilder.json(text, file: policyFile), file: policyFile)
        #expect(parsed.diagnostics.map { $0.render() } == [])
        return try #require(parsed.document)
    }

    static func origin(_ result: FoldResult, _ text: String) throws -> ValueOrigin {
        try #require(result.origins[text]).origin
    }

    static func refused(_ result: FoldResult, _ text: String) -> [RefusedValue] {
        result.refused.filter { $0.path == T.path(text) }
    }

    // MARK: Force

    @Test func forcedScalarBeatsRunFlag() throws {
        let levels = [
            try T.level(.global, #"{"run": {"network": {"mode": "open"}}}"#),
            try T.level(.run, #"{"run": {"network": {"mode": "open"}}}"#),
        ]
        let policy = try Self.policy(force: #"{"run": {"network": {"mode": "allowlist"}}}"#)
        let result = PrecedenceFold.fold(levels, policy: policy)
        #expect(T.string(result, "run.network.mode") == "allowlist")
        let origin = try Self.origin(result, "run.network.mode")
        #expect(origin.level == .policy)
        #expect(origin.locked)
        #expect(origin.mark.file == Self.policyFile)
        // Nothing changes silently: the run flag shows as overridden.
        #expect(
            result.origins["run.network.mode"]?.overridden.map(\.origin.level) == [
                .global, .run,
            ])
        // Negative control: without the policy the run flag wins.
        #expect(T.string(PrecedenceFold.fold(levels), "run.network.mode") == "open")
    }

    @Test func forcedProfileExpandsAboveTheRun() throws {
        let levels = [try T.level(.run, #"{"run": {"profile": "full-access"}}"#)]
        let policy = try Self.policy(force: #"{"run": {"profile": "strict"}}"#)
        let result = PrecedenceFold.fold(levels, policy: policy)
        #expect(T.string(result, "run.profile") == "strict")
        #expect(T.string(result, "run.network.mode") == "allowlist")
        #expect(try Self.origin(result, "run.network.mode").locked)
    }

    @Test func forcedAllowRuleSurvivesDisable() throws {
        let levels = [
            try T.level(.global, #"{"run": {"network": {"deny": ["x.example"]}}}"#),
            try T.level(.project, #"{"run": {"network": {"disable": ["corp"]}}}"#),
            try T.level(.run, #"{"run": {"network": {"deny": ["*.pastebin.com"]}}}"#),
        ]
        let force = #"""
            {"run": {"network": {
              "allow": [{"id": "corp", "host": "api.corp.example"}],
              "deny": ["*.pastebin.com"]}}}
            """#
        let policy = try Self.policy(force: force)
        let result = PrecedenceFold.fold(levels, policy: policy)
        #expect(T.ids(result) == ["corp"])
        #expect(result.droppedAllowRules.isEmpty)
        #expect(result.ignoredDisables.map(\.id) == ["corp"])
        #expect(result.ignoredDisables.first?.origin.level == .project)
        #expect(try Self.origin(result, "run.network.allow[0]").locked)
        #expect(T.strings(result, "run.network.deny") == ["x.example", "*.pastebin.com"])
        // The run wrote the forced deny entry too; it becomes the policy's and is locked.
        let deny = try Self.origin(result, "run.network.deny[1]")
        #expect(deny.level == .policy && deny.locked)
        #expect(!(try Self.origin(result, "run.network.deny[0]").locked))

        // Negative control: the same rule written by a level, not forced, is dropped.
        let unforced = PrecedenceFold.fold(
            levels + [
                try T.level(
                    .global,
                    #"{"run": {"network": {"allow": [{"id": "corp", "host": "api.corp.example"}]}}}"#
                )
            ])
        #expect(T.ids(unforced) == [])
        #expect(unforced.droppedAllowRules.map(\.id) == ["corp"])
    }

    @Test func listRulesUnderForce() throws {
        let levels = [
            try T.level(
                .global,
                #"{"run": {"network": {"blockCountries": ["RU"]}, "security": {"exclude": ["*.pem"]}}}"#
            ),
            try T.level(
                .run, #"{"run": {"ports": ["3000"], "agent": {"args": ["--yolo"]}}}"#),
        ]
        let force = #"""
            {"run": {
              "network": {"blockCountries": ["KP", "RU"]},
              "security": {"exclude": ["*.key"]},
              "ports": ["8080:80"],
              "agent": {"args": ["--safe"]}}}
            """#
        let result = PrecedenceFold.fold(
            levels, builtInExcludes: [], policy: try Self.policy(force: force))
        // add (a list that replaces between levels): the lower entries stay, the forced added.
        #expect(T.strings(result, "run.network.blockCountries") == ["RU", "KP"])
        #expect(try Self.origin(result, "run.network.blockCountries").locked)
        // add (a union list): the forced entry is present and locked.
        #expect(T.strings(result, "run.security.exclude") == ["*.pem", "*.key"])
        #expect(try Self.origin(result, "run.security.exclude[1]").locked)
        // ceiling under force behaves as add.
        #expect(T.strings(result, "run.ports") == ["3000", "8080:80"])
        // replace: the policy's list is the list.
        #expect(T.strings(result, "run.agent.args") == ["--safe"])
    }

    @Test func forcedMappingWinsOverLowerValueOfAnotherType() throws {
        // The built-in defaults may set any key, so a wrong type there is possible.
        let levels = [try T.level(.default, #"{"run": {"vm": 3}}"#)]
        let policy = try Self.policy(force: #"{"run": {"vm": {"cpus": 2}}}"#)
        let result = PrecedenceFold.fold(levels, builtInExcludes: [], policy: policy)
        #expect(result.value(at: T.path("run.vm.cpus"))?.int == 2)
        #expect(Self.refused(result, "run.vm").map(\.level) == [.default])
    }

    /// `run.context.sift` takes `force` and `allow` like any policy key.
    @Test func theSiftKeyTakesForceAndAllow() throws {
        let levels = [try T.level(.run, #"{"run": {"context": {"sift": "smart"}}}"#)]
        let forced = try Self.policy(force: #"{"run": {"context": {"sift": "off"}}}"#)
        let locked = PrecedenceFold.fold(levels, policy: forced)
        #expect(T.string(locked, "run.context.sift") == "off")
        #expect(try Self.origin(locked, "run.context.sift").locked)
        let allow = try Self.policy(allow: #"{"run.context.sift": ["off", "cap"]}"#)
        let limited = PrecedenceFold.fold(levels, policy: allow)
        #expect(Self.refused(limited, "run.context.sift").first?.level == .run)
        #expect(T.string(limited, "run.context.sift") != "smart")
        #expect(T.string(PrecedenceFold.fold(levels), "run.context.sift") == "smart")
    }

    /// A policy forces or limits `run.agent.subagents` and
    /// `run.agent.fold` like any policy key.
    @Test func theSubagentsAndFoldKeysTakeForceAndAllow() throws {
        let levels = [
            try T.level(.project, #"{"run": {"agent": {"subagents": true, "fold": "model"}}}"#)
        ]
        let forced = try Self.policy(
            force: #"{"run": {"agent": {"subagents": false, "fold": "off"}}}"#)
        let locked = PrecedenceFold.fold(levels, policy: forced)
        #expect(locked.value(at: T.path("run.agent.subagents"))?.bool == false)
        #expect(T.string(locked, "run.agent.fold") == "off")
        #expect(try Self.origin(locked, "run.agent.subagents").locked)
        #expect(try Self.origin(locked, "run.agent.fold").locked)
        let allow = try Self.policy(
            allow: #"{"run.agent.fold": ["off", "rules"], "run.agent.subagents": [false]}"#)
        let limited = PrecedenceFold.fold(levels, policy: allow)
        #expect(Self.refused(limited, "run.agent.fold").first?.level == .project)
        #expect(T.string(limited, "run.agent.fold") != "model")
        #expect(Self.refused(limited, "run.agent.subagents").first?.level == .project)
        #expect(limited.value(at: T.path("run.agent.subagents"))?.bool != true)
        #expect(T.string(PrecedenceFold.fold(levels), "run.agent.fold") == "model")
    }

    // MARK: Allow

    @Test func valueOutsideSetIsRefusedAndNextLevelApplies() throws {
        let levels = [
            try T.level(.global, #"{"run": {"profile": "open-network"}}"#),
            try T.level(.run, #"{"run": {"profile": "full-access"}}"#),
        ]
        let policy = try Self.policy(allow: #"{"run.profile": ["strict", "open-network"]}"#)
        let result = PrecedenceFold.fold(levels, policy: policy)
        #expect(T.string(result, "run.profile") == "open-network")
        #expect(T.string(result, "run.network.mode") == "open")
        #expect(T.string(result, "run.guest.user") == "agent")
        let refusal = try #require(Self.refused(result, "run.profile").first)
        #expect(refusal.level == .run)
        #expect(refusal.reason.contains("acme") && refusal.reason.contains("version 7"))
        #expect(refusal.reason.contains("strict, open-network"))
        let origin = try Self.origin(result, "run.profile")
        #expect(origin.allowed == .values(["strict", "open-network"]))
        #expect(!origin.locked)
        // Negative control: without the policy the run's profile wins.
        #expect(T.string(PrecedenceFold.fold(levels), "run.profile") == "full-access")
    }

    @Test func valueOutsideRangeIsRefusedAndNextLevelApplies() throws {
        let levels = [
            try T.level(.global, #"{"run": {"vm": {"cpus": 4}}}"#),
            try T.level(.project, #"{"run": {"vm": {"cpus": 1}}}"#),
            try T.level(.run, #"{"run": {"vm": {"cpus": 16}}}"#),
        ]
        let policy = try Self.policy(allow: #"{"run.vm.cpus": {"min": 2, "max": 8}}"#)
        let result = PrecedenceFold.fold(levels, policy: policy)
        #expect(result.value(at: T.path("run.vm.cpus"))?.int == 4)
        #expect(Self.refused(result, "run.vm.cpus").map(\.level) == [.project, .run])
        #expect(try Self.origin(result, "run.vm.cpus").allowed == .range(min: 2, max: 8))
        // A value of another type is outside a range.
        let text = PrecedenceFold.fold(
            [try T.level(.run, #"{"run": {"vm": {"cpus": "8"}}}"#)], policy: policy)
        #expect(Self.refused(text, "run.vm.cpus").count == 1)
    }

    @Test func nothingLeftGivesPolicyDefault() throws {
        let levels = [
            try T.level(.default, #"{"run": {"profile": "full-access"}}"#),
            try T.level(.global, #"{"run": {"profile": "direct"}}"#),
            try T.level(.run, #"{"run": {"profile": "full-access"}}"#),
        ]
        let policy = try Self.policy(
            defaults: #"{"run": {"profile": "strict"}}"#,
            allow: #"{"run.profile": ["strict", "open-network"]}"#)
        let result = PrecedenceFold.fold(levels, builtInExcludes: [], policy: policy)
        #expect(T.string(result, "run.profile") == "strict")
        #expect(T.string(result, "run.network.mode") == "allowlist")
        #expect(try Self.origin(result, "run.profile").level == .policyDefault)
        #expect(Self.refused(result, "run.profile").map(\.level) == [.default, .global, .run])
    }

    @Test func nothingLeftGivesFirstAllowed() throws {
        let levels = [
            try T.level(.default, #"{"run": {"profile": "full-access", "vm": {"cpus": 32}}}"#),
            try T.level(.run, #"{"run": {"profile": "direct", "vm": {"cpus": 1}}}"#),
        ]
        let policy = try Self.policy(
            allow:
                #"{"run.profile": ["open-network", "strict"], "run.vm.cpus": {"min": 2, "max": 8}}"#
        )
        let result = PrecedenceFold.fold(levels, builtInExcludes: [], policy: policy)
        #expect(T.string(result, "run.profile") == "open-network")
        // The first allowed profile expands like a policy default would.
        #expect(T.string(result, "run.network.mode") == "open")
        #expect(result.value(at: T.path("run.vm.cpus"))?.int == 2)
        let origin = try Self.origin(result, "run.profile")
        #expect(origin.level == .policyDefault && origin.mark.file == Self.policyFile)
        #expect(Self.refused(result, "run.vm.cpus").map(\.level) == [.default, .run])
    }

    @Test func ceilingRefusesEntriesOutsideIt() throws {
        let global = #"""
            {"run": {"network": {
              "allow": [
                {"id": "a", "host": "git.acme.example"},
                {"id": "b", "host": "evil.example"},
                {"id": "c", "host": "acme.example"},
                {"id": "d", "host": "api.anthropic.com"}],
              "tlsPassthrough": ["x.acme.example", "pastebin.com"]}}}
            """#
        let levels = [
            try T.level(.global, global),
            try T.level(
                .run,
                #"{"run": {"ports": ["3000", "22"], "filesystem": {"volumes": ["/Users/me/shared/a", "/Users/me/shared/../../etc", "/Users/me/sharedx"]}}}"#
            ),
        ]
        let allow = #"""
            {"run.network.allow": {"hosts": ["*.acme.example", "api.anthropic.com"]},
             "run.network.tlsPassthrough": ["*.acme.example"],
             "run.ports": ["3000"],
             "run.filesystem.volumes": {"paths": ["/Users/me/shared/"]}}
            """#
        let result = PrecedenceFold.fold(levels, policy: try Self.policy(allow: allow))
        #expect(T.ids(result) == ["a", "d"])
        #expect(T.strings(result, "run.network.tlsPassthrough") == ["x.acme.example"])
        #expect(T.strings(result, "run.ports") == ["3000"])
        #expect(T.strings(result, "run.filesystem.volumes") == ["/Users/me/shared/a"])
        #expect(
            Set(result.refused.map(\.path.description)) == [
                "run.network.allow[1]", "run.network.allow[2]", "run.network.tlsPassthrough[1]",
                "run.ports[1]", "run.filesystem.volumes[1]", "run.filesystem.volumes[2]",
            ])
        #expect(result.refused.allSatisfy { $0.reason.contains("acme") })
        // Negative control: without the policy every entry is kept.
        #expect(T.ids(PrecedenceFold.fold(levels)) == ["a", "b", "c", "d"])
    }

    // MARK: No policy

    @Test func nilPolicyEqualsAnEmptyPolicyOnRandomLevels() throws {
        let empty = try Self.policy()
        for seed in UInt64(1)...40 {
            let scenario = RandomLevels.make(seed: seed, forbidden: seed % 3 == 0)
            let plain = PrecedenceFold.fold(
                scenario.inputs, agentRuleIDs: scenario.agentOwnRuleIDs)
            let explicit = PrecedenceFold.fold(
                scenario.inputs, agentRuleIDs: scenario.agentOwnRuleIDs, policy: nil)
            #expect(plain == explicit, "seed \(seed)")
            let withEmpty = PrecedenceFold.fold(
                scenario.inputs, agentRuleIDs: scenario.agentOwnRuleIDs, policy: empty)
            #expect(withEmpty.tree.isEqualIgnoringMarks(to: plain.tree), "seed \(seed)")
            #expect(withEmpty.refused == plain.refused, "seed \(seed)")
            #expect(withEmpty.droppedAllowRules == plain.droppedAllowRules, "seed \(seed)")
            #expect(withEmpty.ignoredDisables == plain.ignoredDisables, "seed \(seed)")
            #expect(
                withEmpty.origins.all.map { $0.origin.origin }
                    == plain.origins.all.map { $0.origin.origin }, "seed \(seed)")
        }
    }

    @Test func aLevelClaimingToBeThePolicyIsRefused() throws {
        let levels = [
            try T.level(.run, #"{"run": {"network": {"mode": "allowlist"}}}"#),
            try T.level(.policy, #"{"run": {"network": {"mode": "open"}}}"#),
            try T.level(.policyDefault, #"{"advanced": {"logLevel": "debug"}}"#),
        ]
        let result = PrecedenceFold.fold(levels)
        #expect(T.string(result, "run.network.mode") == "allowlist")
        #expect(result.value(at: T.path("advanced.logLevel")) == nil)
        #expect(result.refused.map(\.level) == [.policy, .policyDefault])
    }

    // MARK: Origins

    @Test func originDecodesWithoutPolicyMembersAndEncodesAsBefore() throws {
        let mark = SourceMark(file: "/f", line: 1, column: 2)
        let plain = ValueOrigin(level: .run, mark: mark, keyMark: nil)
        let data = try JSONEncoder().encode(plain)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("locked") && !text.contains("allowed"))
        let old = #"{"level":"global","mark":{"file":"/f","line":1,"column":2}}"#
        let decoded = try JSONDecoder().decode(ValueOrigin.self, from: Data(old.utf8))
        #expect(!decoded.locked && decoded.allowed == nil && decoded.level == .global)
        let forced = ValueOrigin(level: .policy, mark: mark, keyMark: nil)
            .with(allowed: .patterns(["*.a"]))
        let round = try JSONDecoder().decode(
            ValueOrigin.self, from: try JSONEncoder().encode(forced))
        #expect(round == forced && round.locked)
    }
}
