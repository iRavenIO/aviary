import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryRuns
import AviaryStorage
import Foundation
import Synchronization

// The seams of `aviaryd serve` (M2 plan task 14). The command, the API and the tests meet at
// these types, so a test can pass fakes for everything that would start a VM.

/// What the API needs from the run coordinator. `RunCoordinator` conforms.
protocol RunControlling: Sendable {
    func start(
        _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
    ) async throws(AviaryError) -> RunLaunch
    /// Attaches one more terminal to a Running run and returns the client's end (ruling T3).
    func attach(_ id: RunID) async throws(AviaryError) -> FileHandle
    /// Stops a run as Interrupted and returns when it has ended.
    func stop(_ id: RunID) async throws(AviaryError)
    /// The runs that have not ended.
    var activeRuns: [RunID] { get async }
    /// Marks the runs a dead daemon left as Interrupted (R12). Returns them.
    func recover() async throws(AviaryError) -> [RunID]
}

extension RunCoordinator: RunControlling {}

/// Reads the stored runs for `listRuns` and `getRun`.
protocol RunReading: Sendable {
    func list(_ filter: RunListRequest) async throws(AviaryError) -> [Run]
    func get(_ id: RunID) async throws(AviaryError) -> Run?
}

/// What `serve` runs on, once the data folder is locked.
struct ServeServices: Sendable {
    var runs: any RunControlling
    var reader: any RunReading
    var config: ConfigStore
    /// `effectiveConfig(projectId, agentId)` as the JSON of the effective configuration.
    var effectiveConfig:
        @Sendable (_ projectId: String, _ agentId: String) async throws(AviaryError)
            -> Data
    /// The folder `runs/<run-id>/workspace/` when it exists, for the summary of a run.
    var outputFolder: @Sendable (_ run: RunID) -> String? = { _ in nil }
    /// The rows of `listImages`. The default lists nothing.
    var listImages: @Sendable () async throws(AviaryError) -> [ImageSummary] = { [] }
    /// Marks the builds a dead daemon left running as failed (H1). Returns their ids.
    var recoverBuilds: @Sendable () async throws(AviaryError) -> [String]
    /// Deletes the staging folders a dead daemon left. Returns their names.
    var sweepStaging: @Sendable () async -> [String]
    /// Closes the database. Called once, after the listener closed.
    var close: @Sendable () async -> Void
}

/// What the services are made from.
struct ServeSetup: Sendable {
    var folder: DataFolder
    var resources: BaseImageResources
    var config: EffectiveConfig
    var configRoot: ConfigRoot
    var homeDirectory: String
    var physicalMemory: UInt64
    var output: DaemonOutput
    var log: DaemonLog
}

typealias ServeServicesFactory =
    @Sendable (ServeSetup) async throws(AviaryError) -> ServeServices

/// What `serve` reads from outside its arguments. The live value is for a real aviaryd.
struct ServeEnvironment: Sendable {
    var makeServices: ServeServicesFactory
    /// The peer check of R4, for every connection.
    var policy: @Sendable () throws(AviaryError) -> PeerPolicy
    /// Where to listen. The argument is the absolute path of the configuration root when
    /// `--root` was given (Debug builds only).
    var target: @Sendable (_ configRoot: String?) -> DaemonListener.Target
    /// Called once the listener is open; tests connect through its endpoint.
    var ready: @Sendable (DaemonListener) -> Void
    /// The longest a stop may take, from the first signal to the end (M3).
    var stopDeadline: Duration = .seconds(15)
    /// Starts to watch for a signal during the stop. A signal then forces the exit. Returns the
    /// call that stops the watching. The default watches nothing, so a test never changes the
    /// signals of its own process.
    var stopSignals:
        @Sendable (_ onSignal: @escaping @Sendable () -> Void) -> @Sendable () -> Void = { _ in {} }

    static let live = ServeEnvironment(
        makeServices: LiveServeServices.make,
        policy: { () throws(AviaryError) -> PeerPolicy in
            try PeerPolicy.forThisBuild(teamIdentifier: ServeBuild.teamIdentifier)
        },
        target: { root in
            #if DEBUG
                // The CLI hashes the standardized path too, so both ends get one name.
                if let root {
                    let path = URL(fileURLWithPath: root).standardized.path
                    return .machService(ServiceName.debug(root: path))
                }
            #endif
            return .machService(ServiceName.release)
        },
        ready: { _ in },
        stopDeadline: .seconds(15),
        stopSignals: { onSignal in
            // `main.swift` already ignores these signals; a second source sees them as well.
            let sources = [SIGINT, SIGTERM].map { number -> any DispatchSourceSignal in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                source.setEventHandler { onSignal() }
                source.resume()
                return source
            }
            return { for source in sources { source.cancel() } }
        })
}

enum ServeBuild {
    /// Spec is silent: where the team identifier comes from. The CLI reads the same Info.plist
    /// key; without it a Release build refuses to listen (R4).
    static var teamIdentifier: String {
        Bundle.main.object(forInfoDictionaryKey: "AviaryTeamIdentifier") as? String ?? ""
    }

    /// The network a run VM really has in this build (R6).
    static var network: RunBanner.Network {
        RunBanner.Network.thisBuild
    }
}

/// Set once the daemon begins to stop. New runs are refused from then on. It also counts the
/// `startRun` calls that are still inside the coordinator, so the stop can wait for them (M3).
final class ServeState: Sendable {
    private struct Values {
        var stopping = false
        var starts = 0
    }
    private let values = Mutex(Values())

    var isStopping: Bool { values.withLock { $0.stopping } }

    var startsInFlight: Int { values.withLock { $0.starts } }

    func beginStop() { values.withLock { $0.stopping = true } }

    /// Counts a start, unless the daemon is stopping. The check and the count are one step, so a
    /// start is either refused or seen by the stop.
    func beginStart() -> Bool {
        values.withLock { values in
            guard !values.stopping else { return false }
            values.starts += 1
            return true
        }
    }

    func endStart() { values.withLock { $0.starts = max(0, $0.starts - 1) } }
}
