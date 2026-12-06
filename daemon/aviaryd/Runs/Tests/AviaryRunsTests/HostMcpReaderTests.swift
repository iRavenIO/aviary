import AviaryCredentials
import AviaryGateway
import AviaryKit
import Foundation
import XCTest

@testable import AviaryRuns

/// Amendment C71, tasks J2 and J3: the Mac's MCP files, read from fixtures only.
final class HostMcpReaderTests: XCTestCase {
    static let secrets = [
        "FIXTURE_ENV_SECRET_1", "FIXTURE_HEADER_SECRET_2", "FIXTURE_OTHER_SECRET_3",
        "FIXTURE_CODEX_ENV_4", "FIXTURE_CODEX_HEADER_5", "FIXTURE_URL_SECRET_6",
    ]
    /// Only a copied stdio server's environment may enter the VM.
    static let headerSecrets = ["FIXTURE_HEADER_SECRET_2", "FIXTURE_CODEX_HEADER_5"]

    static func fixture(_ name: String) -> String {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("tests/fixtures/mcp/\(name)").path
    }

    var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("host-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func read() -> HostMcpRead {
        HostMcpReader.read(
            claudeUserFile: Self.fixture("claude-user.json"),
            codexFile: Self.fixture("codex-config.toml"))
    }

    func assertNoSecret(
        _ text: String, _ what: String, file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for secret in Self.secrets where text.contains(secret) {
            XCTFail("\(what) holds a secret value", file: file, line: line)
        }
    }

    func testReadsTheEntriesOfBothFiles() {
        let read = read()
        let names = read.entries.map { "\($0.source.rawValue)/\($0.name)" }
        XCTAssertEqual(
            Set(names),
            [
                "claude-user/github", "claude-user/remote", "claude-user/local",
                "claude-user/local6", "claude-user/lowport", "claude-user/farhost",
                "claude-user/notype", "codex-user/docs", "codex-user/tracker",
            ])
        let github = read.entries.first { $0.name == "github" }!
        XCTAssertEqual(github.transport, .stdio)
        XCTAssertEqual(github.commandName, "github-mcp")
        XCTAssertEqual(github.envKeys, ["GITHUB_TOKEN"])
        XCTAssertTrue(github.hasSecret)
        XCTAssertEqual(read.entries.first { $0.name == "notype" }?.transport, .stdio)
        let local6 = read.entries.first { $0.name == "local6" }!
        XCTAssertEqual(local6.host, "::1")
        XCTAssertTrue(local6.isLoopback)
        let tracker = read.entries.first { $0.name == "tracker" }!
        XCTAssertEqual(tracker.host, "tracker.example.com")
        XCTAssertEqual(tracker.headerKeys, ["X-Api-Key"])
        // A header inside a multi-line string is not a table.
        XCTAssertFalse(names.contains("codex-user/fake"))
        // Only the top-level mcpServers count.
        XCTAssertFalse(names.contains("claude-user/inner"))
    }

    func testRefusalsHaveReasonsAndNeverAValue() {
        let read = read()
        let reasons = read.skipped.map { "\($0.name ?? "-"): \($0.reason)" }
        // ftp and a URL with a user part are refused with a reason.
        XCTAssertTrue(read.skipped.contains { $0.name == "ftp" })
        XCTAssertTrue(read.skipped.contains { $0.name == "userinfo" })
        // A name with a path separator or `..` is refused and not named.
        XCTAssertTrue(read.skipped.contains { $0.name == nil && $0.source == .claudeUser })
        XCTAssertTrue(read.skipped.contains { $0.name == nil && $0.source == .codexUser })
        for text in reasons + read.notes {
            assertNoSecret(text, "a reason")
            XCTAssertFalse(text.contains("..") || text.contains("bad/name"), text)
        }
    }

    func testNoDescriptionShowsASecret() {
        for entry in read().entries {
            assertNoSecret(String(describing: entry), "description")
            assertNoSecret(String(reflecting: entry), "debug description")
            var dumped = ""
            dump(entry, to: &dumped)
            assertNoSecret(dumped, "dump")
            for value in entry.env.values { XCTAssertEqual("\(value)", "<secret>") }
            for value in entry.headers.values { XCTAssertEqual("\(value)", "<secret>") }
        }
    }

    func testDuplicateKeysAreRefused() {
        let read = HostMcpReader.read(claudeUserFile: Self.fixture("duplicate-keys.json"))
        XCTAssertTrue(read.entries.isEmpty)
        XCTAssertEqual(read.notes.count, 1)
    }

    func testAnOversizedFileIsRefused() throws {
        let path = temp.appendingPathComponent("big.json").path
        var text = #"{"mcpServers":{"a":{"command":"x"}},"pad":""#
        // Built here, in a temporary folder: the 16 MiB file is never part of the repository.
        let pad = String(repeating: "a", count: HostMcpReader.maxClaudeUserFileBytes)
        try (text + pad + "\"}").write(toFile: path, atomically: false, encoding: .utf8)
        let read = HostMcpReader.read(claudeUserFile: path)
        XCTAssertTrue(read.entries.isEmpty)
        XCTAssertTrue(read.notes.first?.contains("larger than") ?? false)
        // A user file of several hundred KiB, larger than a project's bound, is read.
        let mid = temp.appendingPathComponent("mid.json").path
        let midPad = String(repeating: "a", count: 2 * HostMcpReader.maxFileBytes)
        try (text + midPad + "\"}").write(toFile: mid, atomically: false, encoding: .utf8)
        XCTAssertEqual(HostMcpReader.read(claudeUserFile: mid).entries.map(\.name), ["a"])
        // The project's file and the Codex file keep the bound of C46.
        let toml = temp.appendingPathComponent("big.toml").path
        try ("# " + midPad + "\n").write(toFile: toml, atomically: false, encoding: .utf8)
        XCTAssertTrue(
            HostMcpReader.read(codexFile: toml).notes.first?.contains("larger than") ?? false)
    }

    func testTooManyServersAreCutWithAReason() throws {
        let path = temp.appendingPathComponent("many.json").path
        let count = HostMcpReader.maxServersPerFile + 5
        let members = (0..<count).map { #""s\#($0)":{"command":"x"}"# }
        try (#"{"mcpServers":{"# + members.joined(separator: ",") + "}}")
            .write(toFile: path, atomically: false, encoding: .utf8)
        let read = HostMcpReader.read(claudeUserFile: path)
        XCTAssertEqual(read.entries.count, HostMcpReader.maxServersPerFile)
        XCTAssertEqual(read.skipped.count, 1)
        XCTAssertTrue(read.skipped[0].reason.hasPrefix("More than"))
    }

    func testDeepNestingAndALinkAreRefused() throws {
        let deep = temp.appendingPathComponent("deep.json").path
        let nest = String(repeating: "[", count: 100) + String(repeating: "]", count: 100)
        try #"{"mcpServers":{"a":{"command":"x","args":"#.appending(nest).appending("}}}")
            .write(toFile: deep, atomically: false, encoding: .utf8)
        XCTAssertTrue(HostMcpReader.read(claudeUserFile: deep).entries.isEmpty)
        let link = temp.appendingPathComponent("link.json").path
        try FileManager.default.createSymbolicLink(
            atPath: link, withDestinationPath: Self.fixture("claude-user.json"))
        let read = HostMcpReader.read(claudeUserFile: link)
        XCTAssertTrue(read.entries.isEmpty)
        XCTAssertTrue(read.notes.first?.contains("link") ?? false)
    }

    func testAMissingFileIsQuiet() {
        let read = HostMcpReader.read(
            claudeUserFile: temp.appendingPathComponent("none.json").path,
            codexFile: temp.appendingPathComponent("none.toml").path)
        XCTAssertTrue(read.entries.isEmpty && read.notes.isEmpty && read.skipped.isEmpty)
    }

    // MARK: The plan of a run

    static func mint(_ slot: SlotName) throws -> String { "aviary-placeholder-\(slot.rawValue)" }

    func plan(_ ways: [String: McpWay]) -> HostMcpRunPlan {
        HostMcpPlanner.plan(entries: read().entries, ways: ways, mint: Self.mint)
    }

    func testConnectRewritesALoopbackServerAndCollectsItsPort() throws {
        let plan = plan(["local": .connect, "local6": .connect])
        XCTAssertEqual(plan.loopbackPorts, [3845, 4000])
        let file = String(decoding: HostMcpPlanner.render(plan.members), as: UTF8.self)
        XCTAssertTrue(file.contains("http://mac.aviary.internal:3845/mcp?x=1"), file)
        XCTAssertTrue(file.contains("http://mac.aviary.internal:4000/sse"), file)
        XCTAssertFalse(file.contains("127.0.0.1") || file.contains("[::1]"), file)
        XCTAssertTrue(plan.rules.isEmpty && plan.credentials.isEmpty)
        // Review of group 2, point 4: a query enters the VM and is marked.
        XCTAssertEqual(plan.visibleToAgent, ["local: URL query"])
        XCTAssertEqual(plan.portOf, ["local": 3845, "local6": 4000])
    }

    func testConnectRefusesAHostThatIsNotLoopbackAndSystemPorts() {
        let plan = plan([
            "farhost": .connect, "remote": .connect, "lowport": .connect,
            "github": .connect,
        ])
        XCTAssertTrue(plan.members.isEmpty)
        XCTAssertTrue(plan.loopbackPorts.isEmpty)
        XCTAssertEqual(plan.notes.count, 4)
        for note in plan.notes { assertNoSecret(note, "a note") }
    }

    func testCopyOfAnHttpServerKeepsTheHeaderOutOfTheVM() throws {
        let plan = plan(["remote": .copy, "tracker": .copy])
        let file = String(decoding: HostMcpPlanner.render(plan.members), as: UTF8.self)
        for secret in Self.headerSecrets { XCTAssertFalse(file.contains(secret)) }
        XCTAssertTrue(file.contains("aviary-placeholder-mcp-remote"), file)
        XCTAssertTrue(file.contains("aviary-placeholder-mcp-tracker"), file)
        XCTAssertEqual(plan.rules.map(\.host).sorted(), ["mcp.example.com", "tracker.example.com"])
        XCTAssertEqual(plan.rules.map(\.credential), ["mcp-remote", "mcp-tracker"])
        XCTAssertEqual(plan.credentials.map(\.header), ["authorization", "x-api-key"])
        XCTAssertEqual(plan.credentials.map(\.placeholder).count, 2)
        // The gateway credential holds the value, not the VM.
        let held = plan.credentials[0].secret.withBytes { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(held, "Bearer FIXTURE_HEADER_SECRET_2")
        assertNoSecret(String(describing: plan.credentials[0]), "a credential's description")
        XCTAssertTrue(plan.visibleToAgent.isEmpty)
    }

    func testCopyOfAStdioServerMarksItsEnvironmentVisible() {
        let plan = plan(["github": .copy, "docs": .copy, "local": .copy])
        let file = String(decoding: HostMcpPlanner.render(plan.members), as: UTF8.self)
        // Decision 8b: the environment enters the VM, and the plan names its keys.
        XCTAssertTrue(file.contains("FIXTURE_ENV_SECRET_1"))
        XCTAssertTrue(plan.visibleToAgent.contains("github: GITHUB_TOKEN"))
        XCTAssertTrue(plan.visibleToAgent.contains("docs: DOCS_TOKEN"))
        // Review of group 2, point 4: the arguments enter the VM too; no value is quoted.
        XCTAssertTrue(plan.visibleToAgent.contains("github: args"))
        for text in plan.visibleToAgent { assertNoSecret(text, "a visible note") }
        // A loopback server cannot be copied.
        XCTAssertEqual(plan.notes.count, 1)
        XCTAssertFalse(file.contains("\"local\""))
    }

    func testOffAddsNothing() {
        let plan = plan(["github": .off, "remote": .off])
        XCTAssertTrue(plan.members.isEmpty && plan.notes.isEmpty && plan.rules.isEmpty)
    }
}
