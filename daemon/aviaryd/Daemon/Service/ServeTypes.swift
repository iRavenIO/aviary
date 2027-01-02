import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTelemetry
import Foundation
import Synchronization

// The seams of `aviaryd serve`. The command, the API and the tests meet at
// these types, so a test can pass fakes for everything that would start a VM.

/// What the API needs from the run coordinator. `RunCoordinator` conforms.
protocol RunControlling: Sendable {
    func start(
        _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
    ) async throws(AviaryError) -> RunLaunch
    /// Attaches one more terminal to a Running run and returns the client's end.
    func attach(_ id: RunID) async throws(AviaryError) -> FileHandle
    /// Opens one shell terminal in a Running run's VM and returns the client's end.
    func openShell(_ id: RunID, rows: Int, columns: Int) async throws(AviaryError) -> FileHandle
    /// Opens one connection to the SSH gate of a Running run's VM.
    func openSSH(_ id: RunID) async throws(AviaryError) -> any GuestConnection
    /// Opens one connection to the SSH gate of the user's Desktop run, which it starts when none
    /// is Running.
    func openDesktopSSH() async throws(AviaryError) -> any GuestConnection
    /// Stops a run as Interrupted and returns when it has ended.
    func stop(_ id: RunID) async throws(AviaryError)
    /// Puts a Running run on standby at once.
    func pause(_ id: RunID) async throws(AviaryError)
    /// True while run `id` is on standby.
    func isStandby(_ id: RunID) async -> Bool
    /// Why a Paused run is paused; nil for a run that is not, and when it is not known.
    func pauseReason(_ id: RunID) async -> RunPauseReason?
    /// The live mode the agent's hook reported and the mode a live set
    /// waits for; both nil for a run that is not live.
    func livePermissionMode(_ id: RunID) async -> (
        reported: AgentLiveMode?, asked: AgentLiveMode?
    )
    /// shift+tab presses toward `target`; the mode asked for, or the
    /// plain reason nothing was typed.
    func setLivePermissionMode(_ id: RunID, _ target: AgentLiveMode) async -> (
        asked: AgentLiveMode?, refusal: String?
    )
    /// For each ended run of `runs`, the message a resume would be refused with
    /// now. Runs that can be resumed, or whose answer is unknown, are left out.
    func resumeRefusals(_ runs: [Run]) async -> [RunID: String]
    /// The context entries of a Running run, each with the guest's listing.
    func contextFiles(runId id: RunID) async throws(AviaryError) -> ContextFilesReply
    /// The start of one file of a context entry of a Running run.
    func readContextFile(
        runId id: RunID, entry: String, index: Int
    ) async throws(AviaryError) -> ContextFileReply
    /// The runs that have not ended.
    var activeRuns: [RunID] { get async }
    /// Marks the runs a dead daemon left as Interrupted. Returns them.
    func recover() async throws(AviaryError) -> [RunID]
    /// A run was deleted: its own browser data scope goes too.
    func runDeleted(_ id: RunID) async
    /// `id` is about to be deleted; its row is still there. A delete that is then refused is
    /// not an error.
    func willDelete(_ id: RunID) async
    /// Writes an end the store did not take again; throws when it still cannot be written.
    func settleEnd(_ id: RunID) async throws(AviaryError)
    /// Starts the runs marked to keep running that wait for a restart. Returns at once.
    func restartKept() async
    /// The daemon is stopping: no further run comes back.
    func stopRestarts() async
    /// Returns when no restart is under way.
    func restartsEnded() async
    /// The daemon's own stop of a run, which leaves the mark of a kept run. `stop` is the
    /// person's and takes it off.
    func stopForShutdown(_ id: RunID) async throws(AviaryError)
    /// The stop of a run whose client went away before it had the reply: no person asked for it.
    func stopForLostClient(_ id: RunID) async throws(AviaryError)
}

extension RunControlling {
    /// A run control that keeps no run running.
    func restartKept() async {}
    func stopRestarts() async {}
    func restartsEnded() async {}
    func stopForShutdown(_ id: RunID) async throws(AviaryError) { try await stop(id) }
    func stopForLostClient(_ id: RunID) async throws(AviaryError) { try await stop(id) }

    /// A run control with no browser data has nothing to remove.
    func runDeleted(_ id: RunID) async {}
    func willDelete(_ id: RunID) async {}
    func settleEnd(_ id: RunID) async throws(AviaryError) {}

    /// A run control with no standby refuses a Pause.
    func pause(_ id: RunID) async throws(AviaryError) {
        throw AviaryError(.invalidState, message: "The run \(id.rawValue) cannot be paused.")
    }

    func isStandby(_ id: RunID) async -> Bool { false }

    /// A run control that cannot tell refuses no resume ahead; the start still checks.
    func resumeRefusals(_ runs: [Run]) async -> [RunID: String] { [:] }
    func pauseReason(_ id: RunID) async -> RunPauseReason? { nil }

    /// A run control with no reports knows no live mode.
    func livePermissionMode(_ id: RunID) async -> (
        reported: AgentLiveMode?, asked: AgentLiveMode?
    ) { (nil, nil) }

    /// A run control that cannot type never types.
    func setLivePermissionMode(_ id: RunID, _ target: AgentLiveMode) async -> (
        asked: AgentLiveMode?, refusal: String?
    ) { (nil, "The run cannot take the keys, so the setting applies at the next start.") }

    /// A run control without context files reads none.
    func contextFiles(runId id: RunID) async throws(AviaryError) -> ContextFilesReply {
        throw AviaryError(.invalidState, message: "The run's context files cannot be read.")
    }

    func readContextFile(
        runId id: RunID, entry: String, index: Int
    ) async throws(AviaryError) -> ContextFileReply {
        throw AviaryError(.invalidState, message: "The run's context files cannot be read.")
    }

    /// A run control with no shells refuses one.
    func openShell(
        _ id: RunID, rows: Int, columns: Int
    ) async throws(AviaryError) -> FileHandle {
        throw AviaryError(
            .invalidState, message: "The run \(id.rawValue) cannot open shell terminals.")
    }

    /// A run control with no Desktop run refuses a connection.
    func openDesktopSSH() async throws(AviaryError) -> any GuestConnection {
        throw AviaryError(.invalidState, message: "This build has no Desktop run.")
    }

    /// A run control with no SSH gate refuses a connection.
    func openSSH(_ id: RunID) async throws(AviaryError) -> any GuestConnection {
        throw AviaryError(
            .invalidState, message: "The run \(id.rawValue) has no SSH gate.")
    }
}

extension RunCoordinator: RunControlling {}

/// Reads the stored runs for `listRuns` and `getRun`.
protocol RunReading: Sendable {
    func list(_ filter: RunListRequest) async throws(AviaryError) -> [Run]
    func get(_ id: RunID) async throws(AviaryError) -> Run?
}

/// What the API needs for the image methods. `DaemonAPI` has checked every
/// argument before it calls one of these: the paths are absolute, the ids bounded, the build id
/// of the form `build_<ULID>`, the offset 0 or more.
protocol ImageBuilding: Sendable {
    func status(_ request: ImageRequest) async throws(AviaryError) -> ImageStatusReply
    /// Queues a manual build of a project's image, or joins the one queued or running.
    func buildImage(_ request: ImageRequest) async throws(AviaryError) -> BuildStartReply
    /// Queues a build of a base image, or joins the one queued or running.
    func buildBase(_ request: BuildBaseRequest) async throws(AviaryError) -> BuildStartReply
    /// Asks a queued or running build to stop. `notFound` for an unknown build.
    func cancel(_ id: BuildID) async throws(AviaryError) -> BuildSummary
    func list(_ filter: BuildListRequest) async throws(AviaryError) -> [BuildSummary]
    /// At most `maxBytes` of the log from `offset`. `notFound` for an unknown build.
    func readLog(_ id: BuildID, offset: Int, maxBytes: Int) async throws(AviaryError)
        -> BuildLogChunk
}

/// The image methods before they are wired to the build queue: each one answers
/// that it is not available.
struct UnavailableImageBuilds: ImageBuilding {
    static var error: AviaryError {
        AviaryError(
            .invalidState,
            message: "Image builds through the Aviary daemon are not available in this build.")
    }

    func status(_ request: ImageRequest) async throws(AviaryError) -> ImageStatusReply {
        throw Self.error
    }

    func buildImage(_ request: ImageRequest) async throws(AviaryError) -> BuildStartReply {
        throw Self.error
    }

    func buildBase(_ request: BuildBaseRequest) async throws(AviaryError) -> BuildStartReply {
        throw Self.error
    }

    func cancel(_ id: BuildID) async throws(AviaryError) -> BuildSummary { throw Self.error }

    func list(_ filter: BuildListRequest) async throws(AviaryError) -> [BuildSummary] {
        throw Self.error
    }

    func readLog(_ id: BuildID, offset: Int, maxBytes: Int) async throws(AviaryError)
        -> BuildLogChunk
    { throw Self.error }
}

/// The golden image calls. `DaemonAPI` has checked every argument
/// again before it calls one of these: the root and the agent id have their form, the ids are
/// of their kind, the tag and the choice are valid, the shell size is in its limits. The service
/// resolves the root to a registered project (a symlink and an unknown folder are refused) and
/// refuses an agent it does not know.
protocol GoldenImageManaging: Sendable {
    func list(projectRoot: String?, agentId: String?) async throws(AviaryError)
        -> [CustomImageSummary]
    func startSession(_ request: StartImageSessionRequest) async throws(AviaryError)
        -> ImageSessionStarted
    func sessionStatus(_ id: BuildID) async throws(AviaryError) -> ImageSessionStatusReply
    func openSessionShell(_ id: BuildID, rows: Int, columns: Int) async throws(AviaryError)
        -> FileHandle
    func create(_ request: CreateCustomImageRequest) async throws(AviaryError)
        -> CreateCustomImageReply
    func cancelSession(_ id: BuildID) async throws(AviaryError)
    func renameTag(_ id: CustomImageID, to tag: CustomImageTag?) async throws(AviaryError)
    func delete(_ id: CustomImageID) async throws(AviaryError)
    func setChoice(_ request: SetCustomImageChoiceRequest) async throws(AviaryError)
}

/// The golden image calls before they are wired: each one answers that it is not available.
struct UnavailableGoldenImages: GoldenImageManaging {
    static var error: AviaryError {
        AviaryError(
            .invalidState, message: "Golden images are not available in this build of Aviary.")
    }

    func list(projectRoot: String?, agentId: String?) async throws(AviaryError)
        -> [CustomImageSummary]
    { throw Self.error }
    func startSession(_ request: StartImageSessionRequest) async throws(AviaryError)
        -> ImageSessionStarted
    { throw Self.error }
    func sessionStatus(_ id: BuildID) async throws(AviaryError) -> ImageSessionStatusReply {
        throw Self.error
    }
    func openSessionShell(_ id: BuildID, rows: Int, columns: Int) async throws(AviaryError)
        -> FileHandle
    { throw Self.error }
    func create(_ request: CreateCustomImageRequest) async throws(AviaryError)
        -> CreateCustomImageReply
    { throw Self.error }
    func cancelSession(_ id: BuildID) async throws(AviaryError) { throw Self.error }
    func renameTag(_ id: CustomImageID, to tag: CustomImageTag?) async throws(AviaryError) {
        throw Self.error
    }
    func delete(_ id: CustomImageID) async throws(AviaryError) { throw Self.error }
    func setChoice(_ request: SetCustomImageChoiceRequest) async throws(AviaryError) {
        throw Self.error
    }
}

/// The credential methods. `DaemonAPI` has checked every argument before it calls
/// one of these: the slot name, the label, the kind, the hosts and the placeholder prefix are
/// valid, and the secret is already a `Secret`.
protocol CredentialManaging: Sendable {
    func set(_ credential: CheckedCredential, secret: Secret) async throws(AviaryError)
        -> CredentialSummary
    func remove(_ slot: SlotName) async throws(AviaryError)
    func list() async throws(AviaryError) -> [CredentialSummary]
}

/// A `setCredential` request after the checks at the XPC boundary.
struct CheckedCredential: Sendable, Equatable {
    var slot: SlotName
    var label: String
    var kind: CredentialKind
    var hosts: [String]
    var placeholderPrefix: String
    var use: KeyUse?
}

/// The credential methods before they are wired: each one answers that it is not available.
struct UnavailableCredentials: CredentialManaging {
    static var error: AviaryError {
        AviaryError(
            .invalidState, message: "Credentials are not available in this build of Aviary.")
    }

    func set(_ credential: CheckedCredential, secret: Secret) async throws(AviaryError)
        -> CredentialSummary
    { throw Self.error }

    func remove(_ slot: SlotName) async throws(AviaryError) { throw Self.error }

    func list() async throws(AviaryError) -> [CredentialSummary] { throw Self.error }
}

/// Allow. `DaemonAPI` has checked the rule
/// (`AllowRules.gatewayRule`) and that the run is Running before it calls this.
protocol AllowRuleAdding: Sendable {
    /// Writes `written` to the run's project file and pushes `rule` to the run's gateway.
    func add(_ rule: GatewayRule, written: ConfigRule, run: Run) async throws(AviaryError)
        -> AllowRuleReply
    /// Takes the rule `ruleId` out of the run's gateway and project file.
    /// `DaemonAPI` has checked the form of the id and that the run is Running.
    func remove(ruleId: String, run: Run) async throws(AviaryError) -> RemoveRuleReply
    /// What the run may do, for a live or an ended run.
    func policy(run: Run) async throws(AviaryError) -> RunPolicyReply
    /// Switches the network mode of a live run, for the run only. `DaemonAPI`
    /// has checked that the run is Running.
    func setNetworkMode(_ mode: NetworkMode, run: Run) async throws(AviaryError)
        -> SetNetworkModeReply
    /// The run's network mode now: the live gateway's mode, else the mode of
    /// the last switch, else the mode the run started with. It never fails.
    func networkMode(run: Run) async -> NetworkMode
    /// Saves the agent's permission setting in the run's project file.
    func setAgentPermissions(_ mode: AgentPermissionMode, run: Run) async throws(AviaryError)
        -> SetAgentPermissionsReply
    /// The rows of the run's Settings tab.
    func runSettings(run: Run) async throws(AviaryError) -> RunSettingsReply
    /// Saves one key of `RunSettingKey.savable` in the run's project file. The
    /// request is the client's, unchecked: the service checks every part of it.
    func setProjectSetting(_ request: SetProjectSettingRequest, run: Run) async throws(AviaryError)
        -> SetProjectSettingReply
}

extension AllowRuleAdding {
    /// The run's network mode now. A service without a gateway knows only the
    /// mode the run started with.
    func networkMode(run: Run) async -> NetworkMode { run.networkMode }

    /// A service without settings answers that they are not available.
    func runSettings(run: Run) async throws(AviaryError) -> RunSettingsReply {
        throw UnavailableAllow.settingsError
    }

    func setProjectSetting(_ request: SetProjectSettingRequest, run: Run) async throws(AviaryError)
        -> SetProjectSettingReply
    {
        throw UnavailableAllow.settingsError
    }
}

/// Allow before it is wired: it answers that it is not available.
struct UnavailableAllow: AllowRuleAdding {
    func add(_ rule: GatewayRule, written: ConfigRule, run: Run) async throws(AviaryError)
        -> AllowRuleReply
    {
        throw Self.error
    }

    func remove(ruleId: String, run: Run) async throws(AviaryError) -> RemoveRuleReply {
        throw Self.error
    }

    func policy(run: Run) async throws(AviaryError) -> RunPolicyReply { throw Self.error }

    func setNetworkMode(_ mode: NetworkMode, run: Run) async throws(AviaryError)
        -> SetNetworkModeReply
    {
        throw Self.error
    }

    func setAgentPermissions(_ mode: AgentPermissionMode, run: Run) async throws(AviaryError)
        -> SetAgentPermissionsReply
    {
        throw Self.error
    }

    static var error: AviaryError {
        AviaryError(.invalidState, message: "Allow is not available in this build of Aviary.")
    }

    static var settingsError: AviaryError {
        AviaryError(
            .invalidState, message: "Run settings are not available in this build of Aviary.")
    }
}

/// The Changes methods. `DaemonAPI` has checked the size and form of every id and
/// path before it calls these; the service checks each id against the database and that it
/// belongs to the request's run.
protocol ChangeManaging: Sendable {
    func changeSets(run: RunID) async throws(AviaryError) -> [ChangeSetSummary]
    func changeSet(_ request: ChangeSetRequest) async throws(AviaryError) -> ChangeSetPage
    func apply(_ request: ApplyChangesRequest) async throws(AviaryError) -> ApplyResult
    func discard(_ request: ChangeSetRef) async throws(AviaryError) -> ChangeSetSummary
    func undo(_ request: ApplyRef) async throws(AviaryError) -> ApplyResult
    func fileDiff(_ request: FileDiffRequest) async throws(AviaryError) -> FileDiffReply
    func resumeApply(_ request: ResumeApplyRequest) async throws(AviaryError) -> ApplyResult
    func fileHistory(_ request: FileHistoryRequest) async throws(AviaryError) -> FileHistoryReply
    func fileVersionDiff(_ request: FileVersionDiffRequest) async throws(AviaryError)
        -> FileDiffReply
    func deleteRun(_ request: DeleteRunRequest) async throws(AviaryError) -> DeleteRunReply
    func runDiskUse(_ run: RunID) async throws(AviaryError) -> RunDiskUseReply
}

/// The Changes methods before they are wired: each one answers that it is not available.
struct UnavailableChanges: ChangeManaging {
    static var error: AviaryError {
        AviaryError(.invalidState, message: "Changes are not available in this build of Aviary.")
    }

    func changeSets(run: RunID) async throws(AviaryError) -> [ChangeSetSummary] {
        throw Self.error
    }
    func changeSet(_ request: ChangeSetRequest) async throws(AviaryError) -> ChangeSetPage {
        throw Self.error
    }
    func apply(_ request: ApplyChangesRequest) async throws(AviaryError) -> ApplyResult {
        throw Self.error
    }
    func discard(_ request: ChangeSetRef) async throws(AviaryError) -> ChangeSetSummary {
        throw Self.error
    }
    func undo(_ request: ApplyRef) async throws(AviaryError) -> ApplyResult { throw Self.error }
    func fileDiff(_ request: FileDiffRequest) async throws(AviaryError) -> FileDiffReply {
        throw Self.error
    }
    func resumeApply(_ request: ResumeApplyRequest) async throws(AviaryError) -> ApplyResult {
        throw Self.error
    }
    func fileHistory(_ request: FileHistoryRequest) async throws(AviaryError) -> FileHistoryReply {
        throw Self.error
    }
    func fileVersionDiff(_ request: FileVersionDiffRequest) async throws(AviaryError)
        -> FileDiffReply
    {
        throw Self.error
    }
    func deleteRun(_ request: DeleteRunRequest) async throws(AviaryError) -> DeleteRunReply {
        throw Self.error
    }
    func runDiskUse(_ run: RunID) async throws(AviaryError) -> RunDiskUseReply {
        throw Self.error
    }
}

/// The Events methods. `DaemonAPI` has checked the request and
/// the run id (`EventRequests`); the service answers `notFound` for a run that has no row.
protocol EventReading: Sendable {
    func events(_ request: EventsRequest, run: RunID) async throws(AviaryError) -> EventsPage
    func networkCoverage(run: RunID) async throws(AviaryError) -> NetworkCoverage
    func eventBlob(_ request: EventBlobRequest, run: RunID) async throws(AviaryError)
        -> EventBlobReply
    /// One page of the events of all runs. `DaemonAPI`
    /// has checked the request's fields; the store checks the cursor. Read only.
    func allEvents(_ request: AllEventsRequest) async throws(AviaryError) -> AllEventsPage
    /// One page of host rows. `DaemonAPI` has checked the
    /// request's fields; the store checks the cursor. Read only.
    func networkHosts(_ request: NetworkHostsRequest) async throws(AviaryError)
        -> NetworkHostsPage
}

extension EventReading {
    func allEvents(_ request: AllEventsRequest) async throws(AviaryError) -> AllEventsPage {
        throw UnavailableEvents.error
    }

    func networkHosts(_ request: NetworkHostsRequest) async throws(AviaryError)
        -> NetworkHostsPage
    {
        throw UnavailableEvents.error
    }
}

/// The Events methods before they are wired: each one answers that it is not available.
struct UnavailableEvents: EventReading {
    static var error: AviaryError {
        AviaryError(.invalidState, message: "Events are not available in this build of Aviary.")
    }

    func events(_ request: EventsRequest, run: RunID) async throws(AviaryError) -> EventsPage {
        throw Self.error
    }
    func networkCoverage(run: RunID) async throws(AviaryError) -> NetworkCoverage {
        throw Self.error
    }
    func eventBlob(_ request: EventBlobRequest, run: RunID) async throws(AviaryError)
        -> EventBlobReply
    {
        throw Self.error
    }
}

/// Takes the Mac's version of one file changed on both sides. The
/// implementation checks that the run is active and that `path` is in the run's current
/// conflicts, then runs the writer with `force` for that one path. `DaemonAPI` has checked the
/// path's form.
protocol MacSyncServing: Sendable {
    func takeMacVersion(run: RunID, path: String) async throws(AviaryError)
}

/// The Mac sync before it is wired: every call answers that it is not available.
struct UnavailableMacSync: MacSyncServing {
    func takeMacVersion(run: RunID, path: String) async throws(AviaryError) {
        throw AviaryError(
            .invalidState, message: "Taking the Mac's version is not available in this build.")
    }
}

/// What `serve` runs on, once the data folder is locked.
struct ServeServices: Sendable {
    var runs: any RunControlling
    var reader: any RunReading
    var config: ConfigStore
    /// Reads the policy now and writes an installation-log entry when its
    /// digest (or its absence) differs from the last one recorded. Called at the daemon's start
    /// and after each saved configuration file. The default does nothing.
    var recordPolicy: @Sendable () async -> Void = {}
    /// The server's policy (ADR 0015); nil where no daemon keeps one.
    var serverPolicy: ServerPolicyStore?
    /// The policy in force now, for a call that names no run (the sign-in ways
    /// offered). The default is none.
    var currentPolicy: @Sendable () -> PolicyDocument? = { nil }
    /// The person's Resume of a failed log with no run: nil, or why it still fails.
    var resumeLog: @Sendable () async -> String? = { nil }
    /// The feature switches a feature's call is checked against: for
    /// a call that names a living run, the switches that run started with;
    /// else those of the effective Global configuration read now. The default has every
    /// feature on.
    var featureSwitches: @Sendable (_ run: RunID?) async -> FeatureSwitches = { _ in .allOn }
    /// The path of the person's private SSH key, made when missing. The
    /// default answers "not available".
    var sshKeyPath: @Sendable () throws(AviaryError) -> String = {
        throw AviaryError(.internal, message: "The SSH key is not available.")
    }
    /// The Desktop run's folders and the person's own list. The default
    /// answers "not available".
    var desktopRoots: @Sendable () async throws(AviaryError) -> DesktopRootsReply = {
        throw AviaryError(.invalidState, message: "This build has no Desktop run.")
    }
    /// Saves the person's list of folders for the Desktop run.
    var setDesktopRoots: @Sendable ([String]) async throws(AviaryError) -> DesktopRootsReply = {
        _ in
        throw AviaryError(.invalidState, message: "This build has no Desktop run.")
    }
    /// Takes one folder out of the Desktop run's always-writable list.
    var removeDesktopWritable: @Sendable (String) async throws(AviaryError) -> DesktopRootsReply = {
        _ in
        throw AviaryError(.invalidState, message: "This build has no Desktop run.")
    }
    /// `effectiveConfig(projectId, agentId)` as the JSON of the effective configuration.
    var effectiveConfig:
        @Sendable (_ projectId: String, _ agentId: String) async throws(AviaryError)
            -> Data
    /// The folder `runs/<run-id>/workspace/` when it exists, for the summary of a run.
    var outputFolder: @Sendable (_ run: RunID) -> String? = { _ in nil }
    /// The notes about a run's saved agent state, for `getRun`.
    var notes: @Sendable (_ run: RunID) async -> [String] = { _ in [] }
    /// Whether a run's Stop has begun or its end work is in progress, for `getRun`.
    var ending: @Sendable (_ run: RunID) async -> Bool = { _ in false }
    /// What Sift left out in a run, for `getRun`. Nil: no part.
    var sift: @Sendable (_ run: Run) async -> RunSiftSummary? = { _ in nil }
    /// Stores the cleaned title and the pin of a run. `title` is written as given.
    var setRunLabel:
        @Sendable (_ run: RunID, _ title: String??, _ pinned: Bool?) async throws(AviaryError)
            -> Void = { _, _, _ in
                throw AviaryError(.internal, message: "Run labels are not available.")
            }
    /// Marks a live run to stay up, or takes the mark off. The default answers
    /// "not available".
    var setKeepRunning:
        @Sendable (_ run: Run, _ request: SetKeepRunningRequest) async throws(AviaryError)
            -> Void = { _, _ in
                throw AviaryError(.internal, message: "Keep running is not available.")
            }
    /// Copies files into the inbox of a Running run and returns their guest paths.
    /// The default answers "not available".
    var importFiles:
        @Sendable (_ run: RunID, _ files: [RunFileInbox.File]) async throws(AviaryError)
            -> [String] = { _, _ in
                throw AviaryError(.internal, message: "Giving files to a run is not available.")
            }
    /// The image settings of the Global configuration, read once per `listImages`,
    /// or nil when the configuration does not load. The default is the keys' own defaults.
    var globalImageSettings: @Sendable () async -> ImageSettings? = { ImageSettings() }
    /// The rows of `listImages`, with the age limit of `globalImageSettings`. The default lists
    /// nothing.
    var listImages: @Sendable (_ maxAgeDays: Int) async throws(AviaryError) -> [ImageSummary] = {
        _ in []
    }
    /// The image builds. The default answers "not available".
    var images: any ImageBuilding = UnavailableImageBuilds()
    /// The golden image calls. The default answers "not available".
    var goldenImages: any GoldenImageManaging = UnavailableGoldenImages()
    /// The credentials block of an agent's definition, or nil for an agent
    /// whose definition does not exist. The default knows no agent.
    var agentCredentials: @Sendable (_ agentId: String) -> [RunAgentCredential]? = { _ in nil }
    /// The model gateway of the Global settings and the policy, or nil.
    var modelGateway: @Sendable () -> RunModelGateway? = { nil }
    /// The credential slots. The default answers "not available".
    var credentials: any CredentialManaging = UnavailableCredentials()
    /// The links. The default reads nothing.
    var hostKeychain: HostKeychainLinks = .refusing()
    /// The sign-in files. The default reads an empty home folder.
    var hostFiles = RunHostFile.Reader(home: "/var/empty", owner: getuid())
    /// Allow. The default answers "not available".
    var allow: any AllowRuleAdding = UnavailableAllow()
    /// The open access requests and their answers. The default knows none.
    var accessRequests: any AccessRequestServing = NoAccessRequests()
    /// Takes the Mac's version of a conflicting file.
    var macSync: any MacSyncServing = UnavailableMacSync()
    /// The container calls. The default answers "not available".
    var containers: any ContainerServing = UnavailableContainers()
    /// The agent browser calls. The default answers "not available".
    var browser: any BrowserServing = UnavailableBrowser()
    /// The MCP calls. The default answers "not available".
    var mcp: any McpServing = UnavailableMcp()
    /// The per-run tool choice. The default answers "not available".
    var runTools: any RunToolsServing = UnavailableRunTools()
    /// `aviary log reseal`. The default answers "not available".
    var logSeals: any LogSealServing = UnavailableLogSeals()
    /// The SSH key of the runs. The default answers "not available".
    var sshKey: any SSHKeyServing = UnavailableSSHKey()
    /// The lock before the actions that need a password. The default answers "not available".
    var actionLock: any ActionLockServing = UnavailableActionLock()
    /// The memory calls. The default answers "not available".
    var memory: any MemoryServing = UnavailableMemory()
    /// The Changes methods. The default answers "not available".
    var changes: any ChangeManaging = UnavailableChanges()
    /// The runs on clusters. Nil: this daemon knows none, and every run is on this Mac.
    var cluster: (any ClusterServing)?
    /// The Events methods. The default answers "not available".
    var events: any EventReading = UnavailableEvents()
    /// Before the runs are recovered: removes the capture spool files a stopped daemon left
    /// (no part is ever resumed). The `batch` loss of each crash-left run
    /// is written by the recovery's own move. The default does nothing.
    var removeSpools: @Sendable () async -> Void = {}
    /// Marks the builds a dead daemon left running as failed. Returns their ids.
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
    /// The `--app-contents` folder when it was given; nil otherwise (no app to open).
    var appContents: URL?
    /// The administrator's policy file, or nil in a test.
    var systemPolicyPath: String? = nil
    /// The store of the server's policy (ADR 0015), the one the startup read; nil in a test.
    var serverPolicy: ServerPolicyStore? = nil
    /// The administrator's `managed.yaml`, or nil in a test.
    var managedPath: String? = nil
}

typealias ServeServicesFactory =
    @Sendable (ServeSetup) async throws(AviaryError) -> ServeServices

/// What `serve` reads from outside its arguments. The live value is for a real aviaryd.
struct ServeEnvironment: Sendable {
    var makeServices: ServeServicesFactory
    /// The check of the peer, for every connection.
    var policy: @Sendable () throws(AviaryError) -> PeerPolicy
    /// Where to listen. The argument is the absolute path of the configuration root when
    /// `--root` was given (Debug builds only).
    var target: @Sendable (_ configRoot: String?) -> DaemonListener.Target
    /// Called once the listener is open; tests connect through its endpoint.
    var ready: @Sendable (DaemonListener) -> Void
    /// The longest a stop may take, from the first signal to the end.
    var stopDeadline: Duration = .seconds(15)
    /// Starts to watch for a signal during the stop. A signal then forces the exit. Returns the
    /// call that stops the watching. The default watches nothing, so a test never changes the
    /// signals of its own process.
    var stopSignals:
        @Sendable (_ onSignal: @escaping @Sendable () -> Void) -> @Sendable () -> Void = { _ in {} }

    static let live = ServeEnvironment(
        makeServices: LiveServeServices.make,
        policy: { () throws(AviaryError) -> PeerPolicy in
            try PeerPolicy.forThisProgram()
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
    /// The network a run VM really has in this build.
    static var network: RunBanner.Network {
        RunBanner.Network.thisBuild
    }
}

/// Set once the daemon begins to stop. New runs are refused from then on. It also counts the
/// `startRun` calls that are still inside the coordinator, so the stop can wait for them.
final class ServeState: Sendable {
    private struct Values {
        var stopping = false
        var starts = 0
    }
    private let values = Mutex(Values())

    /// The start-up gate. Open unless the serve command closed it.
    let gate: StartGate

    init(gate: StartGate = StartGate()) { self.gate = gate }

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

/// The MCP calls: the list of the Mac's MCP servers with their ways,
/// and the write of one server's way.
protocol McpServing: Sendable {
    func servers(_ request: McpServersRequest) async throws(AviaryError) -> McpServersReply
    func setWay(_ request: SetMcpServerWayRequest) async throws(AviaryError)
}

/// The per-run tool choice.
protocol RunToolsServing: Sendable {
    /// Reads the run's choice, or saves `request.disabledMcp` when it is set. A save is
    /// refused for a run that has ended, and for a run that does not exist.
    func apply(_ request: RunToolsRequest) async throws(AviaryError) -> RunToolsReply
}

/// The tool choice when the daemon has none.
struct UnavailableRunTools: RunToolsServing {
    func apply(_ request: RunToolsRequest) async throws(AviaryError) -> RunToolsReply {
        throw AviaryError(
            .invalidState, message: "This version of Aviary cannot switch tools yet.")
    }
}

/// The MCP calls when the daemon has none.
struct UnavailableMcp: McpServing {
    static let error = AviaryError(
        .invalidState, message: "This version of Aviary cannot manage MCP servers yet.")

    func servers(_ request: McpServersRequest) async throws(AviaryError) -> McpServersReply {
        throw Self.error
    }

    func setWay(_ request: SetMcpServerWayRequest) async throws(AviaryError) {
        throw Self.error
    }
}

/// The memory calls: the Memory page, links and proposals.
protocol MemoryServing: Sendable {
    func overview(_ request: MemoryOverviewRequest) async throws(AviaryError) -> MemoryOverviewReply
    func readFile(_ request: ReadMemoryFileRequest) async throws(AviaryError) -> MemoryFileReply
    func links(_ request: MemoryLinksRequest) async throws(AviaryError) -> MemoryLinksReply
    func setLink(_ request: SetMemoryLinkRequest) async throws(AviaryError) -> MemoryLinkDone
    func proposals(_ request: MemoryProposalsRequest) async throws(AviaryError)
        -> MemoryProposalsReply
    func decide(_ request: DecideMemoryProposalRequest) async throws(AviaryError)
        -> MemoryProposalDone
    /// The memory files of one run's saved agent state.
    func runMemory(_ run: RunID) async throws(AviaryError) -> RunMemoryReply
}

extension MemoryServing {
    func runMemory(_ run: RunID) async throws(AviaryError) -> RunMemoryReply {
        throw AviaryError(
            .invalidState, message: "This version of Aviary cannot show memory yet.")
    }
}

/// The memory calls when the daemon has none.
struct UnavailableMemory: MemoryServing {
    static let error = AviaryError(
        .invalidState, message: "This version of Aviary cannot show memory yet.")

    func overview(_ request: MemoryOverviewRequest) async throws(AviaryError) -> MemoryOverviewReply
    {
        throw Self.error
    }

    func readFile(_ request: ReadMemoryFileRequest) async throws(AviaryError) -> MemoryFileReply {
        throw Self.error
    }

    func links(_ request: MemoryLinksRequest) async throws(AviaryError) -> MemoryLinksReply {
        throw Self.error
    }

    func setLink(_ request: SetMemoryLinkRequest) async throws(AviaryError) -> MemoryLinkDone {
        throw Self.error
    }

    func proposals(_ request: MemoryProposalsRequest) async throws(AviaryError)
        -> MemoryProposalsReply
    {
        throw Self.error
    }

    func decide(_ request: DecideMemoryProposalRequest) async throws(AviaryError)
        -> MemoryProposalDone
    {
        throw Self.error
    }
}
