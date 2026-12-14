import AviaryKit
import Foundation
import Observation

/// What the model needs from the supervisor. `DaemonSupervisor` conforms; tests use a fake.
public protocol DaemonSupervising: Sendable {
    /// Registers the daemon and waits for `hello`.
    func start() async throws
    /// Boots the daemon out and refuses any later start.
    func shutdown() async throws
    /// What launchd says about the daemon's job. It only reads.
    func jobStatus() async -> DaemonJobStatus
}

extension DaemonSupervising {
    /// A supervisor that cannot ask launchd counts the job as gone, so the app gives up at once.
    public func jobStatus() async -> DaemonJobStatus { .notLoaded }
}

extension DaemonSupervisor: DaemonSupervising {}

/// The state of the background service as the pages show it.
public enum ServiceState: Sendable, Equatable {
    /// The app is registering the daemon, waiting for it or trying it again (`DaemonRetry`).
    case starting
    /// The daemon answers.
    case running(daemonVersion: String, protocolVersion: Int)
    /// The app gave up on the daemon (`DaemonRetry`); the text says why.
    case unreachable(String)
    /// The daemon was out while the app built the base image (ruling S8). Since ruling K2 the
    /// daemon builds the base itself and the app never sets this state; it stays because the
    /// setup steps and the Dashboard's service card still name it.
    case building

    /// Whether the daemon answers.
    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// Everything the pages show and every action they start (plan M6 task 4). It holds no view
/// code. Every side effect goes through an injected closure or protocol.
@MainActor @Observable
public final class AppModel {
    /// The confirmation text for Stop (ruling S11).
    /// Spec is silent: spec 5.19 gives no stop text in the plan's reading; this is the plan's own.
    public static let stopConfirmation =
        "Stop this run? The agent's process ends and the VM is deleted."

    /// The confirmation text for Delete (ruling E80): it cannot be undone and undecided
    /// changes go with the run.
    public static let deleteConfirmation =
        "This cannot be undone. The run's events, changes and output folder are deleted. "
        + "Changes that were not applied or discarded are lost. The project folder is not touched."

    /// The title of the Delete confirmation, naming the run by `name`.
    public static func deleteTitle(_ name: String) -> String { "Delete \u{201C}\(name)\u{201D}?" }

    // MARK: State

    /// The state of the background service.
    public private(set) var service: ServiceState = .starting
    /// The runs from the last good poll, as the daemon returned them.
    public private(set) var runs: [RunSummary] = []
    /// The images from the last good poll.
    public private(set) var images: [ImageSummary] = []
    /// The last 500 lines of the base image build the app follows.
    public private(set) var buildLog: [String] = []
    /// Whether the app follows a base image build that has not ended (ruling K2). It may have
    /// been started by the button, by the app by itself, by a run or by another client.
    public private(set) var isBuilding = false
    /// The base image build the app follows or followed last, as the daemon last reported it.
    public private(set) var baseBuild: BuildSummary?
    /// While a build the app started by itself runs: the state that made it start, missing or
    /// out of date. Nil otherwise.
    public private(set) var automaticBuildReason: BaseImageState?
    /// The daemon's sentence when it refused a base build (memory budget, disk rule) or when
    /// the build could not be followed. Nil otherwise.
    public private(set) var baseBuildError: String?
    /// The global `images.autoRebuild` from the last image list (ruling L8 of the wave 12 plan
    /// of M5). False until the first answer, so the app never builds by itself before it knows.
    public private(set) var autoRebuild = false
    /// A sentence about the last action that failed (stop, label, delete, resume), or nil.
    public private(set) var actionError: String? {
        didSet { AppLog.showed(actionError, on: "AppModel") }
    }
    /// The daemon's versions from the last `hello`.
    public private(set) var daemonInfo: DaemonInfo?
    /// Free bytes on the data folder's volume, or nil when unknown.
    public private(set) var freeDiskBytes: Int64?
    /// Whether `config.yaml` exists.
    public private(set) var configFileExists = false
    /// The run the Runs page shows in its detail pane.
    public var selectedRunID: String?
    /// The chip of the Runs page.
    public var filter: RunFilter = .all
    /// The search text of the Runs page.
    public var searchText = ""

    // MARK: Fixed values for the pages

    /// The command to type in a project folder, with `~` for the home folder.
    public let displayCommand: String
    /// The path of `config.yaml`.
    public let configFilePath: String
    /// The data folder's path.
    public let dataFolderPath: String
    /// The configuration root's path.
    public let configRootPath: String
    /// The app's version string.
    public let appVersion: String

    // MARK: Injected parts

    @ObservationIgnored private let supervisor: DaemonSupervising?
    @ObservationIgnored private let client: DaemonClient
    @ObservationIgnored private let diskFree: @Sendable () -> Int64?
    @ObservationIgnored private let fileExists: @Sendable (String) -> Bool
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async -> Void
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let runInterval: TimeInterval
    @ObservationIgnored private let imageEvery: Int
    /// The change calls, for the Review window; nil when the app has no daemon to ask.
    @ObservationIgnored public let changesClient: (any ChangesClient)?
    /// The change chips of the Runs list (test UX-4).
    public let changes: RunChangesModel
    /// The shell terminals of the runs (ruling J3), kept while the app runs.
    @ObservationIgnored public let shells: RunShells
    /// The Activity page over the steps of all runs (premium plan, task C2).
    public let activity: ActivityModel
    /// The Network page over the requests of all runs (premium plan, task C3).
    public let network: AllNetworkModel
    /// The golden images of the Images page (premium plan E6a).
    public let golden: GoldenImagesModel
    /// The open access requests (next version plan, C7).
    public let access: AccessRequestModel
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// When to give up on the daemon (owner's review of 6 December 2026).
    @ObservationIgnored private var retry = DaemonRetry()
    /// The pause before the next try while the daemon is away; nil uses the run interval.
    @ObservationIgnored private var retryDelay: TimeInterval?
    @ObservationIgnored private var buildTask: Task<Void, Never>?
    /// Set when a build the app started by itself failed or was refused: no other one starts
    /// by itself until the app starts again or the person presses the button (ruling K2).
    @ObservationIgnored private var automaticBuildFailed = false
    /// Set when a build the app started by itself succeeded: no other one starts by itself
    /// until the image list has said the base is up to date. Spec is silent: this keeps a
    /// daemon that still reports the base out of date after a good build from being asked
    /// again and again.
    @ObservationIgnored private var automaticBuildWaitsForCurrent = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var started = false
    /// A sentence that names another installed copy of Aviary, added to the unreachable message
    /// (see `OtherCopies`). Nil when there is none.
    @ObservationIgnored public var otherCopyNote: @Sendable () -> String? = { nil }

    /// Makes a model.
    /// - Parameters:
    ///   - supervisor: owns the daemon; nil when the roots were refused and nothing is registered.
    ///   - client: the four daemon calls.
    ///   - roots: the preview folders, or nil when refused.
    ///   - home: the home folder, for `~` in the shown command.
    ///   - appVersion: the app's version string.
    ///   - startupFailure: when set, the model starts unreachable with this text.
    ///   - diskFree: free bytes of the data folder's volume.
    ///   - fileExists: whether a path exists.
    ///   - sleep: the pause between polls.
    ///   - now: the clock.
    ///   - runInterval: seconds between run polls (2).
    ///   - imageInterval: seconds between image polls (10).
    public init(
        supervisor: DaemonSupervising?, client: DaemonClient, roots: PreviewRoots?, home: URL,
        appVersion: String, startupFailure: String? = nil,
        diskFree: @escaping @Sendable () -> Int64? = { nil },
        fileExists: @escaping @Sendable (String) -> Bool = {
            FileManager.default.fileExists(atPath: $0)
        },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = {
            try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        },
        now: @escaping @Sendable () -> Date = { Date() },
        runInterval: TimeInterval = 2, imageInterval: TimeInterval = 10,
        changesClient: (any ChangesClient)? = nil
    ) {
        self.supervisor = supervisor
        self.client = client
        self.changesClient = changesClient
        self.changes = RunChangesModel(client: changesClient)
        self.shells = RunShells(client: changesClient as? any ShellClient)
        self.activity = ActivityModel(client: changesClient as? any AllEventsClient, now: now)
        self.network = AllNetworkModel(client: changesClient as? any AllEventsClient, now: now)
        self.golden = GoldenImagesModel(client: changesClient as? any GoldenImagesClient)
        self.access = AccessRequestModel(client: changesClient as? any AccessRequestsClient)
        self.appVersion = appVersion
        self.diskFree = diskFree
        self.fileExists = fileExists
        self.sleep = sleep
        self.now = now
        self.runInterval = runInterval
        self.imageEvery = max(1, Int((imageInterval / runInterval).rounded()))
        if let roots {
            displayCommand = CommandWrapper.displayCommand(root: roots.configRoot, home: home)
            configFilePath = roots.configRoot.appendingPathComponent("config.yaml").path
            dataFolderPath = roots.dataRoot.path
            configRootPath = roots.configRoot.path
        } else {
            displayCommand = ""
            configFilePath = ""
            dataFolderPath = ""
            configRootPath = ""
        }
        if let startupFailure { service = .unreachable(startupFailure) }
        updateFiles()
    }

    // MARK: Live wiring

    /// Wires the live parts (ruling S5 to S7). When the roots are refused, or the wrapper cannot
    /// be written, the model starts unreachable with the reason and registers nothing.
    /// Spec is silent: a wrapper that cannot be written is treated like a refused root, because
    /// the Dashboard's command would not work.
    public static func live(
        bundle: Bundle, environment: [String: String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AppModel {
        let version =
            bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let contents = bundle.bundleURL.appendingPathComponent("Contents", isDirectory: true)
        // B2: from a disk image or a translocated copy the app registers no service and writes
        // nothing; Setup shows the sentence that asks to move it first.
        if InstallLocation.needsMove(bundlePath: bundle.bundleURL.path) {
            return refused(InstallLocation.dragSentence, home: home, version: version)
        }
        let roots: PreviewRoots
        do {
            roots = try PreviewRoots.resolve(environment: environment, home: home)
        } catch {
            let text = (error as? PreviewRoots.Refusal)?.message ?? ErrorText.plain(error)
            return refused(text, home: home, version: version)
        }
        do {
            try CommandWrapper.write(root: roots.configRoot, bundleContents: contents)
        } catch {
            return refused(
                "Could not write the command wrapper in \(roots.configRoot.path). "
                    + ErrorText.plain(error),
                home: home, version: version)
        }
        let client = LiveDaemonClient(serviceName: ServiceName.debug(root: roots.configRoot.path))
        let supervisor = DaemonSupervisor(
            roots: roots, bundleContents: contents,
            hello: { (try? await client.hello()) != nil })
        let data = roots.dataRoot
        let model = AppModel(
            supervisor: supervisor, client: client, roots: roots, home: home,
            appVersion: version, diskFree: { AppModel.availableBytes(at: data) },
            changesClient: client)
        let bundleURL = bundle.bundleURL
        let bundleId = bundle.bundleIdentifier ?? ""
        model.otherCopyNote = {
            let others = OtherCopies.find(
                thisBundle: bundleURL, bundleId: bundleId,
                candidates: OtherCopies.candidates(home: home),
                bundleIdentifier: OtherCopies.identifier(of:))
            return OtherCopies.sentence(thisBundle: bundleURL, others: others)
        }
        return model
    }

    private static func refused(_ text: String, home: URL, version: String) -> AppModel {
        AppModel(
            supervisor: nil, client: LiveDaemonClient(serviceName: ""), roots: nil, home: home,
            appVersion: version, startupFailure: text)
    }

    /// Free space for important usage on the volume of `url` or its nearest existing parent.
    nonisolated static func availableBytes(at url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" {
            probe = probe.deletingLastPathComponent()
        }
        let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    // MARK: Derived

    /// The runs in an active state, newest first.
    public var activeRuns: [RunSummary] {
        runs.filter { Formatting.isActive($0.state) }.sorted { Formatting.newestFirst($0, $1) }
    }

    /// The number of active runs.
    public var activeRunCount: Int { activeRuns.count }

    /// The runs of the Runs page: one per chain of resumes, its newest run (amendment C60),
    /// with the chip and the search applied to that run, newest first.
    public var visibleRuns: [RunSummary] {
        Formatting.visibleRuns(
            RunChains.group(runs).map(\.newest), filter: filter, search: searchText)
    }

    /// The chain of resumes that holds the run `runID` (amendment C60), or nil when the run is
    /// not listed.
    public func chain(of runID: String) -> RunChain? {
        RunChains.chain(containing: runID, in: runs)
    }

    /// The id of the run with the newest start; a queued run counts as newest (ruling E73).
    public var newestRunId: String? {
        runs.min { Formatting.newestFirst($0, $1) }?.id
    }

    /// The run selected in the Runs page, if it is still listed.
    public var selectedRun: RunSummary? { runs.first { $0.id == selectedRunID } }

    /// The agent a base row with no agent belongs to (premium plan E, 1.2 and migration 8):
    /// the catalog's default agent.
    public static let baseFallbackAgent = SetupModel.agentId

    /// The agent the person chose in Setup (premium plan F6a); the catalog's default agent
    /// until then. Its base image line is the one the app builds and follows.
    public var agentId: String = SetupModel.agentId

    /// The base image line of each agent, keyed by agent id. A base row with no agent counts
    /// for `baseFallbackAgent`; of two rows of one agent the higher version is kept.
    public var baseImages: [String: ImageSummary] {
        var lines: [String: ImageSummary] = [:]
        for image in images where image.kind == .base {
            let agent = image.agentId.isEmpty ? Self.baseFallbackAgent : image.agentId
            var line = image
            line.agentId = agent
            if let kept = lines[agent], kept.version >= line.version { continue }
            lines[agent] = line
        }
        return lines
    }

    /// The agent ids of `baseImages`, sorted.
    public var baseImageAgents: [String] { baseImages.keys.sorted() }

    /// The base image line the app builds and follows: that of `agentId`. For the default
    /// agent only, else that of the first agent by id, as before a choice existed; nil when
    /// there is no such row. Spec is silent: the app follows one base build at a time, so the
    /// pages act on this one line.
    public var baseImage: ImageSummary? {
        let lines = baseImages
        if let line = lines[agentId] { return line }
        guard agentId == Self.baseFallbackAgent else { return nil }
        return lines.keys.sorted().first.flatMap { lines[$0] }
    }

    /// The project image lines.
    public var projectImages: [ImageSummary] { images.filter { $0.kind == .project } }

    /// The base image's state as the pages show it (ruling K2): Building while the app follows
    /// a build, else what the image list says. Nil when the daemon did not judge it.
    public var baseState: BaseImageState? {
        if isBuilding { return .building }
        return baseImage?.baseState
    }

    /// The agent whose base image the pages build: the base row's agent, else the chosen one.
    var baseAgentId: String { baseImage?.agentId ?? agentId }

    /// The time a run took, using the model's clock.
    public func duration(of run: RunSummary) -> String? {
        Formatting.runDuration(run, now: now())
    }

    // MARK: Lifecycle

    /// Registers the daemon, waits for it, reads the first state and starts polling. It does
    /// nothing when the roots were refused or when it already ran.
    public func start() async {
        guard let supervisor, !started, !closed else { return }
        started = true
        service = .starting
        do {
            try await supervisor.start()
        } catch {
            // A build asked for meanwhile owns the state now and starts the polling itself.
            guard !closed, case .starting = service else { return }
            await daemonFailed(error)
            startPolling()
            return
        }
        guard !closed, case .starting = service else { return }
        await poll(images: true)
        startPolling()
    }

    /// "Try again" after the app gave up: registers the daemon again and starts over. It never
    /// boots out a job that runs another copy's daemon (review S1): it says to quit that copy.
    public func retryService() async {
        guard let supervisor, started, !closed, !service.isRunning, service != .building else {
            return
        }
        if case .loaded(_, let other?) = await supervisor.jobStatus() {
            guard !closed, service != .building else { return }
            retry.reset()
            _ = retry.failed(job: .loaded(runs: nil, otherProgram: other))
            retryDelay = nil
            service = .unreachable(Self.otherCopyText(other))
            return
        }
        retry.reset()
        retryDelay = nil
        service = .starting
        do {
            try await supervisor.start()
        } catch {
            guard !closed, case .starting = service else { return }
            await daemonFailed(error)
            startPolling()
            return
        }
        guard !closed, case .starting = service else { return }
        await poll(images: true)
        startPolling()
    }

    /// Why an action that needs the daemon cannot run now; nil while the daemon answers.
    public var serviceAwayReason: String? {
        switch service {
        case .running: nil
        case .starting: "Aviary's background service is starting."
        case .building: "Aviary is building the base image."
        case .unreachable: "Aviary's background service is not running."
        }
    }

    /// A try to reach the daemon failed. While launchd keeps the job and it does not exit
    /// again and again, the app keeps trying (`.starting`); otherwise it gives up. `step` names
    /// the call that failed after the daemon answered `hello` in the same poll: the daemon is
    /// there, so no pause helps (review S2). Once the app gave up it stops asking launchd
    /// until "Try again" (review S3).
    private func daemonFailed(_ error: Error, afterHello step: String? = nil) async {
        if retry.gaveUp {
            guard !closed, service != .building else { return }
            if case .unreachable = service { return }
            service = .unreachable(unreachableText(error))
            return
        }
        var refused = step != nil || !Self.isNoConnection(error)
        var job = DaemonJobStatus.loaded(runs: nil, otherProgram: nil)
        if case .otherCopy(let program)? = error as? SupervisorError {
            // The supervisor found another copy's job and left it alone (review S1).
            refused = false
            job = .loaded(runs: nil, otherProgram: program)
        } else if !refused {
            job = await jobStatus()
        }
        guard !closed, service != .building else { return }
        switch retry.failed(job: job, refused: refused) {
        case .keepTrying(let delay):
            retryDelay = delay
            service = .starting
        case .giveUp(let reason):
            retryDelay = nil
            service = .unreachable(giveUpText(reason, error: error, step: step))
        }
    }

    private func jobStatus() async -> DaemonJobStatus {
        await supervisor?.jobStatus() ?? .notLoaded
    }

    /// The unreachable message for `reason`.
    private func giveUpText(_ reason: DaemonRetry.Reason, error: Error, step: String?) -> String {
        switch reason {
        case .otherCopy(let program):
            return Self.otherCopyText(program)
        case .tooManyTries:
            return unreachableText(error)
                + " Aviary stopped after \(DaemonRetry.attemptLimit) tries."
        case .refused:
            guard let step else { return unreachableText(error) }
            return "The background service answered, but it could not \(step). "
                + Self.describe(error)
        case .notRegistered, .keepsExiting:
            return unreachableText(error)
        }
    }

    /// The message when another copy of Aviary owns the daemon's job (review S1).
    static func otherCopyText(_ program: String) -> String {
        "Another copy of Aviary runs the background service (\(program)). Quit that copy "
            + "first, then choose Try again."
    }

    /// Whether `error` means the daemon could not be reached, so a pause may help. A refused
    /// protocol version, a refusal with a reason, a folder that cannot be made and another
    /// copy's job are answers: no pause helps them.
    static func isNoConnection(_ error: Error) -> Bool {
        if let error = error as? SupervisorError {
            switch error {
            case .daemonDidNotAnswer, .bootstrapFailed: return true
            case .bootoutFailed, .files, .closed, .otherCopy: return false
            }
        }
        // Every failure to reach the daemon is `.internal` (`DaemonConnection`); a daemon that
        // answers with a refusal uses another code, as the protocol check does.
        if let error = error as? AviaryError { return error.code == .internal }
        return true
    }

    /// The daemon answered after it was away: the pages that hold an error read again.
    private func daemonCameBack() async {
        retry.reset()
        retryDelay = nil
        if activity.errorText != nil { await activity.refresh() }
        if network.errorText != nil { await network.refresh() }
        if golden.error != nil { await golden.load() }
    }

    /// The end of the app. Stops polling at once and finishes the bootout even when a poll is
    /// in flight.
    public func shutdown() async {
        closed = true
        access.shutdown()
        pollTask?.cancel()
        pollTask = nil
        buildTask?.cancel()
        guard let supervisor else { return }
        do {
            try await supervisor.shutdown()
        } catch {
            actionError = Self.describe(error)
        }
    }

    // MARK: Polling

    private func startPolling() {
        guard pollTask == nil, !closed, supervisor != nil else { return }
        let pause = sleep
        let interval = runInterval
        pollTask = Task { [weak self] in
            var tick = 1
            while !Task.isCancelled {
                // While the daemon is away the pause grows (`DaemonRetry`).
                await pause(self?.retryDelay ?? interval)
                guard !Task.isCancelled, let self else { return }
                await self.poll(images: tick % self.imageEvery == 0)
                tick += 1
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private var canPoll: Bool { supervisor != nil && !closed && service != .building }

    /// Polls runs and images now. Does nothing while a build is going or when nothing is
    /// registered.
    public func refresh() async { await poll(images: true) }

    private func poll(images withImages: Bool) async {
        guard canPoll else { return }
        updateFiles()
        // The call in progress after a `hello` of this poll answered (review S2).
        var step: String?
        do {
            var info: DaemonInfo?
            if !service.isRunning {
                info = try await client.hello()
                step = "list the runs"
            }
            let list = try await client.listRuns()
            if step != nil { step = "list the images" }
            let pictures = withImages ? try await client.imageList() : nil
            guard canPoll else { return }
            if let info {
                daemonInfo = info
                service = .running(
                    daemonVersion: info.daemonVersion, protocolVersion: info.protocolVersion)
                await daemonCameBack()
            }
            runs = list
            access.setActive(!activeRuns.isEmpty)
            if let pictures {
                images = pictures.images
                autoRebuild = pictures.autoRebuild
                await checkBaseImage()
            }
        } catch {
            guard canPoll else { return }
            await daemonFailed(error, afterHello: step)
        }
    }

    /// The unreachable message: the error, then the sentence about another copy, if any.
    func unreachableText(_ error: Error) -> String {
        let text = Self.describe(error)
        guard let note = otherCopyNote() else { return text }
        return text + " " + note
    }

    private func updateFiles() {
        freeDiskBytes = diskFree()
        configFileExists = !configFilePath.isEmpty && fileExists(configFilePath)
    }

    // MARK: Actions

    /// Stops a run, then polls at once.
    public func stop(run runID: String) async {
        guard canPoll else { return }
        actionError = nil
        do {
            _ = try await client.stopRun(runID)
        } catch {
            actionError = Self.describe(error)
        }
        await refresh()
    }

    /// Renames a run. An empty name, after trimming, clears the title (ruling E69).
    public func rename(_ runID: String, to name: String) async {
        await label(runID, title: name.trimmingCharacters(in: .whitespacesAndNewlines), pinned: nil)
    }

    /// Pins or unpins a run (ruling E69).
    public func setPinned(_ runID: String, _ pinned: Bool) async {
        await label(runID, title: nil, pinned: pinned)
    }

    /// Deletes an ended run (ruling E80). On success the run leaves the list at once; when it
    /// was the selected run, the selection moves to the next run of the list, else the one
    /// before, else none. The daemon's refusal goes to `actionError`. Returns whether the run
    /// was deleted.
    @discardableResult
    public func delete(run runID: String) async -> Bool {
        guard canPoll else { return false }
        actionError = nil
        if let run = runs.first(where: { $0.id == runID }), Formatting.isActive(run.state) {
            actionError = "Only an ended run can be deleted. Stop it first."
            return false
        }
        let order = visibleRuns.map(\.id)
        do {
            try await client.deleteRun(runID)
        } catch {
            actionError = Self.describe(error)
            await refresh()
            return false
        }
        runs.removeAll { $0.id == runID }
        if selectedRunID == runID { selectedRunID = Self.neighbour(of: runID, in: order, runs) }
        await refresh()
        return true
    }

    /// Asks the daemon for an ended run's real size (ruling E93) and keeps it on the run.
    /// Returns the private bytes, or nil when the call fails; a failure is not shown, because
    /// the Delete confirmation falls back to the size it already has.
    public func diskUse(of runID: String) async -> Int64? {
        guard canPoll else { return nil }
        if let run = runs.first(where: { $0.id == runID }), Formatting.isActive(run.state) {
            return nil
        }
        guard let reply = try? await client.runDiskUse(runID) else { return nil }
        if let index = runs.firstIndex(where: { $0.id == runID }) {
            runs[index].diskBytes = reply.diskBytes
            runs[index].diskApparentBytes = reply.diskApparentBytes
            runs[index].diskMeasuredAt = reply.measuredAt
        }
        return reply.diskBytes
    }

    /// The run to select after `runID` leaves `order`: the next one still listed, else the
    /// one before, else nil.
    static func neighbour(of runID: String, in order: [String], _ runs: [RunSummary]) -> String? {
        guard let index = order.firstIndex(of: runID) else { return nil }
        let listed = Set(runs.map(\.id))
        let after = order[(index + 1)...].first { listed.contains($0) }
        return after ?? order[..<index].last { listed.contains($0) }
    }

    /// Resumes an ended run (ruling E81): the daemon starts a new run of the same project and
    /// agent. On success the new run is selected. The daemon's refusal goes to `actionError`.
    /// When a run of the chain is live, it is selected and nothing is sent; a daemon that finds
    /// one answers with its id the same way. Returns the selected run's id, or nil.
    @discardableResult
    public func resume(run runID: String) async -> String? {
        guard canPoll else { return nil }
        actionError = nil
        guard let run = runs.first(where: { $0.id == runID }) else {
            actionError = "The run \(runID) is no longer listed."
            return nil
        }
        // Owner's rule of 11 December 2026: a chain of resumes has at most one live run. Play
        // on any run of a chain with a live run opens that run, whose Terminal tab attaches.
        if let live = chain(of: runID)?.runs.first(where: { Formatting.isActive($0.state) }) {
            selectedRunID = live.id
            return live.id
        }
        guard !Formatting.isActive(run.state) else {
            actionError = "The run is still going. Attach to it instead."
            return nil
        }
        let newID: String
        do {
            newID = try await client.resumeRun(run)
        } catch {
            actionError = Self.describe(error)
            return nil
        }
        selectedRunID = newID
        await refresh()
        return newID
    }

    /// Whether the New Run sheet shows (group N). The menu bar panel, the app menu and the Runs
    /// page set it; the Runs page shows the sheet.
    public var newRunShown = false

    /// The New Run sheet's error: the daemon's refusal of the last Start, or nil.
    public private(set) var newRunError: String? {
        didSet { AppLog.showed(newRunError, on: "NewRun") }
    }

    /// Whether a Start of the New Run sheet waits for the daemon.
    public private(set) var isStartingNewRun = false

    public func clearNewRunError() { newRunError = nil }

    /// Starts a new run from the New Run sheet (group N). On success the choice is kept for its
    /// folder in `defaults`, the new run is selected and the sheet closes; the caller opens its
    /// Terminal tab. The daemon's refusal goes to `newRunError` and the sheet stays open.
    /// Returns the new run's id, or nil.
    @discardableResult
    public func startNewRun(_ choice: NewRunChoice, defaults: UserDefaults = .standard) async
        -> String?
    {
        guard canPoll, !isStartingNewRun else { return nil }
        newRunError = nil
        if let blocker = choice.startBlocker {
            newRunError = blocker
            return nil
        }
        isStartingNewRun = true
        defer { isStartingNewRun = false }
        let newID: String
        do {
            newID = try await client.startRun(choice)
        } catch {
            newRunError = Self.describe(error)
            return nil
        }
        choice.remember(in: defaults)
        newRunShown = false
        selectedRunID = newID
        await refresh()
        return newID
    }

    private func label(_ runID: String, title: String?, pinned: Bool?) async {
        guard canPoll else { return }
        actionError = nil
        do {
            let updated = try await client.setRunLabel(runId: runID, title: title, pinned: pinned)
            if let index = runs.firstIndex(where: { $0.id == runID }) { runs[index] = updated }
        } catch {
            actionError = Self.describe(error)
        }
        await refresh()
    }

    // MARK: Base image (ruling K2)

    /// The button: asks the daemon to build the base image and follows the build until it
    /// ends. A build that already runs is joined. A run may be active meanwhile. The daemon's
    /// refusal goes to `baseBuildError`. Pressing it clears an earlier failed automatic build.
    public func buildBase() async {
        guard canPoll, service.isRunning else { return }
        automaticBuildFailed = false
        automaticBuildWaitsForCurrent = false
        if buildTask == nil { startBuild(automatic: nil) }
        await waitForBaseBuild()
    }

    /// The button of the base image picker (B3): makes `chosen` the agent whose base line the
    /// pages follow, then builds its base image as `buildBase()` does.
    public func buildBase(agentId chosen: String) async {
        guard canPoll, service.isRunning else { return }
        agentId = chosen
        automaticBuildFailed = false
        automaticBuildWaitsForCurrent = false
        if buildTask == nil { startBuild(automatic: nil, agent: chosen) }
        await waitForBaseBuild()
    }

    /// The page text while the base is missing or out of date and the app does not build it
    /// by itself (ruling L8).
    public static let autoRebuildOffText = "Automatic rebuild is off (images.autoRebuild)."

    /// True when the page shows `autoRebuildOffText`: the base needs a build, none runs, and
    /// `images.autoRebuild` is false.
    public var showsAutoRebuildOff: Bool {
        guard !autoRebuild, !isBuilding, let state = baseImage?.baseState else { return false }
        return state == .missing || state == .outOfDate
    }

    /// Waits until the base build the app follows, if any, has ended.
    public func waitForBaseBuild() async {
        await buildTask?.value
    }

    /// After a fresh image list: follows a build that already runs (started by a run or by
    /// another client), else starts one by itself when the base is missing or out of date.
    ///
    /// Ruling L8: the app starts a build by itself only when the image list answered
    /// `autoRebuild` true; a build that already runs is followed either way. The disk rule and
    /// the memory budget are checked by the daemon, whose refusal counts as a failed automatic
    /// build.
    private func checkBaseImage() async {
        guard buildTask == nil, canPoll, service.isRunning, let base = baseImage else { return }
        if base.baseState == .current { automaticBuildWaitsForCurrent = false }
        let agent = base.agentId
        if let active = try? await client.baseBuilds(agentId: agent, activeOnly: true).first {
            guard buildTask == nil, canPoll else { return }
            follow(active, automatic: nil)
            return
        }
        guard buildTask == nil, canPoll, autoRebuild, !automaticBuildFailed,
            !automaticBuildWaitsForCurrent,
            let state = baseImage?.baseState, state == .missing || state == .outOfDate
        else { return }
        startBuild(automatic: state)
    }

    /// Asks the daemon for a build and follows it in `buildTask`.
    private func startBuild(automatic: BaseImageState?, agent chosen: String? = nil) {
        let agent = chosen ?? baseAgentId
        begin(automatic: automatic)
        buildTask = Task { [weak self] in
            guard let self else { return }
            let reply: BuildStartReply
            do {
                reply = try await self.client.buildBase(agentId: agent)
            } catch {
                self.finish(error: Self.describe(error))
                return
            }
            guard let build = reply.build else {
                self.finish(
                    error: reply.nothingBuilt ?? "The background service started no build.")
                return
            }
            // A joined build was started by someone else.
            if reply.joined { self.automaticBuildReason = nil }
            await self.followLog(of: build)
        }
    }

    /// Follows a build that already runs.
    private func follow(_ build: BuildSummary, automatic: BaseImageState?) {
        begin(automatic: automatic)
        baseBuild = build
        buildTask = Task { [weak self] in await self?.followLog(of: build) }
    }

    private func begin(automatic: BaseImageState?) {
        buildLog = []
        baseBuild = nil
        baseBuildError = nil
        automaticBuildReason = automatic
        isBuilding = true
    }

    /// Reads the build's log from the start until it has ended, then its end state and a new
    /// image list.
    private func followLog(of build: BuildSummary) async {
        baseBuild = build
        var lines = BuildLogLines()
        var offset = 0
        while !Task.isCancelled, !closed {
            let chunk: BuildLogChunk
            do {
                chunk = try await client.readBuildLog(buildId: build.id, offset: offset)
            } catch {
                guard !closed else { return }
                finish(error: "The build log could not be read. \(Self.describe(error))")
                return
            }
            for line in lines.add(chunk.bytes) { append(line) }
            offset = chunk.nextOffset
            if chunk.ended { break }
            // Spec is silent: how often the log is read; once a second while nothing comes.
            if chunk.bytes.isEmpty { await sleep(Self.buildLogPause) }
        }
        guard !Task.isCancelled, !closed else { return }
        if let last = lines.finish() { append(last) }
        let agent = build.agentId ?? baseAgentId
        let listed = try? await client.baseBuilds(agentId: agent, activeOnly: false)
        let ended = listed?.first { $0.id == build.id }
        if let ended { baseBuild = ended }
        let failed = ended.map { $0.state != .succeeded } ?? false
        finish(error: nil, failed: failed)
        await poll(images: true)
    }

    /// Ends the following of a build. A refusal, an error or a failed end of a build the app
    /// started by itself stops further automatic builds.
    private func finish(error: String?, failed: Bool = false) {
        if automaticBuildReason != nil {
            if error != nil || failed {
                automaticBuildFailed = true
            } else {
                automaticBuildWaitsForCurrent = true
            }
        }
        baseBuildError = error
        automaticBuildReason = nil
        isBuilding = false
        buildTask = nil
    }

    static let buildLogPause: TimeInterval = 1

    private func append(_ line: String) {
        buildLog.append(line)
        if buildLog.count > 500 { buildLog.removeFirst(buildLog.count - 500) }
    }

    /// The text of an error for the pages.
    static func describe(_ error: Error) -> String {
        if let error = error as? AviaryError { return error.message }
        if let error = error as? SupervisorError {
            switch error {
            case .bootstrapFailed(let text): return "The background service did not start. \(text)"
            case .bootoutFailed(let text): return "The background service did not stop. \(text)"
            case .daemonDidNotAnswer: return "The background service did not answer in time."
            case .files(let text): return "Aviary could not prepare its folders. \(text)"
            case .closed: return "Aviary is closing."
            case .otherCopy(let program): return otherCopyText(program)
            }
        }
        return ErrorText.plain(error)
    }
}
