import AviaryKit
import Foundation
import Observation

/// What the model needs from the supervisor. `DaemonSupervisor` conforms; tests use a fake.
public protocol DaemonSupervising: Sendable {
    /// Registers the daemon and waits for `hello`.
    func start() async throws
    /// Cancels a build, boots the daemon out and refuses any later start.
    func shutdown() async throws
    /// Builds the base image; each output line goes to `lines`.
    func buildBase(lines: @escaping @Sendable (String) -> Void) async throws -> BaseBuildOutcome
    /// Sends SIGTERM to the running build child.
    func cancelBuild() async
}

extension DaemonSupervisor: DaemonSupervising {}

/// The state of the background service as the pages show it.
public enum ServiceState: Sendable, Equatable {
    /// The app is registering the daemon and waiting for it.
    case starting
    /// The daemon answers.
    case running(daemonVersion: String, protocolVersion: Int)
    /// The daemon does not answer; the text says why.
    case unreachable(String)
    /// A base image build is going; the daemon is out meanwhile.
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
    /// The last 500 lines of the base image build.
    public private(set) var buildLog: [String] = []
    /// What the last base build did, or nil before the first.
    public private(set) var lastBuild: BaseBuildOutcome?
    /// A sentence about the last action that failed (stop or build), or nil.
    public private(set) var actionError: String?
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
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var started = false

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
        let roots: PreviewRoots
        do {
            roots = try PreviewRoots.resolve(environment: environment, home: home)
        } catch {
            let text = (error as? PreviewRoots.Refusal)?.message ?? "\(error)"
            return refused(text, home: home, version: version)
        }
        do {
            try CommandWrapper.write(root: roots.configRoot, bundleContents: contents)
        } catch {
            return refused(
                "Could not write the command wrapper in \(roots.configRoot.path): \(error)",
                home: home, version: version)
        }
        let client = LiveDaemonClient(serviceName: ServiceName.debug(root: roots.configRoot.path))
        let supervisor = DaemonSupervisor(
            roots: roots, bundleContents: contents,
            hello: { (try? await client.hello()) != nil },
            activeRuns: {
                guard let list = try? await client.listRuns() else { return nil }
                return list.filter { Formatting.isActive($0.state) }.count
            })
        let data = roots.dataRoot
        return AppModel(
            supervisor: supervisor, client: client, roots: roots, home: home,
            appVersion: version, diskFree: { AppModel.availableBytes(at: data) },
            changesClient: client)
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

    /// The runs of the Runs page: chip and search applied, newest first.
    public var visibleRuns: [RunSummary] {
        Formatting.visibleRuns(runs, filter: filter, search: searchText)
    }

    /// The id of the run with the newest start; a queued run counts as newest (ruling E73).
    public var newestRunId: String? {
        runs.min { Formatting.newestFirst($0, $1) }?.id
    }

    /// The run selected in the Runs page, if it is still listed.
    public var selectedRun: RunSummary? { runs.first { $0.id == selectedRunID } }

    /// The base image line, or nil when `listImages` has none.
    public var baseImage: ImageSummary? { images.first { $0.kind == .base } }

    /// The project image lines.
    public var projectImages: [ImageSummary] { images.filter { $0.kind == .project } }

    /// Whether a base build is going.
    public var isBuilding: Bool { service == .building }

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
            service = .unreachable(Self.describe(error))
            startPolling()
            return
        }
        guard !closed, case .starting = service else { return }
        await poll(images: true)
        startPolling()
    }

    /// The end of the app. Stops polling at once and finishes the bootout even when a poll is
    /// in flight.
    public func shutdown() async {
        closed = true
        pollTask?.cancel()
        pollTask = nil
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
                await pause(interval)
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
        do {
            var info: DaemonInfo?
            if !service.isRunning { info = try await client.hello() }
            let list = try await client.listRuns()
            let pictures = withImages ? try await client.listImages() : nil
            guard canPoll else { return }
            if let info {
                daemonInfo = info
                service = .running(
                    daemonVersion: info.daemonVersion, protocolVersion: info.protocolVersion)
            }
            runs = list
            if let pictures { images = pictures }
        } catch {
            guard canPoll else { return }
            service = .unreachable(Self.describe(error))
        }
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
    /// Returns the new run's id, or nil.
    @discardableResult
    public func resume(run runID: String) async -> String? {
        guard canPoll else { return nil }
        actionError = nil
        guard let run = runs.first(where: { $0.id == runID }) else {
            actionError = "The run \(runID) is no longer listed."
            return nil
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

    /// Builds the base image (ruling S8): the daemon is out while the child runs and is
    /// registered again after, also after a failure or a cancel.
    public func buildBase() async {
        guard let supervisor, !closed, !isBuilding else { return }
        actionError = nil
        buildLog = []
        lastBuild = nil
        stopPolling()
        service = .building
        let (stream, continuation) = AsyncStream<String>.makeStream()
        let reader = Task { @MainActor [weak self] in
            for await line in stream { self?.append(line) }
        }
        var outcome: BaseBuildOutcome?
        do {
            outcome = try await supervisor.buildBase(lines: { continuation.yield($0) })
        } catch {
            actionError = Self.describe(error)
        }
        continuation.finish()
        await reader.value
        lastBuild = outcome
        guard !closed else { return }
        // `poll` asks `hello` again while the state is not running, so a restarted daemon is
        // picked up with its new versions. A refused build (runs active) left the daemon up.
        service = .starting
        await poll(images: true)
        if let text = outcome?.daemonError, !service.isRunning {
            service = .unreachable(text)
        }
        startPolling()
    }

    /// Cancels the build with SIGTERM to its child.
    public func cancelBuild() async {
        await supervisor?.cancelBuild()
    }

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
            case .runsActive(let count):
                return "A base image build needs no active run. \(count) still running."
            case .runsUnknown:
                return "The background service did not say which runs are active, so the build "
                    + "was not started. Try again."
            case .buildInProgress: return "A base image build is already going."
            case .files(let text): return "Aviary could not prepare its folders. \(text)"
            case .closed: return "Aviary is closing."
            }
        }
        return "\(error)"
    }
}
