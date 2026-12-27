import AviaryKit
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The vectors of the start plan: for each case of the
/// golden set the input of `RunStartPlan.make` and what it gives. `tests/fixtures/start-plan/`
/// holds one file per agent; a string of 200 bytes or more is a file of `texts/`, named by its
/// SHA-256, and stands in the case as `@text:<name>`.
///
/// An input is `agent` (the id of the definition), `config` (`RunStartPlan.Config`) and `choices`
/// (`RunStartPlan.Choices`); the result is the payload of `configureRun` and the memory note.
enum StartPlanVectors {
    static let folder = AgentStartGolden.root.appendingPathComponent("tests/fixtures/start-plan")
    static let scratch = AgentStartGolden.root.appendingPathComponent(".build/start-plan")
    static let textRef = "@text:"
    static let longText = 200
    static let runId = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

    static func result(_ input: [String: Any]) throws -> [String: Any] {
        let agent = try #require(input["agent"] as? String)
        let decoder = JSONDecoder()
        func value<T: Decodable>(_ key: String, _ type: T.Type) throws -> T {
            try decoder.decode(
                type, from: JSONSerialization.data(withJSONObject: try #require(input[key])))
        }
        let made = RunStartPlan.make(
            definition: try AgentStartGolden.catalog.launch(agentId: agent),
            config: try value("config", RunStartPlan.Config.self),
            choices: try value("choices", RunStartPlan.Choices.self))
        let payload = try HostControlMessage.configureRun(made.configure).payload()
        var out: [String: Any] = [
            "configureRun": try JSONSerialization.jsonObject(with: Data(payload))
        ]
        out["memoryNote"] = made.memoryNote
        return out
    }

    /// What differs from one run to the next, replaced by fixed values.
    static func normalized(_ plan: RunStartPlan) throws -> [String: Any] {
        let encoder = JSONEncoder()
        func object<T: Encodable>(_ value: T) throws -> Any {
            try JSONSerialization.jsonObject(with: encoder.encode(value))
        }
        let run = plan.choices.runId
        let project = plan.choices.projectPath
        func clean(_ value: Any) -> Any {
            if let text = value as? String {
                return text.replacingOccurrences(of: run, with: runId)
                    .replacingOccurrences(of: project, with: "/Users/someone/project")
                    .replacing(#/(avx_ph_[a-z0-9-]+_)[0-9A-Za-z]+/#) { $0.output.1 + "RANDOM" }
                    .replacing(#/"last_refresh":"[^"]*"/#) { _ in #""last_refresh":"NOW""# }
            }
            if let list = value as? [Any] { return list.map(clean) }
            if let map = value as? [String: Any] { return map.mapValues(clean) }
            return value
        }
        var choices = plan.choices
        // The workspace volume's own path lies below the test's folder.
        choices.workingFolder = choices.workingFolder.replacingOccurrences(
            of: project, with: "/Users/someone/project")
        // A run's certificate authority is made for that run.
        if !choices.caCertificate.isEmpty {
            choices.caCertificate =
                "-----BEGIN CERTIFICATE-----\nRUN\n-----END CERTIFICATE-----\n"
        }
        return [
            "agent": "", "config": clean(try object(plan.config)),
            "choices": clean(try object(choices)),
        ]
    }

    static func packed(_ value: Any, into texts: inout [String: Data]) -> Any {
        if let text = value as? String, text.utf8.count >= longText {
            let data = Data(text.utf8)
            let name = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }
                .joined()
            texts["texts/\(name).txt"] = data
            return textRef + name
        }
        if let list = value as? [Any] { return list.map { packed($0, into: &texts) } }
        if let map = value as? [String: Any] {
            return map.mapValues { packed($0, into: &texts) }
        }
        return value
    }

    static func unpacked(_ value: Any) throws -> Any {
        if let text = value as? String, text.hasPrefix(textRef) {
            let name = String(text.dropFirst(textRef.count))
            return try String(
                contentsOf: folder.appendingPathComponent("texts/\(name).txt"), encoding: .utf8)
        }
        if let list = value as? [Any] { return try list.map(unpacked) }
        if let map = value as? [String: Any] { return try map.mapValues(unpacked) }
        return value
    }

    static func written(_ value: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            + Data("\n".utf8)
    }

    /// Every file of the vectors by its path, from the golden set's own starts.
    static func generate() async throws -> [String: Data] {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-start-plan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let home = try RunHostFileTests.Home()
        var files: [String: Data] = [:]
        for agent in ["claude-code", "codex"] {
            var cases: [[String: Any]] = []
            for setup in AgentStartGolden.setups(agent) {
                let seen = Mutex<(RunStartPlan, ConfigureRun)?>(nil)
                _ = try await AgentStartGolden.start(setup, home: home, scratch: temporary) {
                    plan, sent in seen.withLock { $0 = (plan, sent) }
                }
                // A start that is refused configures no guest.
                guard let (plan, sent) = seen.withLock({ $0 }) else { continue }
                // The vector's function is the one the run used.
                #expect(
                    RunStartPlan.make(
                        definition: plan.launch, config: plan.config, choices: plan.choices
                    ).configure == sent, "\(agent) \(setup.name)")
                var input = try normalized(plan)
                input["agent"] = agent
                let made = try result(input)
                cases.append(
                    [
                        "name": setup.name, "input": packed(input, into: &files),
                        "result": packed(made, into: &files),
                    ])
            }
            files[agent + ".json"] = try written(["cases": cases])
        }
        return files
    }
}

@Suite struct RunStartPlanVectorTests {
    /// What another language does with the vectors: each input gives the stored result.
    @Test func eachInputGivesItsResult() throws {
        var count = 0
        for agent in ["claude-code", "codex"] {
            let data = try Data(
                contentsOf: StartPlanVectors.folder.appendingPathComponent(agent + ".json"))
            let file = try #require(
                try JSONSerialization.jsonObject(with: data) as? [String: Any])
            for entry in try #require(file["cases"] as? [[String: Any]]) {
                let stored = try #require(entry["input"])
                let wanted = try #require(entry["result"])
                let input = try #require(
                    try StartPlanVectors.unpacked(stored) as? [String: Any])
                let expected = try StartPlanVectors.unpacked(wanted)
                let made = try StartPlanVectors.result(input)
                #expect(
                    try StartPlanVectors.written(made) == StartPlanVectors.written(expected),
                    "\(agent) \(entry["name"] ?? "")")
                count += 1
            }
        }
        #expect(count > 100)
    }

    @Test func theCodeStillWritesTheVectors() async throws {
        let manager = FileManager.default
        let made = try await StartPlanVectors.generate()
        let folder = StartPlanVectors.folder
        let there =
            (try? manager.subpathsOfDirectory(atPath: folder.path))?
            .filter { $0.hasSuffix(".json") || $0.hasSuffix(".txt") } ?? []
        let target = AgentStartGoldenTests.writes ? folder : StartPlanVectors.scratch
        if !AgentStartGoldenTests.writes { try? manager.removeItem(at: target) }
        var different: [String] = []
        for (path, data) in made.sorted(by: { $0.key < $1.key }) {
            guard (try? Data(contentsOf: folder.appendingPathComponent(path))) != data else {
                continue
            }
            different.append(path)
            let place = target.appendingPathComponent(path)
            try manager.createDirectory(
                at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: place)
        }
        let gone = there.filter { made[$0] == nil }
        if AgentStartGoldenTests.writes {
            for path in gone { try manager.removeItem(at: folder.appendingPathComponent(path)) }
            return
        }
        #expect(
            different.isEmpty && gone.isEmpty,
            "not what the code writes: \(different + gone); see \(target.path)")
    }

    /// Security: no secret and no folder of this Mac is in a vector.
    @Test func theVectorsHoldNoSecret() throws {
        let folder = StartPlanVectors.folder
        let paths = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        #expect(paths.count > 3)
        for path in paths where path.hasSuffix(".json") || path.hasSuffix(".txt") {
            let text = try String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8)
            for secret in [
                "a-secret-no-vm-may-see", RunHostFileTests.refresh, RunHostFileTests.jwt(),
                NSHomeDirectory(), NSTemporaryDirectory(),
            ] { #expect(!text.contains(secret), "\(path)") }
        }
    }
}
