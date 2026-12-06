import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Model Auto in the configuration (amendment C69): `run.agent.model: auto` and
/// `auto.model: apply` are accepted by the schema and the version gate, and refused at start for
/// an agent whose definition lists no models.
@Suite struct AutoModelChecksTests {
    /// `run.agent.model` lives at the agent and project levels, so a project document checks it.
    private func projectSchema(model: String) throws -> [Diagnostic] {
        let json =
            #"{"schema": 1, "kind": "Project", "project": {"id": "web-app", "name": "web-app", "#
            + #""path": "Projects/web-app"}, "run": {"agent": {"model": ""# + model + #""}}}"#
        let document = try SchemaPassTests.json(json)
        return SchemaPass.check(document).filter { $0.keyPath.hasPrefix("run.agent") }
    }

    @Test func theSchemaAcceptsModelAutoAndApply() throws {
        #expect(try projectSchema(model: "auto") == [])
        let apply = #""auto": {"model": "apply"}"#
        #expect(try ContextConfigTests.globalSchema(apply, prefix: "auto") == [])
        let root = try NodeBuilder.json(#"{"schema": 1, "kind": "Global", "# + apply + "}")
        #expect(VersionGate.check(root) == [])
    }

    @Test func aProjectFileWithModelAutoAndApplyIsValid() {
        let snapshot = ContextConfigTests.snapshot(
            project: "run:\n  agent:\n    model: auto\nauto:\n  model: apply")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
    }

    /// Negative: the schema still refuses a model value that is not a model name.
    @Test func theSchemaStillRefusesABadModel() throws {
        for value in ["-auto", "au to", ""] {
            #expect(try !projectSchema(model: value).isEmpty, "\(value)")
        }
    }

    private func tree(_ json: String) throws -> ConfigNode {
        try NodeBuilder.json(json)
    }

    @Test func anAgentWithModelsTakesBoth() throws {
        let node = try tree(#"{"run": {"agent": {"model": "auto"}}, "auto": {"model": "apply"}}"#)
        #expect(AutoModelChecks.refusals(tree: node, agentModels: ["sonnet", "opus"]) == [])
    }

    /// Negative: an agent with no models (Codex today) refuses `run.agent.model: auto`.
    /// `auto.model: apply` holds for every agent, so it has no effect there and is not refused.
    @Test func anAgentWithoutModelsRefusesAuto() throws {
        let node = try tree(#"{"run": {"agent": {"model": "auto"}}, "auto": {"model": "apply"}}"#)
        let found = AutoModelChecks.refusals(tree: node, agentModels: [])
        #expect(found.map(\.keyPath) == ["run.agent.model"])
        for refusal in found { #expect(refusal.message.contains("lists no models")) }
        let modelOnly = try tree(#"{"run": {"agent": {"model": "auto"}}}"#)
        #expect(
            AutoModelChecks.refusals(tree: modelOnly, agentModels: []).map(\.keyPath)
                == ["run.agent.model"])
        let applyOnly = try tree(#"{"auto": {"model": "apply"}}"#)
        #expect(
            AutoModelChecks.refusals(tree: applyOnly, agentModels: []).map(\.keyPath)
                == [])
    }

    @Test func anAgentWithoutModelsTakesANamedModelAndSuggest() throws {
        let node = try tree(
            #"{"run": {"agent": {"model": "gpt-5"}}, "auto": {"model": "suggest"}}"#)
        #expect(AutoModelChecks.refusals(tree: node, agentModels: []) == [])
        #expect(AutoModelChecks.refusals(tree: try tree("{}"), agentModels: []) == [])
    }
}
