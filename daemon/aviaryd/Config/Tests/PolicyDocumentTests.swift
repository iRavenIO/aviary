import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Reading a Policy file and its meaning checks, and the ceiling matcher.
@Suite struct PolicyDocumentTests {
    static let file = "/test/policy.yaml"

    static func parse(_ body: String) throws -> (PolicyDocument.Parsed, ConfigNode) {
        let text = #"{"schema": 1, "kind": "Policy", "id": "acme", "version": 3, "# + body + "}"
        let root = try NodeBuilder.json(text, file: file)
        return (PolicyDocument.parse(root, file: file), root)
    }

    /// The one diagnostic of a policy, checked to sit at `line` of the policy file.
    static func only(_ parsed: PolicyDocument.Parsed) throws -> Diagnostic {
        #expect(parsed.document == nil)
        #expect(parsed.diagnostics.count == 1, "\(parsed.diagnostics.map { $0.render() })")
        let d = try #require(parsed.diagnostics.first)
        #expect(d.filePath == file)
        return d
    }

    static func keyLine(_ root: ConfigNode, _ section: String, _ key: String) -> Int? {
        root[section]?.entry(key)?.keyMark.line
    }

    @Test func fixtureOfThePlanReads() throws {
        let (parsed, _) = try Self.parse(
            #"""
            "force": {"run": {"network": {"recordBodies": true, "deny": ["*.pastebin.com"]}}},
            "defaults": {"run": {"profile": "strict"}},
            "allow": {"run.profile": ["strict", "open-network"],
                      "run.agent.model": ["opus", "sonnet"],
                      "run.vm.cpus": {"max": 8},
                      "run.network.allow": {"hosts": ["*.acme.example", "api.anthropic.com"]},
                      "run.ports": ["3000", "8080:*"]}
            """#)
        #expect(parsed.diagnostics.map { $0.render() } == [])
        let document = try #require(parsed.document)
        #expect(document.id == "acme" && document.version == 3)
        #expect(
            document.allowRule(for: PrecedenceFoldTests.path("run.vm.cpus"))?.form
                == .range(min: nil, max: 8))
        #expect(
            document.allowRule(for: PrecedenceFoldTests.path("run.network.allow"))?.form
                == .patterns(["*.acme.example", "api.anthropic.com"]))
        // A plain list on a ceiling list is its patterns.
        #expect(
            document.allowRule(for: PrecedenceFoldTests.path("run.ports"))?.form
                == .patterns(["3000", "8080:*"]))
    }

    // The lists a run offers are narrowed by `allow`; no rule or no policy leaves them.
    @Test func offeredListsAreNarrowedByAllow() throws {
        let (parsed, _) = try Self.parse(
            #""allow": {"run.agent.model": ["opus", "gpt-9"], "run.agent.effort": ["low"]}"#)
        let document = try #require(parsed.document)
        let models = ["opus", "sonnet", "haiku"]
        #expect(PolicyDocument.offeredModels(models, under: document) == ["opus"])
        #expect(PolicyDocument.offeredEfforts(["low", "high"], under: document) == ["low"])
        #expect(PolicyDocument.offeredModels(models, under: nil) == models)
        let (bare, _) = try Self.parse(#""allow": {"run.profile": ["strict"]}"#)
        #expect(PolicyDocument.offeredModels(models, under: bare.document) == models)
        #expect(bare.diagnostics.isEmpty)
        // A value no agent offers is valid, with a warning.
        #expect(parsed.diagnostics.isEmpty)
        let warnings = document.offerWarnings(models: models, levels: ["low", "high"])
        #expect(warnings.count == 1 && warnings[0].severity == .warning)
        #expect(warnings[0].problem.contains("gpt-9"))
        #expect(bare.document?.offerWarnings(models: models, levels: []).isEmpty == true)
    }

    @Test func keyBothForcedAndAllowedIsRefused() throws {
        let (parsed, root) = try Self.parse(
            #""force": {"run": {"profile": "strict"}}, "allow": {"run.profile": ["strict"]}"#)
        let d = try Self.only(parsed)
        #expect(d.problem.contains("both forced and allowed"))
        #expect(d.line == Self.keyLine(root, "allow", "run.profile"))
    }

    @Test func defaultNotAllowedIsRefused() throws {
        let (parsed, root) = try Self.parse(
            #""defaults": {"run": {"vm": {"cpus": 16}}}, "allow": {"run.vm.cpus": {"max": 8}}"#)
        let d = try Self.only(parsed)
        #expect(d.problem.contains("not allowed"))
        #expect(
            d.line == root.node(at: PrecedenceFoldTests.path("defaults.run.vm.cpus"))?.mark.line)
    }

    @Test func keyWithoutClassIsRefused() throws {
        let (allowed, allowRoot) = try Self.parse(#""allow": {"vm.warm": [true]}"#)
        let a = try Self.only(allowed)
        #expect(a.line == Self.keyLine(allowRoot, "allow", "vm.warm"))
        let (forced, forceRoot) = try Self.parse(#""force": {"vm": {"warm": true}}"#)
        let f = try Self.only(forced)
        #expect(f.keyPath == "force.vm.warm")
        #expect(
            f.line
                == forceRoot.locate(PrecedenceFoldTests.path("force.vm.warm"))?.keyMark?.line)
    }

    @Test func preferenceKeyIsRefused() throws {
        let (forced, _) = try Self.parse(#""defaults": {"advanced": {"logLevel": "debug"}}"#)
        #expect(try Self.only(forced).problem.contains("own setting"))
        let (allowed, root) = try Self.parse(#""allow": {"advanced.logLevel": ["info"]}"#)
        let d = try Self.only(allowed)
        #expect(d.problem.contains("own setting"))
        #expect(d.line == Self.keyLine(root, "allow", "advanced.logLevel"))
    }

    @Test func rangeOnNonNumberIsRefused() throws {
        let (parsed, root) = try Self.parse(#""allow": {"run.profile": {"max": 3}}"#)
        let d = try Self.only(parsed)
        #expect(d.problem.contains("no range"))
        #expect(d.line == Self.keyLine(root, "allow", "run.profile"))
        let (list, _) = try Self.parse(#""allow": {"run.ports": {"min": 1}}"#)
        #expect(try Self.only(list).problem.contains("no range"))
    }

    @Test func patternsOnNonCeilingKeyAreRefused() throws {
        let (parsed, root) = try Self.parse(#""allow": {"run.profile": {"hosts": ["*.a"]}}"#)
        let d = try Self.only(parsed)
        #expect(d.problem.contains("not a ceiling list"))
        #expect(d.line == Self.keyLine(root, "allow", "run.profile"))
        // A set on a list of rule add is no form either.
        let (add, _) = try Self.parse(#""allow": {"run.network.deny": ["a.example"]}"#)
        #expect(try Self.only(add).problem.contains("no set of values"))
    }

    @Test func badHeaderIsRefused() throws {
        let root = try NodeBuilder.json(#"{"schema": 1, "kind": "Policy", "version": 0}"#)
        let parsed = PolicyDocument.parse(root, file: Self.file)
        #expect(parsed.document == nil)
        #expect(parsed.diagnostics.count == 2)
    }

    // MARK: Patterns

    @Test func patternMatcher() {
        let m = { (s: String, p: String) in PolicyPatterns.matches(s, pattern: p) }
        #expect(m("anything", "*"))
        #expect(!m("", "*"))
        #expect(m("git.acme.example", "*.acme.example"))
        #expect(m("a.b.acme.example", "*.acme.example"))
        #expect(!m("acme.example", "*.acme.example"))
        #expect(!m("evilacme.example", "*.acme.example"))
        #expect(!m(".acme.example", "*.acme.example"))
        #expect(!m("a..acme.example", "*.acme.example"))
        #expect(!m("acme.example.evil.com", "*.acme.example"))
        #expect(m("api.anthropic.com", "api.anthropic.com"))
        // Without `hosts` the match is case-sensitive (paths, names, ports).
        #expect(!m("API.anthropic.com", "api.anthropic.com"))
        #expect(!m("x.api.anthropic.com", "api.anthropic.com"))
        #expect(m("/Users/me/shared/a", "/Users/me/shared/"))
        #expect(m("/Users/me/shared/a/b", "/Users/me/shared/"))
        #expect(!m("/Users/me/shared/", "/Users/me/shared/"))
        #expect(!m("/Users/me/sharedx", "/Users/me/shared/"))
        #expect(!m("/Users/me/shared/../etc", "/Users/me/shared/"))
        #expect(!m("/Users/me/shared/./a", "/Users/me/shared/"))
        #expect(!m("/Users/me/shared//a", "/Users/me/shared/"))
        #expect(!m("/Users/me/shared/a/..", "/Users/me/shared/"))
        // A form the matcher does not know is exact text, so it lets nothing else through.
        #expect(!m("8080:80", "8080:*"))
        #expect(m("8080:*", "8080:*"))
    }

    @Test func hostPatternsIgnoreCaseAndPathsDoNot() {
        let host = { (s: String, p: String) in PolicyPatterns.matches(s, pattern: p, hosts: true) }
        #expect(host("API.Anthropic.COM", "api.anthropic.com"))
        #expect(host("Git.ACME.example", "*.acme.example"))
        #expect(host("git.acme.example", "*.ACME.Example"))
        #expect(!host("ACME.example", "*.acme.example"))
        #expect(!host("evil.example", "*.ACME.example"))
        let rule = { (key: String, patterns: [String]) in
            PolicyAllowRule(
                key: key, keys: key.split(separator: ".").map(String.init),
                form: .patterns(patterns), mark: NodeBuilder.mark(1, 1))
        }
        let allow = rule("run.network.allow", ["*.acme.example"])
        #expect(allow.holdsHosts)
        let upper = ConfigNode(
            .mapping([
                ConfigNode.Entry(
                    key: "host", keyMark: NodeBuilder.mark(1, 1),
                    value: NodeBuilder.string("GIT.Acme.Example"))
            ]), mark: NodeBuilder.mark(1, 1))
        #expect(allow.allowsEntry(upper))
        #expect(
            rule("run.network.tlsPassthrough", ["x.acme.example"]).allowsEntry(
                NodeBuilder.string("X.ACME.EXAMPLE")))
        #expect(rule("mcp.servers.github.hosts", ["api.github.com"]).holdsHosts)
        // Paths and names stay case-sensitive.
        let volumes = rule("run.filesystem.volumes", ["/Users/me/shared/"])
        #expect(!volumes.holdsHosts)
        #expect(!volumes.allowsEntry(NodeBuilder.string("/Users/ME/shared/a")))
        #expect(volumes.allowsEntry(NodeBuilder.string("/Users/me/shared/a")))
        #expect(!rule("run.agent.mcp.allow", ["github"]).allowsEntry(NodeBuilder.string("GitHub")))
    }
}
