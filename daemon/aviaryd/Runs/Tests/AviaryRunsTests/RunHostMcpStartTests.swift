import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// Amendment C71, task J4: the Mac's MCP servers at the start of a run, from fixtures only.
@Suite struct RunHostMcpStartTests {
    static let secrets = HostMcpReaderTests.secrets

    /// Records the plan the coordinator gives the gateway.
    final class RecordingGateways: RunGateways, @unchecked Sendable {
        let plans = Mutex<[RunNetworkPlan]>([])

        func prepare(
            _ plan: RunNetworkPlan, run: RunID, agentCredentials: [RunAgentCredential],
            signIn: String?, handlers: RunGatewayHandlers
        ) async throws(AviaryError) -> [String: String] {
            plans.withLock { $0.append(plan) }
            return [:]
        }
        func caCertificate(run: RunID) throws(AviaryError) -> String? { nil }
        func stoppedMessage(run: RunID) -> String? { nil }
        func push(allowRule: GatewayRule, run: RunID) async throws(AviaryError) {}
        func release(run: RunID) async {}
        func livePolicy(run: RunID) -> RunGateway.LivePolicy? { nil }
    }

    final class Box: @unchecked Sendable {
        var folder: URL?
        var reads = 0
        deinit { if let folder { try? FileManager.default.removeItem(at: folder) } }
    }

    let box = Box()

    func world(project: String?, gateways: RecordingGateways) throws -> World {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-host-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        box.folder = folder
        if let project {
            try Data(project.utf8).write(to: folder.appendingPathComponent(".mcp.json"))
        }
        let box = box
        return World(
            gateways: gateways, context: RunMcpAllowTests.context, mcpFolder: folder.path,
            hostMcpRead: {
                box.reads += 1
                return HostMcpReader.read(
                    claudeUserFile: HostMcpReaderTests.fixture("claude-user.json"),
                    codexFile: HostMcpReaderTests.fixture("codex-config.toml"))
            })
    }

    func config(
        _ ways: [String: McpWay], mode: ConfigNetworkMode? = .agentMcp, allow: [String]? = nil
    )
        -> FrozenRunConfig
    {
        var network = ConfigRun.Network()
        network.mode = mode
        return FrozenRunConfig(configHash: "h", network: network, mcpAllow: allow, mcpWays: ways)
    }

    func configure(_ w: World) throws -> ConfigureRun {
        let channels = try #require(w.vms.firstChannels)
        guard case .configureRun(let configure)? = channels.sent.first else {
            throw AviaryError(.internal, message: "no configureRun")
        }
        return configure
    }

    @Test func plannedServersReachTheFileAndTheGatewayWithoutASecretInTheVM() async throws {
        let gateways = RecordingGateways()
        let w = try world(project: #"{"mcpServers":{"proj":{"command":"p"}}}"#, gateways: gateways)
        w.config.set(
            config([
                "local": .connect, "tracker": .copy, "github": .copy, "ftp": .copy, "gone": .copy,
            ]))
        let started = try await w.startRunning()
        let configure = try configure(w)
        let file = String(decoding: try #require(configure.homeFiles.first).data, as: UTF8.self)
        // Review of group 2, point 1: run.agent.mcp.allow is unset, so the project's server
        // stays out and a note says how to keep it; the Mac's servers are in the file.
        #expect(!file.contains("\"proj\""), "\(file)")
        #expect(started.warnings.contains(RunAgentLaunch.projectLeftOutNote))
        for name in ["\"local\"", "\"tracker\"", "\"github\""] {
            #expect(file.contains(name), "\(file)")
        }
        #expect(file.contains("http://mac.aviary.internal:3845/"))
        #expect(!file.contains("127.0.0.1"))
        for secret in HostMcpReaderTests.headerSecrets { #expect(!file.contains(secret)) }

        let plan = try #require(gateways.plans.withLock { $0.first })
        #expect(plan.mode == .agentMcp)
        #expect(plan.modeRules.mcp.loopbackPorts == [3845])
        #expect(plan.modeRules.mcp.ruleIds == ["mcp-tracker"])
        #expect(plan.rules.contains { $0.id == "mcp-tracker" && $0.credential == "mcp-tracker" })
        let credential = try #require(plan.mcpCredentials.list.first)
        #expect(credential.slot == "mcp-tracker")
        #expect(file.contains(credential.placeholder))

        // A refused server and a missing one do not stop the run; the warnings name them and
        // the variables that enter the VM, and hold no value.
        let warnings = started.warnings.joined(separator: "\n")
        #expect(warnings.contains("ftp"))
        #expect(warnings.contains("gone"))
        #expect(warnings.contains("github: GITHUB_TOKEN"))
        for secret in Self.secrets { #expect(!warnings.contains(secret)) }
        w.agentExits()
    }

    @Test func aNameClashKeepsTheProjectsEntry() async throws {
        let gateways = RecordingGateways()
        let w = try world(
            project: #"{"mcpServers":{"tracker":{"command":"p"}}}"#, gateways: gateways)
        w.config.set(config(["tracker": .copy], allow: ["tracker"]))
        let started = try await w.startRunning()
        let file = String(
            decoding: try #require(try configure(w).homeFiles.first).data, as: UTF8.self)
        #expect(file == "{\"mcpServers\":{\"tracker\":{\"command\":\"p\"}}}\n")
        #expect(started.warnings.contains { $0.contains("tracker") && $0.contains("rename") })
        // The left-out server sends nothing to the gateway.
        let plan = try #require(gateways.plans.withLock { $0.first })
        #expect(plan.mcpCredentials.list.isEmpty)
        #expect(!plan.rules.contains { $0.id == "mcp-tracker" })
        w.agentExits()
    }

    @Test func connectOutsideAgentMcpForwardsNoPortAndSaysSo() async throws {
        let gateways = RecordingGateways()
        let w = try world(project: nil, gateways: gateways)
        w.config.set(config(["local": .connect], mode: .allowlist))
        let started = try await w.startRunning()
        let plan = try #require(gateways.plans.withLock { $0.first })
        #expect(plan.mode == .allowlist)
        // The gateway sends the ports only in agent-mcp (AgentMcpReservedTests).
        #expect(plan.modeRules.mcp.loopbackPorts == [3845])
        #expect(started.warnings.contains { $0.contains("agent-mcp") })
        w.agentExits()
    }

    @Test func aDroppedMemberTakesExactlyItsOwnPortAndCredential() throws {
        // Review of group 2, point 2: the kept member's query names the dropped member's port;
        // the port goes with the dropped member all the same.
        var start = HostMcpStart()
        start.members = [
            ("a", Array(#"{"type":"http","url":"http://mac.aviary.internal:4000/mcp"}"#.utf8)),
            (
                "b",
                Array(
                    #"{"type":"http","url":"https://b.example.com/x?u=mac.aviary.internal:4000/"}"#
                        .utf8)
            ),
            ("c", Array(#"{"type":"http","url":"http://mac.aviary.internal:5000"}"#.utf8)),
        ]
        start.portOf = ["a": 4000, "c": 5000]
        start.slotOf = ["b": "mcp-b"]
        start.network = HostMcpNetwork(
            rules: [GatewayRule(id: "mcp-b", host: "b.example.com", credential: "mcp-b")],
            loopbackPorts: [4000, 5000])
        let kept = start.network(added: ["b", "c"])
        #expect(kept.loopbackPorts == [5000])
        #expect(kept.rules.map(\.id) == ["mcp-b"])
        let none = start.network(added: ["a"])
        #expect(none.loopbackPorts == [4000])
        #expect(none.rules.isEmpty)
    }

    @Test func noWayReadsNoFile() async throws {
        let gateways = RecordingGateways()
        let w = try world(project: nil, gateways: gateways)
        w.config.set(config(["github": .off]))
        _ = try await w.startRunning()
        #expect(box.reads == 0)
        #expect(try configure(w).homeFiles.isEmpty)
        w.agentExits()
    }
}
