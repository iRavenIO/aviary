import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The vectors of an agent's own files that are made from a run's settings: the managed settings, the guide, the
/// subagents and the skill. `go/agentdef` makes the same files for a run on a cluster and reads
/// `tests/fixtures/agent-files/claude-code.json`.
@Suite struct AgentFilesVectorTests {
    static let file = AgentStartGolden.root.appendingPathComponent(
        "tests/fixtures/agent-files/claude-code.json")
    static let scratch = AgentStartGolden.root.appendingPathComponent(
        ".build/agent-files/claude-code.json")

    private struct Case {
        var name: String
        var hookSet = false
        var allow: [String]?
        var pins = ManagedRunSettings.PolicyPins.none
        var network = AgentGuide.Network.allowList
        var skip = false
        var fold = "off"
        var subagents = false
    }

    private static let cases = [
        Case(name: "nothing is set"),
        Case(name: "a hook set", hookSet: true),
        Case(name: "no server", allow: []),
        Case(name: "two servers", allow: ["tracker", "a/b \"c\" <é>"]),
        Case(name: "no bypass", pins: .init(disableBypass: true)),
        Case(
            name: "a model of the policy",
            pins: .init(model: "opus", availableModels: ["opus", "sonnet"]), skip: true),
        Case(name: "subagents", network: .blocked, subagents: true),
        Case(name: "fold by rules", fold: "rules"),
        Case(
            name: "all of it", hookSet: true, allow: ["tracker"],
            pins: .init(disableBypass: true, model: "opus", availableModels: ["opus"]),
            fold: "model", subagents: true),
    ]

    private static func made(_ one: Case) throws -> [String: Any] {
        let launch = try AgentStartGolden.catalog.launch(agentId: "claude-code")
        let sets = AgentStartGolden.root.appendingPathComponent(
            "apps/Aviary/Resources/hook-sets/claude-code/aviary-context.json")
        let hooks = try Data(contentsOf: sets)
        let managed = launch.managedSettingsWithReport(
            hookSet: one.hookSet ? "aviary-context" : nil, allow: one.allow, pins: one.pins,
            loadHookSet: { (_: String) throws(AviaryError) -> Data in hooks })
        let settings = try #require(managed.file)
        var facts = AgentGuide.Facts(
            network: one.network, workspaceIsCopy: true, projectPath: "/workspace",
            skipPermissions: one.skip, savesOutput: one.hookSet, hasReadGate: one.hookSet,
            foldMode: one.fold)
        facts.hasSubagents = one.subagents
        var files = [settings]
        files.append(
            RunSystemFile(
                path: try #require(launch.guidePath), mode: "0644",
                data: Array(AgentGuide.text(facts).utf8)))
        if one.subagents { files += SubagentFiles.systemFiles(facts, places: launch.files) }
        var input: [String: Any] = [
            "hookSet": one.hookSet, "network": one.network == .blocked ? "blocked" : "allowlist",
            "skipPermissions": one.skip, "fold": one.fold, "subagents": one.subagents,
            "disableBypass": one.pins.disableBypass,
        ]
        input["allow"] = one.allow
        input["model"] = one.pins.model
        input["availableModels"] = one.pins.availableModels
        return [
            "name": one.name, "input": input,
            "files": files.map {
                [
                    "path": $0.path, "mode": $0.mode,
                    "text": String(decoding: $0.data, as: UTF8.self),
                ]
            },
        ]
    }

    @Test func theCodeStillWritesTheVectors() throws {
        var data = try JSONSerialization.data(
            withJSONObject: try Self.cases.map(Self.made),
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0A)
        try FileManager.default.createDirectory(
            at: Self.scratch.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: Self.scratch)
        if ProcessInfo.processInfo.environment["AVIARY_WRITE_VECTORS"] == "1" {
            try data.write(to: Self.file)
        }
        #expect(try Data(contentsOf: Self.file) == data, "compare with .build/agent-files")
    }
}
