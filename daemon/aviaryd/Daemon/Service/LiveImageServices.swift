import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation
import GRDB
import Synchronization

// The image methods of `aviaryd serve`. A build a client asks for and a build a
// run needs go through one registry and one `BuildDriver`, so they share its queue: one build
// runs at a time, and a second request for a build that is queued or running joins it.
//
// Each build runs in a task of its own. A cancel cancels that task, as the foreground command's
// signal cancels its build: one waiting in the queue ends as cancelled, one running stops at its
// current step. A client that goes away leaves the build running.

// MARK: Builds handed to the queue

/// A build that has its row in `image_builds` and runs in `task`.
struct LaunchedBuild: Sendable {
    let id: BuildID
    let task: Task<Result<BuildReport, AviaryError>, Never>
}

/// What a request to build led to.
enum BuildLaunch: Sendable {
    case started(LaunchedBuild)
    /// Nothing is built. The text says why.
    case nothingToBuild(String)
}

/// What the image methods need from the configuration, the agents and the builders. The live
/// one is `LiveImageEngine`; tests pass a fake, so no test starts a real build.
protocol ServeImageEngine: Sendable {
    /// The id of the project whose root is `root`. `notFound` when no project records it.
    func projectId(root: String) throws(AviaryError) -> String
    /// Resolves and queues a build of a project's image. Returns once the build has its row.
    func launchProject(projectId: String, agentId: String) async throws(AviaryError)
        -> BuildLaunch
    /// Queues a build of a base image. Returns once the build has its row. `trigger` is who
    /// began it: `manual` for a person's `buildBase`, which is refused when its VM does not fit
    /// beside the running VMs; another trigger for a run start, whose build may wait for memory
    /// (`BuildMemoryRule.forBaseBuild`).
    func launchBase(agentId: String, baseDefinition: String, trigger: BuildTrigger)
        async throws(AviaryError) -> BuildLaunch
    /// The image key of the project's current configuration, nil when it cannot be computed,
    /// and `images.maxAgeDays`.
    func statusInputs(root: String, agentId: String) async throws(AviaryError)
        -> (currentKey: String?, maxAgeDays: Int)
    /// The base the project's image is built on: `image.base`.
    func baseDefinition(root: String) throws(AviaryError) -> String
}

extension ServeImageEngine {
    func baseDefinition(root: String) throws(AviaryError) -> String { EffectiveImage.linuxBase }
}

extension ImageLine {
    /// The key of the registry: one line of images.
    var registryKey: String {
        [kind.rawValue, projectId ?? "", agentId ?? "", baseDefinition ?? "", guest.rawValue]
            .joined(separator: "\u{0}")
    }
}

// MARK: Registry

/// The builds of this `serve` that are starting, queued or running, by line and by id.
///
/// Each active build counts who waits for it: how many clients asked for it, and how many runs
/// wait for it now. A client's cancel leaves a build a run waits for, and that
/// client no longer counts. A run that stops leaves a build a client or another
/// run still waits for. A build that is being cancelled takes no new waiter.
actor ServeBuildRegistry {
    typealias LaunchTask = Task<Result<BuildLaunch, AviaryError>, Never>

    /// Who asks for a build.
    enum Asker: Sendable {
        case client
        case run
    }

    /// What `cancel` did.
    enum CancelOutcome: Sendable, Equatable {
        /// The build is not queued or running here.
        case notActive
        case cancelled
        /// A run waits for the build, so it goes on.
        case keptForRun
    }

    private struct Active {
        let key: String
        let build: LaunchedBuild
        var clientsWaiting: Int
        var runsWaiting: Int
        /// Set once the build's task was cancelled: whoever asks now waits for its end.
        var cancelling = false

        mutating func cancel() {
            cancelling = true
            build.task.cancel()
        }
    }

    /// Who joined a build while it was starting, counted into it once it has an id.
    private struct Askers {
        var clients = 0
        var runs = 0
        /// Runs that asked and stopped before the build had an id. When nobody else is left
        /// by then, the launched build is cancelled, as `runLeft` would.
        var runsStopped = 0

        mutating func add(_ asker: Asker) {
            switch asker {
            case .client: clients += 1
            case .run: runs += 1
            }
        }
    }

    private enum Slot {
        case starting(LaunchTask)
        case active(BuildID)
    }

    private var lines: [String: Slot] = [:]
    private var builds: [BuildID: Active] = [:]
    private var startingAskers: [String: Askers] = [:]
    /// Set by `closeAll`: no build starts after it.
    private var closed = false

    static var closing: AviaryError {
        AviaryError(.invalidState, message: "Aviary is stopping, so no build starts.")
    }

    static var waitEnded: AviaryError {
        AviaryError(.invalidState, message: "The wait for the image ended.")
    }

    /// Starts a build of the line `key` with `launch`, or joins the one starting, queued or
    /// running. `launch` runs in a task of its own, so a caller that goes away does not cut it.
    ///
    /// The build is put in the registry by that task before it ends, so no caller, the first
    /// or one that joined, gets an id before `cancel` can find it. A run that gets a started
    /// build counts as waiting for it until it calls `runLeft`.
    ///
    /// A build of the line that is being cancelled is not joined: the caller waits for it to
    /// end and then starts a new build, so it does not get the cancelled build's outcome. A
    /// cancel of the caller's task ends that wait at once with `waitEnded`, even when the
    /// cancelled build never ends.
    func startOrJoin(
        _ key: String, by asker: Asker,
        launch: @escaping @Sendable () async throws(AviaryError) -> BuildLaunch
    ) async throws(AviaryError) -> (launch: BuildLaunch, joined: Bool) {
        while true {
            guard !closed else { throw Self.closing }
            guard case .active(let id) = lines[key], let active = builds[id], active.cancelling
            else { break }
            _ = await LiveImageBuilds.wait(for: active.build, onCancel: {})
            if Task.isCancelled { throw Self.waitEnded }
            // The end may be seen here before the task that watches the build records it.
            ended(id)
        }
        switch lines[key] {
        case .active(let id):
            if var active = builds[id] {
                Self.add(asker, to: &active)
                builds[id] = active
                return (.started(active.build), true)
            }
            lines[key] = nil
        case .starting(let task):
            startingAskers[key, default: Askers()].add(asker)
            return (try await awaitLaunch(task, key: key, by: asker), true)
        case nil:
            break
        }
        var askers = Askers()
        askers.add(asker)
        startingAskers[key] = askers
        let task = Task { () -> Result<BuildLaunch, AviaryError> in
            let result: Result<BuildLaunch, AviaryError>
            do throws(AviaryError) {
                result = .success(try await launch())
            } catch {
                result = .failure(error)
            }
            return await self.settle(key, result)
        }
        lines[key] = .starting(task)
        return (try await awaitLaunch(task, key: key, by: asker), false)
    }

    /// Waits for the launch `task`. A run's Stop (a cancel of its task) ends the wait at once
    /// with `waitEnded`: the launch goes on in its own task, and the run no
    /// longer counts as waiting for the build. A client's wait is not cut: a client that goes
    /// away leaves the build running.
    private func awaitLaunch(
        _ task: LaunchTask, key: String, by asker: Asker
    ) async throws(AviaryError) -> BuildLaunch {
        guard asker == .run else { return try await task.value.get() }
        guard let result = await Self.untilCancelled(task) else {
            await runStoppedWhileStarting(task, key: key)
            throw Self.waitEnded
        }
        return try result.get()
    }

    /// A run that waited for the launch `task` stopped. While the build still starts, the run
    /// is taken out of its askers; once it has an id, the run leaves it as a stopped run.
    private func runStoppedWhileStarting(_ task: LaunchTask, key: String) async {
        if case .starting(let current) = lines[key], current == task,
            var askers = startingAskers[key]
        {
            askers.runs = max(0, askers.runs - 1)
            askers.runsStopped += 1
            startingAskers[key] = askers
            return
        }
        // Settled already, so the value is there at once.
        if case .success(.started(let build)) = await task.value {
            runLeft(build.id, stopped: true)
        }
    }

    /// The value of `task`, or nil as soon as the calling task is cancelled.
    private static func untilCancelled<T: Sendable>(_ task: Task<T, Never>) async -> T? {
        let resumed = Mutex<CheckedContinuation<T?, Never>?>(nil)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let wasCancelled = resumed.withLock { slot -> Bool in
                    if Task.isCancelled { return true }
                    slot = continuation
                    return false
                }
                if wasCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                Task {
                    let value = await task.value
                    resumed.withLock { $0.take() }?.resume(returning: value)
                }
            }
        } onCancel: {
            resumed.withLock { $0.take() }?.resume(returning: nil)
        }
    }

    private static func add(_ asker: Asker, to active: inout Active) {
        switch asker {
        case .client: active.clientsWaiting += 1
        case .run: active.runsWaiting += 1
        }
    }

    /// Puts a launched build in the registry, with everyone who asked for it while it started.
    /// A build launched after `closeAll` is cancelled at once.
    private func settle(_ key: String, _ result: Result<BuildLaunch, AviaryError>)
        -> Result<BuildLaunch, AviaryError>
    {
        let askers = startingAskers.removeValue(forKey: key) ?? Askers()
        guard case .success(.started(let build)) = result else {
            lines[key] = nil
            return result
        }
        var active = Active(
            key: key, build: build, clientsWaiting: askers.clients, runsWaiting: askers.runs)
        let nobodyLeft = askers.runsStopped > 0 && askers.clients == 0 && askers.runs == 0
        if closed || nobodyLeft { active.cancel() }
        builds[build.id] = active
        lines[key] = .active(build.id)
        Task {
            _ = await build.task.value
            self.ended(build.id)
        }
        return result
    }

    /// Lets the ended build `id` go. Called by the task that watches it, and by a request
    /// that saw its end first.
    func ended(_ id: BuildID) {
        guard let active = builds.removeValue(forKey: id) else { return }
        if case .active(id) = lines[active.key] { lines[active.key] = nil }
    }

    /// The build `id` while it is queued or running in this process.
    func active(_ id: BuildID) -> LaunchedBuild? { builds[id]?.build }

    /// Whether build `id` is active here and being cancelled. Lets tests wait for that state
    /// instead of guessing it with a sleep.
    func isCancelling(_ id: BuildID) -> Bool { builds[id]?.cancelling ?? false }

    /// How many runs wait for build `id` now; nil when it is not active here. For tests.
    func runsWaiting(_ id: BuildID) -> Int? { builds[id]?.runsWaiting }

    /// A client's cancel of build `id`: it stops the build unless a run waits for it. A cancel
    /// while only clients follow stops it for all of them. A refused cancel means that client
    /// has left: it no longer counts as waiting. A cancel is not tied to a
    /// connection: the registry does not know which client sends it, so every refused cancel
    /// lowers the count by one, whoever sends it. A second cancel by the same client, or one by
    /// a client that never asked, can take away the count of a client that still follows; the
    /// build then goes on only while a run waits for it (accepted). The count
    /// does not go below zero.
    func cancel(_ id: BuildID) -> CancelOutcome {
        guard var active = builds[id] else { return .notActive }
        if active.cancelling { return .cancelled }
        if active.runsWaiting > 0 {
            active.clientsWaiting = max(0, active.clientsWaiting - 1)
            builds[id] = active
            return .keptForRun
        }
        active.cancel()
        builds[id] = active
        return .cancelled
    }

    /// A run no longer waits for build `id`. When it `stopped` before the build ended, the
    /// build is cancelled unless a client or another run still waits.
    func runLeft(_ id: BuildID, stopped: Bool) {
        guard var active = builds[id] else { return }
        active.runsWaiting = max(0, active.runsWaiting - 1)
        if stopped, active.clientsWaiting == 0, active.runsWaiting == 0 { active.cancel() }
        builds[id] = active
    }

    /// For the end of `serve`: no build starts any more, every queued or running build is
    /// cancelled, and so is every build still starting once it has launched. Returns the tasks
    /// of the builds and of the launches, for the caller to wait on.
    func closeAll() -> (
        builds: [Task<Result<BuildReport, AviaryError>, Never>], starting: [LaunchTask]
    ) {
        closed = true
        let tasks = builds.values.map(\.build.task)
        for id in Array(builds.keys) { builds[id]?.cancel() }
        // A launch is not cut: its row poll would spin on a cancelled sleep. `settle` cancels
        // the build it launches.
        let starting = lines.values.compactMap { slot -> LaunchTask? in
            if case .starting(let task) = slot { return task }
            return nil
        }
        return (tasks, starting)
    }
}

// MARK: The image methods

/// `ImageBuilding` over the registry, the engine, the database and the data folder.
struct LiveImageBuilds: ImageBuilding {
    /// How long `cancelBuild` waits for the build to end before it answers.
    // 5 seconds. A running build may take longer to stop (its VM gets 10
    // seconds to power off); the answer then still says running, and the client reads on.
    static let cancelWait: Duration = .seconds(5)
    /// How long the end of `serve` waits for the cancelled builds.
    // 30 seconds, then the database closes and the restart sweep ends
    // what is left.
    static let closeWait: Duration = .seconds(30)

    let registry: ServeBuildRegistry
    /// How long `close` waits in all; `closeWait` but in tests.
    let closeLimit: Duration
    let engine: any ServeImageEngine
    let database: AviaryDatabase
    let folder: DataFolder
    let now: @Sendable () -> EpochMicroseconds
    /// The last stored log read, so a client that reads it piece by piece does not make the
    /// daemon decompress it for every piece.
    let storedLogs = StoredLogCache()
    /// The automatic base builds that failed. A person's `buildBase` forgets the
    /// line's failure, so run starts may build it again.
    let failedBases: FailedBaseBuilds?

    init(
        registry: ServeBuildRegistry = ServeBuildRegistry(), engine: any ServeImageEngine,
        database: AviaryDatabase, folder: DataFolder,
        now: @escaping @Sendable () -> EpochMicroseconds = { Date().epochMicroseconds },
        closeLimit: Duration = Self.closeWait, failedBases: FailedBaseBuilds? = nil
    ) {
        self.failedBases = failedBases
        self.registry = registry
        self.closeLimit = closeLimit
        self.engine = engine
        self.database = database
        self.folder = folder
        self.now = now
    }

    // MARK: Status

    func status(_ request: ImageRequest) async throws(AviaryError) -> ImageStatusReply {
        let projectId = try engine.projectId(root: request.projectRoot)
        let inputs = try await engine.statusInputs(
            root: request.projectRoot, agentId: request.agentId)
        let line = ImageLine.project(projectId: projectId, agentId: request.agentId, guest: .linux)
        let (listed, builds, vms) = try await read("the image") { db in
            (try db.images(in: line), try db.imageBuilds(in: line), try VM.fetchAll(db))
        }
        // A version whose files are gone is missing, whatever its row says.
        let store = ImageStore(folder: folder)
        let versions = listed.filter { store.hasDisk($0) }
        let current = versions.first { $0.current && $0.state != .deleting }
        // When the key cannot be computed, as in `aviary image status`, the
        // current version's own key is used, so Outdated is judged by age only.
        let key = inputs.currentKey ?? current?.imageKey ?? ""
        let report = ImageStatusReport.evaluate(
            versions: versions, builds: builds, currentKey: key, maxAgeDays: inputs.maxAgeDays,
            now: now(), vms: vms)
        let summary = report.current.map { version in
            ImageSummary(
                kind: .project, agentId: request.agentId, projectId: projectId,
                version: version.version, status: Self.displayState(report.status),
                digest: version.digest, sizeBytes: version.sizeBytes, builtAt: version.builtAt)
        }
        return ImageStatusReply(
            projectId: projectId, agentId: request.agentId,
            status: Self.displayState(report.status), current: summary,
            currentImageId: report.current?.id, inUse: report.inUse,
            outdatedReasons: Self.sentences(report.outdatedReasons, maxAgeDays: inputs.maxAgeDays),
            activeBuild: report.activeBuild.map(Self.summary),
            lastEndedBuild: report.lastEndedBuild.map(Self.summary),
            runAction: Self.runText(report.run, versions: versions))
    }

    // MARK: Builds

    func buildImage(_ request: ImageRequest) async throws(AviaryError) -> BuildStartReply {
        let projectId = try engine.projectId(root: request.projectRoot)
        let line = ImageLine.project(projectId: projectId, agentId: request.agentId, guest: .linux)
        let engine = engine
        let agentId = request.agentId
        do throws(AviaryError) {
            return try await startOrJoin(line.registryKey) {
                () async throws(AviaryError) -> BuildLaunch in
                try await engine.launchProject(projectId: projectId, agentId: agentId)
            }
        } catch  where error.code == .imageMissing {
            // The base was never built, or its files are gone. A run start builds
            // it by itself, and so does this request. The reply's build is of kind `base`; the
            // client asks again after it for the project's own image.
            return try await buildBase(
                BuildBaseRequest(
                    agentId: agentId,
                    baseDefinition: engine.baseDefinition(root: request.projectRoot)))
        }
    }

    func buildBase(_ request: BuildBaseRequest) async throws(AviaryError) -> BuildStartReply {
        let definition = request.baseDefinition ?? EffectiveImage.linuxBase
        let line = ImageLine.base(
            baseDefinition: definition, agentId: request.agentId, guest: .linux)
        let engine = engine
        let agentId = request.agentId
        failedBases?.forget(agentId: agentId, baseDefinition: definition)
        return try await startOrJoin(line.registryKey) {
            () async throws(AviaryError) -> BuildLaunch in
            try await engine.launchBase(
                agentId: agentId, baseDefinition: definition, trigger: .manual)
        }
    }

    /// A client's request for a build of the line `key`. The row of a build says it ended a
    /// moment before the registry lets the build go. A request in that moment would join a
    /// build that is over; it waits for the registry and asks again, so it gets the answer of
    /// a new request.
    private func startOrJoin(
        _ key: String, launch: @escaping @Sendable () async throws(AviaryError) -> BuildLaunch
    ) async throws(AviaryError) -> BuildStartReply {
        var answer: BuildStartReply
        var tries = 0
        while true {
            let (launched, joined) = try await registry.startOrJoin(
                key, by: .client, launch: launch)
            answer = try await reply(launched, joined: joined)
            tries += 1
            guard joined, tries < 3, case .started(let build) = launched,
                answer.build?.hasEnded == true
            else { return answer }
            _ = await Self.wait(for: build, onCancel: {})
            if Task.isCancelled { throw ServeBuildRegistry.waitEnded }
            await registry.ended(build.id)
        }
    }

    /// The build a Queued run waits for: started or joined in the same registry, so it
    /// shares the queue with the builds clients ask for. Returns when the build has ended.
    /// A run that stops cancels the build, unless a client asked for it or another run waits.
    /// While the run waits, a client's cancel leaves the build running.
    func buildForRun(
        projectId: String, agentId: String, progress: @escaping @Sendable (String) -> Void
    ) async throws(AviaryError) {
        let line = ImageLine.project(projectId: projectId, agentId: agentId, guest: .linux)
        let engine = engine
        try await waitForRunBuild(line, what: "image", progress: progress) {
            () async throws(AviaryError) -> BuildLaunch in
            try await engine.launchProject(projectId: projectId, agentId: agentId)
        }
    }

    /// The base build a run start needs: the base is missing, or out of date with
    /// `images.autoRebuild` on. Started or joined in the same registry as `buildBase`, so a
    /// client's request and a run's join one build. Returns when the build has ended; throws
    /// when it did not make a version.
    /// `trigger` is recorded with the build; it is never `manual` here.
    func buildBaseForRun(
        agentId: String, baseDefinition: String, trigger: BuildTrigger,
        progress: @escaping @Sendable (String) -> Void
    ) async throws(AviaryError) {
        let line = ImageLine.base(baseDefinition: baseDefinition, agentId: agentId, guest: .linux)
        let engine = engine
        try await waitForRunBuild(line, what: "base image", progress: progress) {
            () async throws(AviaryError) -> BuildLaunch in
            try await engine.launchBase(
                agentId: agentId, baseDefinition: baseDefinition, trigger: trigger)
        }
    }

    private func waitForRunBuild(
        _ line: ImageLine, what: String, progress: @escaping @Sendable (String) -> Void,
        launch: @escaping @Sendable () async throws(AviaryError) -> BuildLaunch
    ) async throws(AviaryError) {
        let (launch, _) = try await registry.startOrJoin(
            line.registryKey, by: .run, launch: launch)
        guard case .started(let build) = launch else { return }
        progress("The \(what) build started.")
        let registry = registry
        let stopped = Mutex(false)
        let result = await Self.wait(for: build) {
            stopped.withLock { $0 = true }
            Task { await registry.runLeft(build.id, stopped: true) }
        }
        if !stopped.withLock({ $0 }) { await registry.runLeft(build.id, stopped: false) }
        switch result {
        case .failure(let error):
            throw error
        case .success(let report) where report.outcome == .failed || report.outcome == .cancelled:
            throw AviaryError(
                .imageBuildFailed,
                message: "The \(what) build did not finish: "
                    + (report.message ?? report.outcome.rawValue) + ".")
        case .success:
            progress("The \(what) build ended.")
        }
    }

    /// Waits for `build` to end. A cancel of the waiting task calls `onCancel` and stops the
    /// wait at once with a cancelled error; the build itself goes on unless `onCancel` stops it.
    static func wait(
        for build: LaunchedBuild, onCancel: @escaping @Sendable () -> Void
    ) async -> Result<BuildReport, AviaryError> {
        let resumed = Mutex<CheckedContinuation<Result<BuildReport, AviaryError>, Never>?>(nil)
        let cancelled = AviaryError(.invalidState, message: "The wait for the image ended.")
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let wasCancelled = resumed.withLock { slot -> Bool in
                    if Task.isCancelled { return true }
                    slot = continuation
                    return false
                }
                if wasCancelled {
                    continuation.resume(returning: .failure(cancelled))
                    return
                }
                Task {
                    let result = await build.task.value
                    resumed.withLock { $0.take() }?.resume(returning: result)
                }
            }
        } onCancel: {
            onCancel()
            resumed.withLock { $0.take() }?.resume(returning: .failure(cancelled))
        }
    }

    /// A client's cancel. A build a run waits for goes on, and the reply says so with
    /// `keptForRun`.
    func cancel(_ id: BuildID) async throws(AviaryError) -> BuildSummary {
        guard try await row(id) != nil else { throw Self.unknownBuild }
        var kept = false
        if let build = await registry.active(id) {
            switch await registry.cancel(id) {
            case .cancelled: _ = await Self.wait(for: build.task, upTo: Self.cancelWait)
            case .keptForRun: kept = true
            case .notActive: break
            }
        }
        guard let row = try await row(id) else { throw Self.unknownBuild }
        var summary = Self.summary(row)
        if kept { summary.keptForRun = true }
        return summary
    }

    /// Cancels every build, and every build still starting once it has launched, and waits for
    /// them all, at most `closeLimit` in all. For the end of `serve`.
    func close() async {
        let (tasks, starting) = await registry.closeAll()
        let all = Task {
            for task in tasks { _ = await task.value }
            for launch in starting {
                if case .success(.started(let build)) = await launch.value {
                    _ = await build.task.value
                }
            }
        }
        _ = await Self.wait(for: all, upTo: closeLimit)
    }

    /// Waits for a task to end, at most `limit`. True when it ended.
    static func wait<T: Sendable>(for task: Task<T, Never>, upTo limit: Duration) async -> Bool {
        // A task group would wait for both children, and the build's task does not end on a
        // cancel, so two loose tasks race and the first answer wins.
        let slot = Mutex<CheckedContinuation<Bool, Never>?>(nil)
        return await withCheckedContinuation { continuation in
            slot.withLock { $0 = continuation }
            let timer = Task {
                try? await Task.sleep(for: limit)
                slot.withLock { $0.take() }?.resume(returning: false)
            }
            Task {
                _ = await task.value
                timer.cancel()
                slot.withLock { $0.take() }?.resume(returning: true)
            }
        }
    }

    func list(_ filter: BuildListRequest) async throws(AviaryError) -> [BuildSummary] {
        var projectId: String?
        if let root = filter.projectRoot {
            do throws(AviaryError) {
                projectId = try engine.projectId(root: root)
            } catch let error where error.code == .notFound {
                // A folder with no project has no builds.
                return []
            }
        }
        var clauses: [String] = []
        var arguments: [(any DatabaseValueConvertible)?] = []
        if let projectId {
            clauses.append("projectId = ?")
            arguments.append(projectId)
        }
        if let agent = filter.agentId {
            clauses.append("agentId = ?")
            arguments.append(agent)
        }
        if let kind = filter.kind {
            clauses.append("kind = ?")
            arguments.append(kind.rawValue)
        }
        if filter.activeOnly {
            clauses.append("state IN ('queued', 'running')")
        }
        let condition = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        // Build ids are ULIDs, so the newest build comes first.
        let sql = "SELECT * FROM image_builds \(condition) ORDER BY id DESC LIMIT ? OFFSET ?"
        arguments.append(filter.limit)
        arguments.append(filter.offset)
        let values = StatementArguments(arguments)
        let rows = try await read("the builds") { db in
            try ImageBuild.fetchAll(db, sql: sql, arguments: values)
        }
        return rows.map(Self.summary)
    }

    // MARK: Log

    /// Reads the log of build `id` from `offset`. While the build is queued or running the
    /// bytes come from its live `build.log`; once it has ended, from the stored log, which is
    /// the live file plus the notes written after it closed, so the offsets carry on. The stored
    /// log is a blob named by its hash in the build's row, and `BlobReader` checks the content
    /// against that hash.
    ///
    /// The file is found from the build's row and the daemon's own folders, never from a path
    /// a client gave, and read through a descriptor opened without following a link.
    func readLog(_ id: BuildID, offset: Int, maxBytes: Int) async throws(AviaryError)
        -> BuildLogChunk
    {
        guard let first = try await row(id) else { throw Self.unknownBuild }
        if Self.hasEnded(first) { return try readStored(first, offset: offset, maxBytes: maxBytes) }
        let url = folder.buildFolder(id).appendingPathComponent(BuildLog.fileName)
        let live = try Self.readFile(url, offset: offset, maxBytes: maxBytes)
        if let live, !live.bytes.isEmpty {
            let bytes = Self.wholeLines(live.bytes, full: live.bytes.count >= maxBytes)
            return BuildLogChunk(
                buildId: id.rawValue, bytes: bytes, nextOffset: offset + bytes.count,
                ended: false)
        }
        // Nothing new in the live file, or no live file: the build may have ended meanwhile.
        if let again = try await row(id), Self.hasEnded(again) {
            return try readStored(again, offset: offset, maxBytes: maxBytes)
        }
        return BuildLogChunk(buildId: id.rawValue, bytes: Data(), nextOffset: offset, ended: false)
    }

    private func readStored(_ row: ImageBuild, offset: Int, maxBytes: Int) throws(AviaryError)
        -> BuildLogChunk
    {
        guard let hash = row.logBlob else {
            // The log was not stored: nothing more will come.
            return BuildLogChunk(buildId: row.id, bytes: Data(), nextOffset: offset, ended: true)
        }
        let log = try storedLogs.log(hash: hash, folder: folder, build: row.id)
        let start = min(max(offset, 0), log.count)
        let end = min(start + max(maxBytes, 0), log.count)
        let stored = (bytes: Data(log[start..<end]), size: log.count)
        let reachesEnd = offset + stored.bytes.count >= stored.size
        let bytes = reachesEnd ? stored.bytes : Self.wholeLines(stored.bytes, full: true)
        return BuildLogChunk(
            buildId: row.id, bytes: bytes, nextOffset: offset + bytes.count,
            ended: offset + bytes.count >= stored.size)
    }

    /// At most `maxBytes` of the regular file at `url` from `offset`, and the file's size. Nil
    /// when the file does not exist. Throws for a link, a file that is not regular, or a read
    /// that fails.
    static func readFile(_ url: URL, offset: Int, maxBytes: Int) throws(AviaryError)
        -> (bytes: Data, size: Int)?
    {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw AviaryError(.internal, message: "A build log could not be opened.")
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw AviaryError(.internal, message: "A build log is not a regular file.")
        }
        let size = Int(info.st_size)
        guard offset < size, maxBytes > 0 else { return (Data(), size) }
        let count = min(maxBytes, size - offset)
        var buffer = [UInt8](repeating: 0, count: count)
        let read = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        guard read >= 0 else {
            throw AviaryError(.internal, message: "A build log could not be read.")
        }
        return (Data(buffer.prefix(read)), size)
    }

    /// The bytes up to and with the last line feed, so no line and no character is cut. A
    /// piece with no line feed is kept whole only when it is `full`: one line longer than a
    /// read must still move on.
    static func wholeLines(_ bytes: Data, full: Bool) -> Data {
        guard let cut = bytes.lastIndex(of: 0x0A) else { return full ? bytes : Data() }
        return Data(bytes[bytes.startIndex...cut])
    }

    // MARK: Helpers

    private func reply(_ launch: BuildLaunch, joined: Bool) async throws(AviaryError)
        -> BuildStartReply
    {
        switch launch {
        case .nothingToBuild(let message):
            // A reply with no build and the sentence, not a refusal.
            return BuildStartReply(nothingBuilt: message)
        case .started(let build):
            guard let row = try await row(build.id) else {
                throw AviaryError(.internal, message: "The build has no row.")
            }
            return BuildStartReply(build: Self.summary(row), joined: joined)
        }
    }

    private func row(_ id: BuildID) async throws(AviaryError) -> ImageBuild? {
        try await read("the build") { db in try db.imageBuild(id: id.rawValue) }
    }

    private func read<T: Sendable>(
        _ what: String, _ body: @escaping @Sendable (GRDB.Database) throws -> T
    ) async throws(AviaryError) -> T {
        do {
            return try await database.read(body)
        } catch {
            throw (error as? AviaryError)
                ?? AviaryError(.internal, message: "Aviary could not read \(what): \(error)")
        }
    }

    static var unknownBuild: AviaryError {
        AviaryError(.notFound, message: "No build with this id exists.")
    }

    static func unreadable(_ id: String) -> AviaryError {
        AviaryError(.internal, message: "The stored log of build \(id) could not be read.")
    }

    static func hasEnded(_ row: ImageBuild) -> Bool {
        row.state != .queued && row.state != .running
    }

    static func summary(_ row: ImageBuild) -> BuildSummary {
        BuildSummary(
            id: row.id, kind: row.kind, projectId: row.projectId, agentId: row.agentId,
            baseDefinition: row.baseDefinition, trigger: row.trigger, state: row.state,
            startedAt: row.startedAt, endedAt: row.endedAt, failedStep: row.failedStep,
            imageId: row.imageId)
    }

    static func displayState(_ status: ImageStatus) -> ImageDisplayState {
        switch status {
        case .ready: .ready
        case .building: .building
        case .buildFailed: .buildFailed
        case .outdated: .outdated
        case .missing: .missing
        }
    }

    /// One sentence per reason, the words of `aviary image status`.
    static func sentences(_ reasons: Set<OutdatedReason>, maxAgeDays: Int) -> [String] {
        var sentences: [String] = []
        if reasons.contains(.keyChanged) {
            sentences.append("The image settings, the base image or the guest changed.")
        }
        if reasons.contains(.pastAge) {
            sentences.append("The image is older than \(maxAgeDays) days.")
        }
        return sentences
    }

    /// What a run does now, the words of `aviary image status`.
    static func runText(_ action: ImageRunAction, versions: [Image]) -> String {
        switch action {
        case .use(let id, let warning):
            let number = versions.first { $0.id == id }?.version
            let text = "Use version \(number.map(String.init) ?? id)."
            return warning.map { "\(text) \($0.message)" } ?? text
        case .waitForBuild:
            return "Wait for the build that is running."
        case .startBuildAndWait:
            return "Start the first build and wait for it."
        case .fail(let message):
            return "Fail. \(message)"
        }
    }
}

/// The last stored build log read: one log at most (`BuildLog.maxBytes`, 32 MiB).
final class StoredLogCache: Sendable {
    private let last = Mutex<(hash: String, data: Data)?>(nil)

    func log(hash: String, folder: DataFolder, build: String) throws(AviaryError) -> Data {
        if let hit = last.withLock({ $0 }), hit.hash == hash { return hit.data }
        let data: Data
        do {
            data = try BlobReader(folder: folder).get(hash: hash)
        } catch {
            throw LiveImageBuilds.unreadable(build)
        }
        last.withLock { $0 = (hash, data) }
        return data
    }
}

// MARK: Live engine

/// The live `ServeImageEngine`: the configuration, the agents and the two builders of `serve`.
struct LiveImageEngine: ServeImageEngine {
    /// How often a launch looks for the new build's row.
    static let rowPoll: Duration = .milliseconds(10)

    let loader: ConfigLoader
    let resolver: RunConfigResolver
    let records: StoredProjectRecords
    let projects: ProjectCreation
    let resources: BaseImageResources
    let golden: GoldenImageBuilder
    let base: BaseImageBuilder
    let guest: GuestBinary
    let database: AviaryDatabase

    func projectId(root: String) throws(AviaryError) -> String {
        guard let id = ProjectLookup.find(folder: root, in: loader.load())?.projectID else {
            throw AviaryError(.notFound, message: "No project is recorded for this folder.")
        }
        return id
    }

    /// The project's row. A project that has a Project file and no row yet gets one, as at its
    /// first run.
    private func project(id: String) async throws(AviaryError) -> ProjectRecord {
        if let known = try await records.find(id: id) { return known }
        guard let folder = loader.load().project(id: id)?.recordedProjectPath else {
            throw AviaryError(.notFound, message: "The project \(id) is gone.")
        }
        let project = try await projects.project(forFolder: folder)
        guard project.id == id else {
            throw AviaryError(
                .notFound,
                message: "The folder \(folder) belongs to the project \(project.id), not to \(id).")
        }
        return project
    }

    func launchProject(projectId: String, agentId: String) async throws(AviaryError)
        -> BuildLaunch
    {
        let project = try await project(id: projectId)
        let resolved = try resolver.resolve(loader.load(), projectFolder: project.path)
        let agent = try resources.definition(agentId)
        let request = try ForegroundPlan.goldenRequest(
            resolved, folder: project.path, agent: agent)
        switch try await golden.resolve(request) {
        case .usesBase(let image):
            return .nothingToBuild(
                "The project has no image section, so its runs use the base image \(image.id) "
                    + "(version \(image.version)). Nothing was built.")
        case .reused(let image):
            return .nothingToBuild(
                "Version \(image.version) (\(image.id)) has the same image key and is current. "
                    + "Nothing was built.")
        case .build(let job):
            let driver = golden.driver
            let finished = Finished()
            let task = Task { () -> Result<BuildReport, AviaryError> in
                defer { finished.set() }
                do throws(AviaryError) {
                    return .success(try await driver.submit(job))
                } catch {
                    return .failure(error)
                }
            }
            let id = job.buildId
            let row = try await Self.awaitRow(database, task: task, finished: finished) { db in
                try db.imageBuild(id: id.rawValue)
            }
            return .started(LaunchedBuild(id: BuildID(rawValue: row.id) ?? id, task: task))
        }
    }

    func launchBase(agentId: String, baseDefinition: String, trigger: BuildTrigger)
        async throws(AviaryError) -> BuildLaunch
    {
        let agent = try resources.definition(agentId)
        let config = try resolver.resolve(loader.load(), projectFolder: nil).config
        var request = ForegroundPlan.baseRequest(config, agent: agent)
        request.baseDefinition = baseDefinition
        request.trigger = trigger
        request.memory = BuildMemoryRule.forBaseBuild(trigger)
        let line = ImageLine.base(baseDefinition: baseDefinition, agentId: agentId, guest: .linux)
        let database = database
        let known: Set<String>
        do {
            known = Set(try await database.read { try $0.imageBuilds(in: line).map(\.id) })
        } catch {
            throw AviaryError(.internal, message: "Aviary could not read the builds: \(error)")
        }
        let base = base
        let finished = Finished()
        let task = Task { () -> Result<BuildReport, AviaryError> in
            defer { finished.set() }
            do throws(AviaryError) {
                return .success(try await base.build(request).report)
            } catch {
                return .failure(error)
            }
        }
        // The base builder makes the build's id itself and records it before its preparation:
        // the new row of the line is this build.
        let row = try await Self.awaitRow(database, task: task, finished: finished) { db in
            try db.imageBuilds(in: line).first { !known.contains($0.id) }
        }
        guard let id = BuildID(rawValue: row.id) else {
            throw AviaryError(.internal, message: "The build \(row.id) has no valid id.")
        }
        return .started(LaunchedBuild(id: id, task: task))
    }

    func baseDefinition(root: String) throws(AviaryError) -> String {
        let resolved = try resolver.resolve(loader.load(), projectFolder: root)
        return try EffectiveImage(resolved.config).base ?? EffectiveImage.linuxBase
    }

    func statusInputs(root: String, agentId: String) async throws(AviaryError)
        -> (currentKey: String?, maxAgeDays: Int)
    {
        let resolved = try resolver.resolve(
            loader.load(), projectFolder: root, starting: false)
        let settings = ImageSettings(resolved.config.settings.images)
        guard let effective = try? EffectiveImage(resolved.config) else {
            return (nil, settings.maxAgeDays)
        }
        let baseLine = ImageLine.base(
            baseDefinition: effective.base ?? EffectiveImage.linuxBase, agentId: agentId,
            guest: .linux)
        let found = try? await database.read { try $0.currentImage(in: baseLine) }
        guard let baseImage = found, let digest = ImageStore.plainDigest(baseImage.digest),
            let key = try? ImageKey.compute(
                ImageKey.Inputs(
                    image: effective, baseImageDigest: digest, guestBinarySHA256: guest.sha256))
        else { return (nil, settings.maxAgeDays) }
        return (key, settings.maxAgeDays)
    }

    /// Set when a build's task has ended.
    final class Finished: Sendable {
        private let flag = Mutex(false)
        func set() { flag.withLock { $0 = true } }
        var isSet: Bool { flag.withLock { $0 } }
    }

    /// Waits until `find` gives the build's row. When the task ends first without a row, its
    /// error is thrown.
    static func awaitRow(
        _ database: AviaryDatabase, task: Task<Result<BuildReport, AviaryError>, Never>,
        finished: Finished, find: @escaping @Sendable (GRDB.Database) throws -> ImageBuild?
    ) async throws(AviaryError) -> ImageBuild {
        while true {
            let done = finished.isSet
            if let row = try? await database.read(find) { return row }
            if done {
                switch await task.value {
                case .failure(let error): throw error
                case .success(let report):
                    throw AviaryError(
                        .internal,
                        message: "The build \(report.buildId.rawValue) ended without a row.")
                }
            }
            try? await Task.sleep(for: rowPoll)
        }
    }
}
