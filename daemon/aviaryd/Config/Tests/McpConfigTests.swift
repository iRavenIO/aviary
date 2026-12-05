import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Context plan stage 2, task CTX2-CFG: the key `run.agent.mcp.allow` (amendment C46).
/// Fixtures live in `tests/fixtures/config/mcp-allow/`: `accepted/` files pass the schema and
/// the meaning pass, each `refused/` file gives at least one finding under the key.
@Suite struct McpConfigTests {
    typealias L = LoaderTests
    typealias F = PrecedenceFoldTests
    typealias V = VolumesConfigTests

    static let key = "run.agent.mcp.allow"

    static let folder = SchemaFileTests.repositoryRoot.appending(
        path: "tests/fixtures/config/mcp-allow")

    static func fixtureNames(_ subfolder: String) -> [String] {
        let url = folder.appending(path: subfolder)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    /// The schema findings, then (when the schema is clean) the meaning findings of a fixture,
    /// kept to the findings under the key.
    static func findings(_ subfolder: String, _ name: String) throws -> [Diagnostic] {
        let text = try String(
            contentsOf: folder.appending(path: "\(subfolder)/\(name).json"), encoding: .utf8)
        let document = try SchemaPassTests.json(text)
        let schema = SchemaPass.check(document).filter { $0.keyPath.hasPrefix(key) }
        if !schema.isEmpty { return schema }
        return MeaningPass.check(document, context: MeaningPassTests.context())
            .filter { $0.keyPath.hasPrefix(key) }
    }

    // MARK: Fixtures

    @Test func theFixturesAreThere() {
        #expect(Self.fixtureNames("accepted").count == 3)
        #expect(
            Self.fixtureNames("refused") == [
                "agent-level", "bad-character", "empty-name", "global-level", "non-ascii",
                "not-a-list", "sixty-five-bytes", "space", "thirty-three-names",
            ])
    }

    @Test(arguments: fixtureNames("accepted"))
    func anAcceptedFixturePasses(_ name: String) throws {
        let found = try Self.findings("accepted", name)
        #expect(found.isEmpty, "\(name): \(found)")
    }

    @Test(arguments: fixtureNames("refused"))
    func aRefusedFixtureIsRefused(_ name: String) throws {
        #expect(try !Self.findings("refused", name).isEmpty, "\(name)")
    }

    @Test func theLevelFixturesAreRefusedForTheirLevel() throws {
        for name in ["global-level", "agent-level"] {
            let found = try Self.findings("refused", name)
            #expect(found.first?.problem.contains("cannot be set in") == true, "\(name)")
        }
    }

    // MARK: The name rule

    @Test(arguments: [
        "a", "github", "my_server", "Server-2", "_", "-", String(repeating: "z", count: 64),
    ])
    func aValidNameIsAccepted(_ name: String) {
        #expect(McpChecks.isValidName(name))
        #expect(McpChecks.nameProblem(name) == nil)
    }

    @Test(arguments: [
        "", " ", "git.hub", "my server", "caf\u{00E9}", "a/b", "a\u{0000}", "\u{FF41}",
        String(repeating: "z", count: 65),
    ])
    func aBadNameIsRefused(_ name: String) {
        #expect(!McpChecks.isValidName(name))
        #expect(McpChecks.nameProblem(name) != nil)
    }

    @Test func theListLimitIsThirtyTwo() {
        let names = (0..<32).map { "s\($0)" }
        #expect(McpChecks.listProblem(names) == nil)
        #expect(McpChecks.listProblem([]) == nil)
        let found = McpChecks.listProblem(names + ["s32"])
        #expect(found?.problem.contains("at most 32") == true)
    }

    @Test func thirtyThreeNamesAreRefusedInTheWhole() throws {
        let names = (0..<33).map { "s\($0)" }
        let found = try FirewallPortsConfigTests.whole(["agent": ["mcp": ["allow": names]]])
        #expect(found.map(\.keyPath) == [Self.key])
    }

    // MARK: Levels and fold

    @Test func theKeyTableNamesLevelsPAndR() {
        #expect(FirewallPortsConfigTests.info(Self.key)?.levels == [.project, .run])
    }

    @Test func notSetMeansNoList() throws {
        let config = try L.resolve(L.load(try L.validFiles())).config
        #expect(config.run.agent?.mcp?.allow == nil)
    }

    @Test func theRunLevelReplacesTheProjectListAndKeepsAnEmptyList() throws {
        let snapshot = try V.snapshot(
            projectRun: "  agent:\n    mcp:\n      allow:\n        - github")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        #expect(try L.resolve(snapshot).config.run.agent?.mcp?.allow == ["github"])
        let run = try V.runLevel(#"{"run": {"agent": {"mcp": {"allow": []}}}}"#)
        let config = try L.resolve(snapshot, run: run).config
        #expect(config.run.agent?.mcp?.allow == [])
        #expect(config.origins[Self.key]?.level == .run)
    }

    @Test func aBadRunLevelNameIsRefusedAtResolution() throws {
        let snapshot = L.load(try L.validFiles())
        let run = try V.runLevel(#"{"run": {"agent": {"mcp": {"allow": ["ok", "no.dot"]}}}}"#)
        let error = try #require(L.refusal(snapshot, run: run))
        #expect(error.diagnostics.map(\.keyPath) == ["\(Self.key)[1]"])
    }

    @Test func theListAtGlobalIsRefusedByTheFold() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.global, #"{"run": {"agent": {"mcp": {"allow": ["github"]}}}}"#),
        ])
        #expect(Set(fold.refused.map(\.path.description)) == [Self.key])
    }
}
