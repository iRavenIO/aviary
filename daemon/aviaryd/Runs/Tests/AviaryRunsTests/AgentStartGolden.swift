import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryVM
import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The golden set of agent starts: what the whole coordinator sends the
/// guest and the gateway for the two shipped definitions, for every combination that matters.
enum AgentStartGolden {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let folder = root.appendingPathComponent("tests/fixtures/agent-start")
    static let resources = root.appendingPathComponent("apps/Aviary/Resources")

    /// One start. The defaults are a run of today's guest with nothing chosen.
    struct Setup: Sendable {
        var name: String
        var agent: String
        /// The sign-in way of the definition the credential is stored for.
        var way: String
        var skip = false
        var sift: ConfigRun.Context.Sift?
        var mcp = false
        /// The bytes of the notebook; zero for none.
        var notebook = 0
        var headless = false
        var guestProtocol = GuestProtocol.current
        var ownImage = true
        var prompt: String?
        var arguments: [String] = []
        /// More changes to the frozen configuration.
        var change: @Sendable (inout FrozenRunConfig) throws -> Void = { _ in }
    }

    private static let ways = [
        "claude-code": ["api-key", "subscription"], "codex": ["api-key", "chatgpt-mac"],
    ]

    /// Every combination of the axes the plan names, then the single changes beside them.
    static func setups(_ agent: String) -> [Setup] {
        var out: [Setup] = []
        for way in ways[agent] ?? [] {
            for skip in [false, true] {
                for sift in [ConfigRun.Context.Sift.off, .cap, .smart] {
                    for mcp in [false, true] {
                        for notebook in [0, 600] {
                            for headless in [false, true] {
                                let name = [
                                    way, skip ? "skip" : "ask", "sift-\(sift.rawValue)",
                                    mcp ? "mcp" : nil, notebook > 0 ? "notebook" : nil,
                                    headless ? "headless" : nil,
                                ].compactMap { $0 }.joined(separator: ".")
                                out.append(
                                    Setup(
                                        name: name, agent: agent, way: way, skip: skip, sift: sift,
                                        mcp: mcp, notebook: notebook, headless: headless))
                            }
                        }
                    }
                }
            }
        }
        return out + singles(agent)
    }

    private static func singles(_ agent: String) -> [Setup] {
        func one(_ name: String, _ change: (inout Setup) -> Void) -> Setup {
            var setup = Setup(
                name: "one." + name, agent: agent, way: "api-key", skip: true, sift: .smart,
                notebook: 600)
            change(&setup)
            return setup
        }
        var out = [5, 6, 7, 8, 12, 13, 15, 16].map { number in
            one("protocol-\(number)") { $0.guestProtocol = number }
        }
        out += [
            one("sift-not-set") { $0.sift = nil },
            one("project-image") { $0.ownImage = false },
            one("project-image-no-notebook") {
                $0.ownImage = false
                $0.notebook = 0
            },
            one("long-notebook") { $0.notebook = 40_000 },
            one("long-notebook-small-guest") {
                $0.notebook = 40_000
                $0.guestProtocol = 15
            },
            one("no-hook-set") { $0.change = { $0.agentHookSet = nil } },
            one("model-and-effort") {
                $0.change = {
                    $0.agentModel = "model-x"
                    $0.agentEffort = "high"
                }
            },
            one("prompt-and-arguments") {
                $0.prompt = "-fix the login page"
                $0.arguments = ["--verbose"]
                $0.change = {
                    $0.agentArguments = ["--add"]
                    $0.environment = ["PROJECT_VARIABLE": "1"]
                }
            },
            one("mcp-allow-list") {
                $0.mcp = true
                $0.change = { $0.mcpAllow = mcpAllow }
            },
            one("mcp-no-allow-list") {
                $0.mcp = true
                $0.change = { $0.mcpAllow = nil }
            },
            one("no-subagents") { $0.change = { $0.agentSubagents = false } },
            one("fold") { $0.change = { $0.agentFold = "outputs" } },
            one("open-network") {
                $0.change = {
                    $0.networkMode = .open
                    $0.network.mode = .open
                }
            },
            one("direct") { $0.change = { $0.filesystemMode = .direct } },
            one("features-off") {
                $0.change = {
                    $0.effectiveConfig = .object([
                        "features": .object([
                            "browser": .bool(false), "containers": .bool(false),
                            "memory": .bool(false),
                        ])
                    ])
                }
            },
            one("policy") {
                $0.skip = false
                $0.change = {
                    $0.agentModel = "opus"
                    $0.policy = try ManagedPolicyPinsTests.policy(
                        #""force": {"run": {"agent": {"skipPermissions": false}}}, "#
                            + #""allow": {"run.agent.model": ["opus", "sonnet"]}"#)
                }
            },
        ]
        return out
    }

    // MARK: One start

    /// What the start gave, with no path, time or random value of this Mac in it.
    struct Answer {
        var fields: [String: Any]
        /// The contents of the files, by the name the fields use.
        var contents: [String: Data]
    }

    static let catalog = DefinitionAgentCatalog(
        load: { id throws(AviaryError) in
            do {
                return try AgentDefinition.load(
                    contentsOf: resources.appendingPathComponent("agents/\(id).json"))
            } catch {
                throw AviaryError(.internal, message: "\(error)")
            }
        },
        rules: { BuiltInRulesTests.shipped },
        hookSet: { agent, set in
            try Data(
                contentsOf: resources.appendingPathComponent("hook-sets/\(agent)/\(set).json"))
        })

    static func start(
        _ setup: Setup, home: RunHostFileTests.Home, scratch: URL,
        observe: (@Sendable (RunStartPlan, ConfigureRun) -> Void)? = nil
    ) async throws -> Answer {
        let launch = try catalog.launch(agentId: setup.agent)
        let place = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let database = try AviaryDatabase(folder: DataFolder.open(home: place))
        let credentials = CredentialStore(database: database, secrets: InMemorySecretStore())
        try await store(setup, launch, in: credentials)
        let plans = GatewayPlans()
        let gateways = LiveRunGateways(
            plans: plans, access: FakeAccess().access, credentials: credentials,
            records: FakeBinding(), hostFiles: home.reader())
        let project = place.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        if setup.mcp {
            let servers =
                #"{"mcpServers":{"proj":{"command":"proj-mcp"},"left-out":{"command":"x"}}}"#
            try Data(servers.utf8).write(to: project.appendingPathComponent(".mcp.json"))
        }
        let line = "A line the last run wrote down.\n"
        let count = setup.notebook / line.utf8.count
        let notebook = count > 0 ? String(repeating: line, count: count) : nil
        let w = World(
            persist: launch.persist, gateways: gateways, mcpFolder: project.path,
            hostMcpRead: {
                HostMcpReader.read(
                    claudeUserFile: HostMcpReaderTests.fixture("claude-user.json"),
                    codexFile: HostMcpReaderTests.fixture("codex-config.toml"))
            },
            memoryNotebook: { _, _ in (notebook.map { ($0, false) }, nil) }, agents: catalog)
        let entry = ClaimBox()
        w.vms.onAttach.withLock {
            $0 = { run, vm in entry.value.withLock { $0 = plans.claim(.run(run), vm: vm) } }
        }
        w.vms.onStart.withLock {
            $0 = { $0.helloProtocol.withLock { $0 = setup.guestProtocol } }
        }
        let image: AnyImageID =
            setup.ownImage
            ? .base(BaseImageID(generator: ULIDGenerator())) : FakeImages.image.id
        w.images.decide(
            .boot(
                RunImage(
                    id: image, version: 1, digest: "sha256:abcd",
                    disk: URL(fileURLWithPath: "/nonexistent/disk.raw")), warning: nil))
        w.config.set(try config(setup))
        var request = w.request(arguments: setup.arguments)
        request.agentId = setup.agent
        request.prompt = setup.prompt.flatMap { RunPrompt($0) }
        if setup.headless {
            request.interaction = .nobody
            request.life = .task
            request.detached = true
            request.prompt = RunPrompt("Fix the login page.")
        }

        let seen = Mutex<RunStartPlan?>(nil)
        await w.coordinator.observeStartPlan { plan in seen.withLock { $0 = plan } }
        var answer: Answer
        do {
            let started = try await w.coordinator.start(request) { _ in }
            let configure = (w.vms.firstChannels?.sent ?? []).compactMap { message in
                if case .configureRun(let run) = message { return run } else { return nil }
            }.first
            if let plan = seen.withLock({ $0 }), let configure { observe?(plan, configure) }
            let notes = await w.coordinator.notes(for: started.runId)
            answer = try render(
                #require(configure), plan: entry.value.withLock { $0 },
                notes: started.warnings + notes, run: started.runId.rawValue)
            w.agentExits()
            _ = await w.coordinator.end(of: started.runId)
        } catch let error as AviaryError {
            answer = Answer(
                fields: ["refused": "\(error.code.rawValue): \(error.message)"], contents: [:])
        }
        answer.fields["name"] = setup.name
        try await database.close()
        try? FileManager.default.removeItem(at: place)
        return answer
    }

    private final class ClaimBox: Sendable { let value = Mutex<GatewayPlanEntry?>(nil) }

    private static func store(
        _ setup: Setup, _ launch: RunAgentLaunch, in credentials: CredentialStore
    ) async throws {
        for credential in launch.credentials {
            for choice in credential.choices where choice.id == setup.way {
                let linked = choice.fileSource != nil
                try await credentials.set(
                    slot: SlotName("\(credential.slot)-\(choice.id)"), label: choice.title,
                    kind: .header(name: choice.header, format: choice.format),
                    hosts: credential.hosts,
                    secret: linked
                        ? HostKeychainLink.marker() : Secret(text: "a-secret-no-vm-may-see"))
            }
        }
    }

    private static let mcpAllow = ["proj", "local", "tracker", "github"]

    private static func config(_ setup: Setup) throws -> FrozenRunConfig {
        var network = ConfigRun.Network()
        network.mode = setup.mcp ? .agentMcp : .allowlist
        var config = FrozenRunConfig(
            networkMode: setup.mcp ? .agentMcp : .allowlist, skipPermissions: setup.skip,
            configHash: "golden", network: network)
        config.contextSift = setup.sift
        // The one hook set there is; an agent whose definition names none refuses it.
        config.agentHookSet = setup.agent == "claude-code" ? "aviary-context" : nil
        if setup.mcp {
            // Codex has no switch that limits its servers: a list refuses the start, which the
            // case `one.mcp-allow-list` holds.
            if setup.agent == "claude-code" { config.mcpAllow = mcpAllow }
            config.mcpWays = ["local": .connect, "tracker": .copy, "github": .copy]
        }
        try setup.change(&config)
        return config
    }

    // MARK: The written form

    private static func render(
        _ run: ConfigureRun, plan: GatewayPlanEntry?, notes: [String], run id: String
    ) throws -> Answer {
        var contents: [String: Data] = [:]
        func clean(_ text: String) -> String {
            text.replacingOccurrences(of: id, with: "RUN")
                .replacing(#/(avx_ph_[a-z0-9-]+_)[0-9A-Za-z]+/#) { $0.output.1 + "RANDOM" }
                .replacing(#/"last_refresh":"[^"]*"/#) { _ in #""last_refresh":"NOW""# }
        }
        func file(_ base: String, _ path: String, _ mode: String, _ bytes: [UInt8]) throws
            -> [String: Any]
        {
            let text = try #require(String(bytes: bytes, encoding: .utf8))
            let data = Data(clean(text).utf8)
            let digest = SHA256.hash(data: data).prefix(8)
            let name = digest.map { String(format: "%02x", $0) }.joined() + ".txt"
            contents[name] = data
            return ["base": base, "path": clean(path), "mode": mode, "content": name]
        }
        var fields: [String: Any] = [
            "argv": run.argv.map(clean),
            "environment": run.environment.mapValues(clean),
            "files": try run.systemFiles.map { try file("system", $0.path, $0.mode, $0.data) }
                + run.homeFiles.map { try file("home", $0.path, $0.mode, $0.data) },
            "persist": run.persist,
            "readable": run.contextFiles.map {
                "\($0.id) \($0.base.rawValue):\($0.path)\($0.folder ? "/" : "")"
            },
            "notes": notes.map(clean),
        ]
        if let plan {
            fields["rules"] = plan.rules.map(\.id)
            fields["credentials"] = plan.credentials.map {
                clean("\($0.slot) \($0.kind.rawValue) \($0.header): \($0.prefix)\($0.placeholder)")
            }
        }
        return Answer(fields: fields, contents: contents)
    }

    /// Every file of the set by its path from the root, for both agents.
    static func generate() async throws -> [String: Data] {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-golden-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let home = try RunHostFileTests.Home()
        var files: [String: Data] = [:]
        for agent in ways.keys.sorted() {
            var cases: [[String: Any]] = []
            for setup in setups(agent) {
                let answer = try await start(setup, home: home, scratch: scratch)
                cases.append(answer.fields)
                for (name, data) in answer.contents { files["contents/" + name] = data }
            }
            files[agent + ".json"] =
                try JSONSerialization.data(
                    withJSONObject: ["cases": cases],
                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                + Data("\n".utf8)
        }
        return files
    }
}
