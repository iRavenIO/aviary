import AviaryChanges
import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryRemote
import AviaryRuns
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Foundation

/// What the daemon hands to the cluster service at its start.
struct LiveClusters {
    var dataRoot: URL
    var home: String
    var configRoot: String
    var resources: BaseImageResources
    var scope: KeychainScope
    var projects: any RunProjectResolving
    var config: any RunConfigResolving
    var agents: any RunAgentCatalog
    var credentials: CredentialStore
    var sshAgent: ChosenSSHAgent
    var keychain: HostKeychainLinks
    var diffHelper: DiffHelper?
    /// The daemon's own, so what the person opened for a local run is open here too.
    var lock: ActionLock
    var policy: @Sendable () -> PolicyDocument?
    var clock: any TelemetryClock
    var waker: AppWaker
    var log: @Sendable (String) -> Void

    /// The folder of the runs on clusters, a data folder of its own below the daemon's.
    static func root(_ dataRoot: URL) -> URL {
        dataRoot.appendingPathComponent("places", isDirectory: true)
    }

    static func folder(_ dataRoot: URL, home: String) throws -> DataFolder {
        try DataFolder.open(
            home: URL(fileURLWithPath: home, isDirectory: true), storageRoot: root(dataRoot).path)
    }

    func make(data: DataFolder, database: AviaryDatabase) -> ClusterService {
        let forbidden = ForbiddenFolders(
            homeFolder: home, configRoot: configRoot, dataFolder: dataRoot.path)
        let keys = KeychainPlaceKeyStore(scope: scope)
        let questions = ClusterQuestions(clock: clock, waker: waker)
        let changes = ChangeService(
            data: data, database: database, helper: diffHelper,
            forbidden: ChangeService.forbiddenIdentities(forbidden), lock: lock)
        // Such a run has no machine here, so there is none to pause or to stop.
        let checkpoints = diffHelper.map {
            FinalCheckpoints(
                data: data, database: database, helper: $0,
                pauseVM: { _ async throws(AviaryError) in },
                stopVM: { _ async throws(AviaryError) in },
                freeBytes: { () throws(AviaryError) -> UInt64 in
                    try FreeSpace.freeBytes(at: data.root)
                }, log: log)
        }
        let policy = policy
        let agents = agents
        let sshAgent = sshAgent
        let line = LiveClusterLineParts(
            questions: questions,
            facts: { run in
                AccessRule.facts(
                    run: ClusterRecords.described(run), mode: ClusterSettings(run.settings).mode,
                    forbidden: forbidden, policy: policy())
            },
            sshAgent: sshAgent,
            credentials: { try? agents.launch(agentId: $0).credentials },
            keychain: keychain, files: .live)
        return ClusterService(
            parts: .init(
                projects: projects, config: config, agents: agents, data: data, database: database,
                forbidden: forbidden, checkpoints: checkpoints, changes: changes,
                credentials: credentials,
                sshKey: { try? await sshAgent.onlyKey() }, policy: policy, log: log),
            questions: questions
        ) { store, ended in
            ClusterRuns(
                places: ClusterPlaces(folder: data.root, keys: keys), store: store, keys: keys,
                launch: launch(data), parts: line,
                resources: resources.agents.deletingLastPathComponent().path, ended: ended,
                asked: { questions.changed($0, $1) }, log: log)
        }
    }

    /// Each helper gets an empty folder of its own, which goes with it.
    private func launch(_ data: DataFolder) -> RemoteLaunch {
        let log = log
        let supervisor = HelperSupervisor { line in
            log("\(line.helper)[\(line.pid)]: \(line.text)")
        }
        let helpers = data.root.appendingPathComponent("helpers", isDirectory: true)
        // What a daemon that was killed left behind.
        try? FileManager.default.removeItem(at: helpers)
        let executable = resources.helpers.appendingPathComponent("av-remote").path
        let profile = resources.sandboxProfiles.appendingPathComponent("remote.sb").path
        let app = resources.agents.deletingLastPathComponent().path
        return RemoteLaunch { place, live, withResources throws(AviaryError) in
            let folder = helpers.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            } catch {
                throw AviaryError(
                    .internal, message: "The folder of the remote helper could not be made.")
            }
            do throws(AviaryError) {
                let helper = try await RemoteHelper.start(
                    supervisor: supervisor, executable: executable, profile: profile,
                    folder: folder.path, relayPort: place.relayPort, live: live,
                    resources: withResources ? app : nil)
                return .init(connection: helper.connection, folder: folder.path) {
                    helper.connection.close()
                    _ = await supervisor.stop(helper.process)
                    try? FileManager.default.removeItem(at: folder)
                }
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
    }
}
