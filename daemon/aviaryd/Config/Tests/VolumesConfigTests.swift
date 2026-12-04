import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Amendments C37 and C38 (wave 12, rulings L3 and L5): the key `run.filesystem.volumes`
/// (levels P and R, the Run level's list replacing the Project's) and level R for
/// `run.agent.model` and `run.agent.effort`.
@Suite struct VolumesConfigTests {
    typealias L = LoaderTests

    // MARK: Helpers

    /// A Project file for the web-app folder of `LoaderTests` with `run` as its run block.
    static func projectText(run: String) -> String {
        """
        schema: 1
        kind: Project
        project:
          id: web-app-91c2e0
          name: web-app
          path: /Users/test/Projects/web-app
        run:
        \(run)
        """
    }

    /// The snapshot with the valid Global file and a web-app Project file of `run`.
    static func snapshot(projectRun: String) throws -> ConfigSnapshot {
        L.load([
            L.globalPath: try L.fixture("valid/config.yaml"),
            L.webAppPath: projectText(run: projectRun),
        ])
    }

    static func runLevel(_ json: String) throws -> ConfigNode {
        try NodeBuilder.json(json, file: "/test/run.flags")
    }

    static let volumesPath = KeyPath(keys: "run", "filesystem", "volumes")

    /// The schema findings at `run.filesystem.volumes...` of a Project file with `volumes`.
    static func schemaProblems(_ volumes: [String]) throws -> [String] {
        let object: [String: Any] = [
            "schema": 1, "kind": "Project",
            "project": ["id": "web-app", "name": "web-app", "path": "Projects/web-app"],
            "run": ["filesystem": ["volumes": volumes]],
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        let document = try SchemaPassTests.json(String(decoding: data, as: UTF8.self))
        return SchemaPass.check(document)
            .filter { $0.keyPath.hasPrefix("run.filesystem.volumes") }.map(\.problem)
    }

    /// The meaning findings of a list `volumes` at the Run level, through the whole validation.
    static func wholeProblems(_ volumes: [String]) throws -> [Diagnostic] {
        let data = try JSONSerialization.data(
            withJSONObject: ["run": ["filesystem": ["volumes": volumes]]])
        return RunConfigResolver.validateWhole(
            try NodeBuilder.json(String(decoding: data, as: UTF8.self)))
    }

    // MARK: Default, Project, Run

    @Test func theDefaultIsTheEmptyList() throws {
        let snapshot = L.load(try L.validFiles())
        let config = try L.resolve(snapshot).config
        let node = try #require(config.value(at: Self.volumesPath))
        #expect(node.sequence?.isEmpty == true)
        #expect(config.run.filesystem?.volumes == [])
        #expect(config.origins["run.filesystem.volumes"]?.level == .default)
    }

    @Test func aProjectValueIsUsed() throws {
        let snapshot = try Self.snapshot(
            projectRun: "  filesystem:\n    volumes:\n      - /Users/test/shared\n      - /opt/data"
        )
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        let config = try L.resolve(snapshot).config
        #expect(config.run.filesystem?.volumes == ["/Users/test/shared", "/opt/data"])
        #expect(config.origins["run.filesystem.volumes"]?.level == .project)
    }

    @Test func theRunLevelReplacesTheProjectList() throws {
        let snapshot = try Self.snapshot(
            projectRun: "  filesystem:\n    volumes:\n      - /Users/test/shared\n      - /opt/data"
        )
        let run = try Self.runLevel(#"{"run": {"filesystem": {"volumes": ["/srv/other"]}}}"#)
        let config = try L.resolve(snapshot, run: run).config
        #expect(config.run.filesystem?.volumes == ["/srv/other"])
        #expect(config.origins["run.filesystem.volumes"]?.level == .run)
    }

    @Test func anEmptyRunListClearsTheProjectList() throws {
        let snapshot = try Self.snapshot(
            projectRun: "  filesystem:\n    volumes:\n      - /Users/test/shared")
        let run = try Self.runLevel(#"{"run": {"filesystem": {"volumes": []}}}"#)
        let config = try L.resolve(snapshot, run: run).config
        #expect(config.run.filesystem?.volumes == [])
    }

    // MARK: Schema refusals

    @Test func validPathsPassTheSchema() throws {
        for value in ["/a", "/Users/test/shared", "/opt/my data/x.y", "/a/.hidden", "/a/b..c/"] {
            #expect(try Self.schemaProblems([value]).isEmpty, "\(value)")
        }
    }

    /// Security negative test: each refused input is its own case.
    @Test(arguments: [
        "",  // empty
        "relative/path",  // not absolute
        "~/shared",  // not absolute
        "/",  // the root itself
        "/a/../etc",  // a .. segment
        "/a/..",  // a .. segment at the end
        "/a/./b",  // a . segment
        "/.",  // a . segment
        "/a//b",  // an empty segment
        "/a\nb",  // a control character
        "/a\u{0}b",  // a control character
        "/a\u{7F}b",  // a control character
    ])
    func badPathsAreRefusedByTheSchema(_ value: String) throws {
        let found = try Self.schemaProblems([value])
        #expect(
            found.contains { $0.contains("does not match the pattern") },
            "\(value.debugDescription): \(found)")
    }

    @Test func aNonStringEntryIsRefused() throws {
        let document = try SchemaPassTests.json(
            #"{"schema": 1, "kind": "Project", "project": {"id": "w", "name": "w", "#
                + #""path": "Projects/w"}, "run": {"filesystem": {"volumes": [3]}}}"#)
        #expect(
            SchemaPass.check(document).contains { $0.keyPath == "run.filesystem.volumes[0]" })
    }

    // MARK: Meaning refusals

    @Test func aPathLongerThan1024BytesIsRefused() throws {
        let ok = "/" + String(repeating: "a", count: 1023)
        #expect(try Self.wholeProblems([ok]).isEmpty)
        let long = "/" + String(repeating: "a", count: 1024)
        let found = try Self.wholeProblems([long])
        #expect(found.map(\.keyPath) == ["run.filesystem.volumes[0]"])
        #expect(found.first?.problem.contains("1025 bytes") == true)
        // Bytes, not characters: 512 two-byte letters and the slash are 1025 bytes.
        let wide = "/" + String(repeating: "\u{00E9}", count: 512)
        #expect(try Self.wholeProblems([wide]).count == 1)
    }

    @Test func moreThanEightEntriesAreRefused() throws {
        let eight = (1...8).map { "/v\($0)" }
        #expect(try Self.wholeProblems(eight).isEmpty)
        let found = try Self.wholeProblems(eight + ["/v9"])
        #expect(found.map(\.keyPath) == ["run.filesystem.volumes"])
        #expect(found.first?.problem.contains("at most 8") == true)
    }

    @Test func aDuplicateIsRefused() throws {
        let found = try Self.wholeProblems(["/a/b", "/a/b"])
        #expect(found.map(\.keyPath) == ["run.filesystem.volumes[1]"])
        #expect(found.first?.problem.contains("listed twice") == true)
    }

    @Test func aDuplicateWithATrailingSlashIsRefused() throws {
        let found = try Self.wholeProblems(["/a/b", "/a/b/"])
        #expect(found.map(\.keyPath) == ["run.filesystem.volumes[1]"])
    }

    @Test func aFolderUnderAnotherIsRefused() throws {
        let found = try Self.wholeProblems(["/a/b", "/a/b/c"])
        #expect(found.map(\.keyPath) == ["run.filesystem.volumes[1]"])
        #expect(found.first?.problem.contains("lies inside") == true)
    }

    @Test func aFolderHoldingAnEarlierOneIsRefused() throws {
        let found = try Self.wholeProblems(["/a/b/c", "/a"])
        #expect(found.map(\.keyPath) == ["run.filesystem.volumes[1]"])
        #expect(found.first?.problem.contains(#""/a/b/c" lies inside "/a""#) == true)
    }

    @Test func aSharedStringPrefixIsNotAnOverlap() throws {
        #expect(try Self.wholeProblems(["/a/b", "/a/bc", "/a/b-c"]).isEmpty)
    }

    @Test func theRunLevelListIsCheckedAtResolution() throws {
        let snapshot = L.load(try L.validFiles())
        let run = try Self.runLevel(#"{"run": {"filesystem": {"volumes": ["/a", "/a/b"]}}}"#)
        let error = try #require(L.refusal(snapshot, run: run))
        #expect(error.diagnostics.map(\.keyPath) == ["run.filesystem.volumes[1]"])
    }

    @Test func theRunLevelSchemaIsCheckedAtResolution() throws {
        let snapshot = L.load(try L.validFiles())
        let run = try Self.runLevel(#"{"run": {"filesystem": {"volumes": ["/a/../b"]}}}"#)
        let error = try #require(L.refusal(snapshot, run: run))
        #expect(error.diagnostics.map(\.keyPath) == ["run.filesystem.volumes[0]"])
    }

    @Test func aProjectFileWithOverlappingFoldersIsInvalid() throws {
        let snapshot = try Self.snapshot(
            projectRun: "  filesystem:\n    volumes:\n      - /opt/data\n      - /opt/data/x")
        let project = try #require(snapshot.projects.first)
        #expect(project.isInvalid)
        #expect(project.diagnostics.map(\.keyPath) == ["run.filesystem.volumes[1]"])
    }

    // MARK: Levels

    @Test func theGlobalLevelIsRefused() throws {
        let document = try SchemaPassTests.json(
            #"{"schema": 1, "kind": "Global", "run": {"filesystem": {"volumes": ["/a"]}}}"#)
        let found = SchemaPass.check(document).filter {
            $0.keyPath == "run.filesystem.volumes"
        }
        #expect(found.map(\.problem).first?.contains("cannot be set in") == true)
    }

    @Test func theAgentLevelIsRefused() throws {
        let document = try SchemaPassTests.json(
            #"{"schema": 1, "kind": "Agent", "id": "codex", "#
                + #""run": {"filesystem": {"volumes": ["/a"]}}}"#)
        let found = SchemaPass.check(document).filter {
            $0.keyPath == "run.filesystem.volumes"
        }
        #expect(found.map(\.problem).first?.contains("cannot be set in") == true)
    }

    @Test func theKeyTableNamesLevelsPAndR() {
        let info = ConfigKeyTable.global.first { $0.path == "run.filesystem.volumes" }
        #expect(info?.levels == [.project, .run])
        for key in ["model", "effort"] {
            let agent = ConfigKeyTable.global.first { $0.path == "run.agent.\(key)" }
            #expect(agent?.levels == [.agent, .project, .run])
        }
    }

    // MARK: Model and effort at level R

    @Test func modelAndEffortAtTheRunLevelWinOverProject() throws {
        let snapshot = try Self.snapshot(
            projectRun: "  agent:\n    model: sonnet\n    effort: low")
        #expect(snapshot.isValid, "\(snapshot.diagnostics)")
        let projectOnly = try L.resolve(snapshot).config
        #expect(projectOnly.run.agent?.model == "sonnet")
        #expect(projectOnly.run.agent?.effort == "low")
        let run = try Self.runLevel(#"{"run": {"agent": {"model": "opus", "effort": "high"}}}"#)
        let config = try L.resolve(snapshot, run: run).config
        #expect(config.run.agent?.model == "opus")
        #expect(config.run.agent?.effort == "high")
        #expect(config.origins["run.agent.model"]?.level == .run)
        #expect(config.origins["run.agent.effort"]?.level == .run)
    }

    @Test func modelAndEffortAtTheRunLevelWinOverAgent() throws {
        let fold = PrecedenceFold.fold([
            PrecedenceFoldTests.defaults,
            try PrecedenceFoldTests.level(
                .agent, #"{"run": {"agent": {"model": "a-model", "effort": "low"}}}"#),
            try PrecedenceFoldTests.level(
                .project, #"{"run": {"agent": {"model": "p-model", "effort": "medium"}}}"#),
            try PrecedenceFoldTests.level(
                .run, #"{"run": {"agent": {"model": "r-model", "effort": "high"}}}"#),
        ])
        #expect(fold.refused.isEmpty, "\(fold.refused)")
        #expect(PrecedenceFoldTests.string(fold, "run.agent.model") == "r-model")
        #expect(PrecedenceFoldTests.string(fold, "run.agent.effort") == "high")
        #expect(fold.origins["run.agent.model"]?.level == .run)
    }

    @Test func aBadModelAtTheRunLevelIsStillRefused() throws {
        let snapshot = L.load(try L.validFiles())
        let run = try Self.runLevel(#"{"run": {"agent": {"model": "--model=x"}}}"#)
        let error = try #require(L.refusal(snapshot, run: run))
        #expect(error.diagnostics.map(\.keyPath) == ["run.agent.model"])
    }

    @Test func volumesFoldAsAReplacedListNotAUnion() throws {
        #expect(!PrecedenceFold.unionLists.contains(Self.volumesPath))
        let fold = PrecedenceFold.fold([
            PrecedenceFoldTests.defaults,
            try PrecedenceFoldTests.level(
                .project, #"{"run": {"filesystem": {"volumes": ["/p1", "/p2"]}}}"#),
            try PrecedenceFoldTests.level(
                .run, #"{"run": {"filesystem": {"volumes": ["/r1"]}}}"#),
        ])
        #expect(PrecedenceFoldTests.strings(fold, "run.filesystem.volumes") == ["/r1"])
    }
}
