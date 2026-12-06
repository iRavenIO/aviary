import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// First test fixes, task J1 (amendment C71): the key `mcp.servers` at the Global level with a
/// per-project override, and the network mode `agent-mcp`.
@Suite struct McpServersConfigTests {
    typealias L = LoaderTests
    typealias F = PrecedenceFoldTests
    typealias C = ContextConfigTests

    /// The schema findings under `mcp` of a Global file whose root holds `json` entries.
    static func schema(_ json: String) throws -> [Diagnostic] {
        try C.globalSchema(json, prefix: "mcp")
    }

    /// The schema findings of a Project file whose root holds `json` entries after its header.
    static func projectSchema(_ json: String) throws -> [Diagnostic] {
        let document = try SchemaPassTests.json(
            #"{"schema": 1, "kind": "Project", "project": {"id": "web-app-91c2e0", "#
                + #""name": "web-app", "path": "/Users/test/Projects/web-app"}, "# + json + "}")
        return SchemaPass.check(document)
    }

    // MARK: Key table

    @Test func theKeyTableNamesTheGlobalAndProjectLevels() {
        #expect(
            ConfigKeyTable.global.first { $0.path == "mcp.servers" }?.levels
                == [.global, .project])
        #expect(
            ConfigKeyTable.project.first { $0.path == "mcp.servers" }?.levels
                == [.global, .project])
        #expect(!ConfigKeyTable.agent.contains { $0.path.hasPrefix("mcp") })
        #expect(ConfigMcpWay.allCases.map(\.rawValue) == ["off", "copy", "connect"])
        #expect(ConfigNetworkMode(rawValue: "agent-mcp") == .agentMcp)
    }

    // MARK: Schema accept

    @Test func everyWayAndHostListIsAccepted() throws {
        for way in ["off", "copy", "connect"] {
            let found = try Self.schema(
                #""mcp": {"servers": {"github": {"way": ""# + way
                    + #"", "hosts": ["api.github.com", "*.githubusercontent.com"]}}}"#)
            #expect(found.isEmpty, "\(way): \(found)")
        }
        #expect(try Self.schema(#""mcp": {"servers": {"my_server-2": {}}}"#).isEmpty)
        #expect(try Self.schema(#""mcp": {"servers": {}}"#).isEmpty)
        #expect(
            try Self.projectSchema(#""mcp": {"servers": {"linear": {"way": "connect"}}}"#)
                .isEmpty)
    }

    @Test func modeAgentMcpIsAcceptedWhereverBlockedIs() throws {
        let run = try C.globalSchema(#""run": {"network": {"mode": "agent-mcp"}}"#, prefix: "run")
        #expect(run.isEmpty, "\(run)")
        let snapshot = L.load(try L.validFiles())
        let level = try C.runLevel(#"{"run": {"network": {"mode": "agent-mcp"}}}"#)
        let resolved = try L.resolve(snapshot, run: level)
        #expect(resolved.config.run.network?.mode == .agentMcp)
    }

    // MARK: Schema refuse

    @Test func anUnknownWayIsRefused() throws {
        let found = try Self.schema(#""mcp": {"servers": {"github": {"way": "tunnel"}}}"#)
        #expect(found.map(\.keyPath) == ["mcp.servers.github.way"])
        #expect(found.first?.problem.contains("not one of off, copy, connect") == true)
    }

    @Test func aBadServerNameIsRefused() throws {
        for name in ["", "has space", "dot.name", String(repeating: "a", count: 65), "caf\u{e9}"] {
            let json = #""mcp": {"servers": {"# + "\"\(name)\"" + #": {"way": "off"}}}"#
            #expect(!(try Self.schema(json)).isEmpty, "\(name.debugDescription)")
        }
    }

    @Test func aBadHostIsRefused() throws {
        for host in ["http://api.github.com", "api.github.com/path", "a..b", "*", "x.*.com", ""] {
            let found = try Self.schema(
                #""mcp": {"servers": {"github": {"hosts": [""# + host + #""]}}}"#)
            #expect(found.map(\.keyPath) == ["mcp.servers.github.hosts[0]"], "\(host)")
        }
    }

    @Test func anUnknownKeyOrShapeIsRefused() throws {
        #expect(!(try Self.schema(#""mcp": {"servers": {"github": {"secret": "x"}}}"#)).isEmpty)
        #expect(!(try Self.schema(#""mcp": {"allow": ["github"]}"#)).isEmpty)
        #expect(!(try Self.schema(#""mcp": {"servers": ["github"]}"#)).isEmpty)
        #expect(!(try Self.schema(#""mcp": {"servers": {"github": "connect"}}"#)).isEmpty)
        #expect(!(try Self.schema(#""mcp": {"servers": {"github": {"hosts": "a.com"}}}"#)).isEmpty)
    }

    @Test func anAgentFileMayNotSetTheKey() throws {
        let document = try SchemaPassTests.json(
            #"{"schema": 1, "kind": "Agent", "id": "claude-code", "#
                + #""mcp": {"servers": {"github": {"way": "connect"}}}}"#)
        #expect(SchemaPass.check(document).contains { $0.keyPath.hasPrefix("mcp") })
    }

    @Test func aModeOutsideTheListIsRefused() throws {
        let found = try C.globalSchema(#""run": {"network": {"mode": "agent_mcp"}}"#, prefix: "run")
        #expect(found.map(\.keyPath) == ["run.network.mode"])
    }

    // MARK: Meaning

    @Test func tooManyServersOrHostsAreRefused() throws {
        let many = (0...McpChecks.maxCount).map { "\"s\($0)\": {}" }.joined(separator: ", ")
        let manyServers = C.snapshot(global: "mcp:\n  servers: {\(many)}")
        #expect(!manyServers.isValid)
        #expect(manyServers.diagnostics.map(\.keyPath) == ["mcp.servers"])

        let hosts = (0...McpChecks.maxHostsPerServer).map { "h\($0).example.com" }
            .joined(separator: ", ")
        let manyHosts = C.snapshot(
            project: "mcp:\n  servers:\n    github:\n      hosts: [\(hosts)]")
        #expect(!manyHosts.isValid)
        #expect(manyHosts.diagnostics.map(\.keyPath) == ["mcp.servers.github.hosts"])

        let exact = (1...McpChecks.maxCount).map { "\"s\($0)\": {}" }.joined(separator: ", ")
        #expect(C.snapshot(global: "mcp:\n  servers: {\(exact)}").isValid)
    }

    @Test func theServersOfBothLevelsAreCountedTogether() throws {
        let half = McpChecks.maxCount / 2 + 1
        let global = (0..<half).map { "\"g\($0)\": {}" }.joined(separator: ", ")
        let project = (0..<half).map { "\"p\($0)\": {}" }.joined(separator: ", ")
        let snapshot = C.snapshot(
            global: "mcp:\n  servers: {\(global)}", project: "mcp:\n  servers: {\(project)}")
        #expect(snapshot.isValid)
        let error = try #require(L.refusal(snapshot))
        #expect(error.diagnostics.map(\.keyPath) == ["mcp.servers"])
    }

    // MARK: Fold

    @Test func theProjectEntryOverridesTheGlobalKeyByKey() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(
                .global,
                #"{"mcp": {"servers": {"github": {"way": "connect", "hosts": ["api.github.com"]}, "#
                    + #""linear": {"way": "connect"}}}}"#),
            try F.level(.project, #"{"mcp": {"servers": {"github": {"way": "off"}}}}"#),
        ])
        #expect(fold.refused.isEmpty, "\(fold.refused)")
        #expect(F.string(fold, "mcp.servers.github.way") == "off")
        #expect(F.strings(fold, "mcp.servers.github.hosts") == ["api.github.com"])
        #expect(F.string(fold, "mcp.servers.linear.way") == "connect")
        #expect(fold.origins["mcp.servers.github.way"]?.level == .project)
    }

    @Test func quicAndTheBypassListHaveNoEffectInModeAgentMcp() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(
                .global,
                #"{"run": {"network": {"mode": "agent-mcp", "quic": true, "#
                    + #""tlsPassthrough": ["t.example"]}}}"#),
        ])
        #expect(fold.origins["run.network.quic"]?.notApplicable?.reason == "agent-mcp mode")
        #expect(
            fold.origins["run.network.tlsPassthrough"]?.notApplicable?.reason == "agent-mcp mode")
    }

    @Test func theRunLevelMayNotSetTheKey() throws {
        let fold = PrecedenceFold.fold([
            F.defaults,
            try F.level(.run, #"{"mcp": {"servers": {"github": {"way": "connect"}}}}"#),
        ])
        #expect(!fold.refused.isEmpty)
        #expect(F.string(fold, "mcp.servers.github.way") == nil)
    }

    @Test func theEffectiveConfigurationCarriesTheServers() throws {
        let snapshot = C.snapshot(
            global: "mcp:\n  servers:\n    github:\n      way: connect\n"
                + "      hosts: [api.github.com]",
            project: "mcp:\n  servers:\n    github:\n      way: copy")
        let config = try L.resolve(snapshot).config
        let github = config.settings.mcp?.servers?["github"]
        #expect(github?.way == .copy)
        #expect(github?.hosts == ["api.github.com"])
    }
}
