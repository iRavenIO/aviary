import AviaryImages
import AviaryKit
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns

/// The free bytes the fake disk check reports.
final class FreeSpaceBox: Sendable {
    private let value = Mutex<UInt64>(50 << 30)
    func withLock<R: Sendable>(_ body: (inout UInt64) -> R) -> R { value.withLock { body(&$0) } }
}

/// Lines written from any thread.
final class LineBox: Sendable {
    private let lines = Mutex<[String]>([])
    func add(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

final class PathsBox: Sendable { let list = Mutex<[String]>([]) }

/// One coordinator with fakes for every part, on a temporary folder. Nothing here reads or
/// writes the real `~/.aviary` or the real data folder.
final class World: Sendable {
    static let projectPath = "/Users/test/proj"
    /// The protected paths the project allowed (shared folder plan, W4).
    let paths = PathsBox()

    let root: URL
    let log = CallLog()
    let records: FakeRecords
    let config = FakeConfig()
    let images: FakeImages
    let workspaces: FakeWorkspaces
    let vms: FakeVMHost
    let relays: FakeRelays
    let free = FreeSpaceBox()
    let progress = Mutex<[String]>([])
    /// The lines the coordinator wrote to the daemon log.
    let daemonLog = LineBox()
    let coordinator: RunCoordinator

    init(
        helloReport: Duration = .milliseconds(150), readyWait: Duration = .milliseconds(300),
        stopGrace: Duration = .milliseconds(300), network: RunBanner.Network = .developmentRelay,
        persist: [String] = [], stateTransfer: Duration = .seconds(10), stateRoot: URL? = nil,
        sleep: (@Sendable (Duration) async throws -> Void)? = nil,
        gateways: any RunGateways = NoRunGateways(), agentCredentials: [RunAgentCredential] = [],
        checkpoints: (any RunCheckpointing)? = nil, resumeArgs: [String]? = nil,
        continueArgs: [String]? = nil, cleanup: (any RunCleaning)? = nil,
        standbyClock: (any TelemetryClock)? = nil, standbyIdle: Duration = .seconds(60),
        standby: StandbyClocks? = nil, modelOptions: AgentModelOptions = .none,
        context: AgentDefinition.Context? = nil, mcpFolder: String? = nil,
        hookSets: [String: Data] = [:],
        promptArgs: [String]? = nil,
        hostMcpRead: (@Sendable () -> HostMcpRead)? = nil,
        memoryNotebook: (
            @Sendable (String, String) async -> (
                notebook: (text: String, cut: Bool)?, note: String?
            )
        )? = nil,
        memoryOffer: (@Sendable (RunID, String, String) async -> [String])? = nil,
        accessAsk: (@Sendable (RunID, GuestAccessRequest) async -> AccessAnswer)? = nil,
        carrier: (any RunChangeCarrying)? = nil,
        sshPublicKey: (@Sendable () throws(AviaryError) -> String)? = nil,
        desktop: DesktopRunSetup? = nil, desktopIdle: Duration = .seconds(30 * 60),
        projectPath: String? = nil
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-runs-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: root.appendingPathComponent("vms"), withIntermediateDirectories: true)
        self.root = root
        records = FakeRecords(log: log)
        images = FakeImages(log: log)
        workspaces = FakeWorkspaces(log: log, root: root)
        if !persist.isEmpty {
            let folder = stateRoot ?? root.appendingPathComponent("data", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            workspaces.states.withLock { $0 = AgentStateStore(storageRoot: folder.path) }
        }
        vms = FakeVMHost(log: log, root: root)
        relays = FakeRelays(log: log)
        let free = self.free
        let ids = ULIDGenerator()
        let daemonLog = self.daemonLog
        var parts = RunCoordinatorParts(
            records: records,
            projects: FakeProjects(path: projectPath ?? Self.projectPath, log: log),
            config: config,
            agents: FakeAgents(
                persist: persist, credentials: agentCredentials, resumeArgs: resumeArgs,
                continueArgs: continueArgs, modelOptions: modelOptions, context: context,
                promptArgs: promptArgs, hookSets: hookSets),
            images: images,
            workspaces: workspaces,
            vms: vms, relays: relays, freeBytes: { free.withLock { $0 } },
            now: { Date().epochMicroseconds }, newRunID: { RunID(generator: ids) },
            sleep: sleep ?? { try await Task.sleep(for: $0) },
            timings: RunTimings(
                helloReport: helloReport, readyWait: readyWait, stopGrace: stopGrace,
                stateTransfer: stateTransfer, standbyIdle: standbyIdle, desktopIdle: desktopIdle),
            network: network, gateways: gateways, log: { line in daemonLog.add(line) },
            checkpoints: checkpoints, cleanup: cleanup)
        parts.standbyClock = standbyClock
        if let standby { parts.standby = standby }
        // Amendment C46: the folder whose `.mcp.json` the real reader reads, instead of the
        // project path, which does not exist.
        if let mcpFolder { parts.mcpFolder = { _ in mcpFolder } }
        // Amendment C71: the Mac's MCP files, from fixtures.
        if let hostMcpRead { parts.hostMcpRead = hostMcpRead }
        // Design C72: the notebook of the pair's memory links.
        if let memoryNotebook { parts.memoryNotebook = memoryNotebook }
        if let memoryOffer { parts.memoryOffer = memoryOffer }
        // Next version plan, C6: the agent's access requests.
        if let accessAsk { parts.accessAsk = accessAsk }
        // Migration 11: the carry of a resumed run's undecided Changes.
        parts.carrier = carrier
        // Desktop SSH plan, D3b: the person's public key.
        if let sshPublicKey { parts.sshPublicKey = sshPublicKey }
        parts.desktop = desktop
        let allowed = paths
        parts.allowedPaths = { _ in allowed.list.withLock { $0 } }
        coordinator = RunCoordinator(parts: parts)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func request(
        workingFolder: String = projectPath + "/sub", environment: [String: String]? = nil,
        arguments: [String] = ["--version"]
    ) -> StartRunRequest {
        StartRunRequest(
            agentId: "claude-code", projectRoot: Self.projectPath, workingFolder: workingFolder,
            environment: environment ?? ["TERM": "xterm", "LANG": "C.UTF-8", "LC_ALL": "C"],
            arguments: arguments)
    }

    /// Starts a run and returns once it is Running.
    func startRunning(ssh: Bool = false) async throws -> RunLaunch {
        var request = request()
        if ssh { request.ssh = true }
        return try await coordinator.start(request) { line in
            self.progress.withLock { $0.append(line.text) }
        }
    }

    var progressLines: [String] { progress.withLock { $0 } }

    var daemonLogLines: [String] { daemonLog.all }

    var onlyRun: Run? { records.runs.first }

    /// The guest ends the agent and the relay delivers the `exit` frame to the client.
    func agentExits(code: Int = 0, signal: Int = 0) {
        vms.firstChannels?.post(.agentExited(AgentExited(code: code, signal: signal)))
        relays.handlers.withLock { $0 }?.exitDelivered(code, signal)
    }

    func entries(_ folder: String) -> [String] {
        let url = root.appendingPathComponent(folder)
        return (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
    }

    /// No VM folder (and so no share folder) is left, and the run folder is left only when
    /// the run's work was kept.
    func expectClean(keptWorkspace: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(entries("vms").isEmpty, "a VM folder is left", sourceLocation: sourceLocation)
        let kept = onlyRun.map { entries("runs/\($0.id.rawValue)").contains("workspace") } ?? false
        #expect(kept == keptWorkspace, "workspace kept: \(kept)", sourceLocation: sourceLocation)
        if !keptWorkspace {
            #expect(entries("runs").isEmpty, "a run folder is left", sourceLocation: sourceLocation)
        }
    }
}
