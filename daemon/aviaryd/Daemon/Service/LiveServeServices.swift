import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import AviaryWorkspace
import Foundation
import Synchronization

// The real services of `aviaryd serve`. The database, the VM manager and the image builders come
// from `LiveForegroundServices.make`, so the two modes share one wiring. Nothing here starts a
// VM: the coordinator does that when a run starts.

extension BaseImageResources {
    /// The definition of agent `id`, with every failure as an `AviaryError`.
    func definition(_ id: String) throws(AviaryError) -> AgentDefinition {
        do {
            return try agentDefinition(id)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(
                .internal, message: "The definition of agent \(id) could not be read: \(error)")
        }
    }
}

/// The `runs` table, read for `listRuns` and `getRun`.
struct StoredRunReader: RunReading {
    let database: AviaryDatabase

    /// The rows are read in pages of this many and filtered here.
    private static let pageSize = 200
    /// Spec is silent: the most pages one call reads, so a filter that matches little cannot
    /// make a call read the whole table.
    private static let maxPages = 100

    func list(_ filter: RunListRequest) async throws(AviaryError) -> [Run] {
        let want = filter.offset + filter.limit
        var matched: [Run] = []
        var before: RunID?
        for _ in 0..<Self.maxPages {
            let cursor = before
            let page: [Run]
            do {
                page = try await database.read { try $0.runs(limit: Self.pageSize, before: cursor) }
            } catch {
                throw Self.readFailure(error)
            }
            for run in page {
                if let projectId = filter.projectId, run.projectId != projectId { continue }
                if let states = filter.states, !states.contains(run.state) { continue }
                matched.append(run)
            }
            if matched.count >= want || page.count < Self.pageSize { break }
            before = page.last?.id
        }
        return Array(matched.dropFirst(filter.offset).prefix(filter.limit))
    }

    func get(_ id: RunID) async throws(AviaryError) -> Run? {
        do {
            return try await database.read { try $0.run(id: id) }
        } catch {
            throw Self.readFailure(error)
        }
    }

    private static func readFailure(_ error: any Error) -> AviaryError {
        (error as? AviaryError)
            ?? AviaryError(.internal, message: "The runs could not be read: \(error)")
    }
}

enum LiveServeServices {
    static func make(_ setup: ServeSetup) async throws(AviaryError) -> ServeServices {
        let base = try await LiveForegroundServices.make(
            ForegroundSetup(
                folder: setup.folder, resources: setup.resources, config: setup.config,
                output: setup.output, log: setup.log))
        guard let live = base as? LiveForegroundServices else {
            await base.close()
            throw AviaryError(.internal, message: "The live services are not the expected ones.")
        }
        do {
            return try await assemble(live, setup)
        } catch {
            await live.close()
            throw error
        }
    }

    private static func assemble(
        _ live: LiveForegroundServices, _ setup: ServeSetup
    ) async throws(AviaryError) -> ServeServices {
        let database = live.database
        let resources = setup.resources
        let guest = try GuestBinary.read(at: resources.guestBinary, appVersion: DaemonVersion.app)
        let store = ConfigStore(
            homeDirectory: setup.homeDirectory, root: setup.configRoot,
            fileSystem: LocalConfigStoreFileSystem(), physicalMemory: setup.physicalMemory,
            clock: { Date() })
        let loader = store.loader
        let resolver = RunConfigResolver(loader: loader)
        let records = StoredProjectRecords(database: database, now: { Date().epochMicroseconds })
        let projects = ProjectCreation(
            homeDirectory: setup.homeDirectory, root: setup.configRoot, records: records,
            store: store)
        let golden = live.golden

        // The image section and the age limit of a project, frozen with the run's configuration
        // (the same reading as `ForegroundPlan.goldenRequest`).
        let imageSettings: @Sendable (String) async throws(AviaryError) -> RunImageSettings = {
            (folder: String) async throws(AviaryError) -> RunImageSettings in
            let resolved = try resolver.resolve(loader.load(), projectFolder: folder)
            let hasImage = resolved.project?.document?.root["image"] != nil
            let image: EffectiveImage? = hasImage ? try EffectiveImage(resolved.config) : nil
            return RunImageSettings(
                image: image,
                maxAgeDays: ImageSettings(resolved.config.settings.images).maxAgeDays)
        }

        // The image builds of ruling T14. A build a Queued run waits for (R13) goes through the
        // same registry, so client builds and run builds share one queue and join each other.
        let images = LiveImageBuilds(
            engine: LiveImageEngine(
                loader: loader, resolver: resolver, records: records, resources: resources,
                golden: golden, base: live.base, guest: guest, database: database),
            database: database, folder: setup.folder)
        let build:
            @Sendable (String, String, Bool, @escaping @Sendable (String) -> Void)
                async throws(AviaryError) -> Void = { projectId, agentId, start, progress in
                    guard start else { return }
                    try await images.buildForRun(
                        projectId: projectId, agentId: agentId, progress: progress)
                }

        let workspaces = LiveRunWorkspaces(
            data: setup.folder,
            forbidden: ForbiddenFolders(
                homeFolder: setup.homeDirectory, configRoot: setup.configRoot.path,
                dataFolder: setup.folder.root.path))

        let parts = RunCoordinatorParts(
            records: StoredRunRecords(database: database), projects: projects,
            config: LiveRunConfigResolver(
                snapshot: { loader.load() }, resolver: resolver, imageSettings: imageSettings),
            agents: DefinitionAgentCatalog(load: { (id: String) throws(AviaryError) in
                try resources.definition(id)
            }),
            images: LiveRunImages(
                store: ImageStore(folder: setup.folder), database: database, guest: guest,
                build: build),
            workspaces: workspaces,
            vms: LiveRunVMHost(manager: live.manager),
            // Ruling T4: the terminal is recorded to `runs/<run-id>/terminal.cast`.
            relays: LiveRunRelays(
                runFolder: { setup.folder.runFolder($0).path },
                recordingStopped: { [log = setup.log] id, reason in
                    log.write("Run \(id.rawValue): \(reason)")
                }),
            freeBytes: { () throws(AviaryError) -> UInt64 in
                try FreeSpace.freeBytes(at: setup.folder.root)
            },
            network: ServeBuild.network,
            // Plan ruling T16, C-16: notes about the agent's state go to the daemon log.
            log: { [log = setup.log] line in log.write(line) })

        let coordinator = RunCoordinator(parts: parts)
        // Plan ruling T5, ADR 0007: the sleep watch and the disk watch run as long as the
        // services do. `close` stops them before the database closes.
        let log = setup.log
        let watches = ServeWatches(
            manager: live.manager, power: SystemPowerSource(),
            freeBytes: { () throws(AviaryError) -> UInt64 in
                try FreeSpace.freeBytes(at: setup.folder.root)
            },
            pauseChanged: { await coordinator.vmPauseChanged(paused: $0) },
            log: { log.write($0) })
        watches.start()

        return ServeServices(
            runs: coordinator, reader: StoredRunReader(database: database),
            config: store,
            effectiveConfig: { (projectId: String, agentId: String) async throws(AviaryError) in
                if !agentId.isEmpty, agentId != ForegroundArguments.firstVersionAgent {
                    throw AviaryError(.notFound, message: "The agent \(agentId) does not exist.")
                }
                var folder: String?
                if !projectId.isEmpty {
                    guard let project = try await records.find(id: projectId) else {
                        throw AviaryError(
                            .notFound, message: "The project \(projectId) does not exist.")
                    }
                    folder = project.path
                }
                return try resolver.resolve(loader.load(), projectFolder: folder).config
                    .canonicalJSON
            },
            outputFolder: { workspaces.movedWorkspace(run: $0)?.path },
            notes: { await coordinator.notes(for: $0) },
            ending: { await coordinator.isEnding($0) },
            listImages: { () async throws(AviaryError) -> [ImageSummary] in
                // The age limit is the global one; a list has no project.
                let maxAge =
                    (try? resolver.resolve(loader.load(), projectFolder: nil))
                    .map { ImageSettings($0.config.settings.images).maxAgeDays }
                    ?? ImageSettings.defaultMaxAgeDays
                return try await ImageListing.read(
                    database, maxAgeDays: maxAge, now: Date().epochMicroseconds)
            },
            images: images,
            recoverBuilds: { () async throws(AviaryError) -> [String] in
                try await live.recoverBuilds()
            },
            sweepStaging: {
                // Plan ruling T16, C-12: `serve` sweeps the leftover temporary files of every
                // `agent-state` folder once at start. `ServeCommand` calls this closure once.
                await sweepAgentStates(dataRoot: setup.folder.root)
                return await live.sweepStaging()
            },
            close: {
                await watches.stop()
                await images.close()
                await live.close()
            })
    }
}

/// Sweeps the agent states' leftover temporary files on a dispatch thread, so the shared pool
/// does not wait on the disk.
private func sweepAgentStates(dataRoot: URL) async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        DispatchQueue.global(qos: .utility).async {
            AgentStateStore.sweepLeftovers(dataRoot: dataRoot)
            done.resume()
        }
    }
}

/// The sleep watch and the disk watch of `aviaryd serve` (ADR 0007, plan ruling T5). After
/// each pause or resume it tells `pauseChanged` every VM paused now, so the runs on them are
/// recorded Paused or Running. The power source and the free space are parameters: a test
/// passes fakes, so no test registers for real power notices or reads the real disk.
final class ServeWatches: Sendable {
    private struct Tasks {
        var started = false
        var stopped = false
        var sleep: Task<Void, Never>?
        var disk: Task<Void, Never>?
        var sync: Task<Void, Never>?
    }

    private let manager: VMManager
    private let power: any PowerSource
    private let freeBytes: @Sendable () throws(AviaryError) -> UInt64
    private let clock: any TelemetryClock
    private let diskInterval: Duration
    private let pauseChanged: @Sendable (Set<VMID>) async -> Void
    private let log: @Sendable (String) -> Void
    private let tasks = Mutex(Tasks())
    private let ticks: AsyncStream<Void>
    private let tick: AsyncStream<Void>.Continuation

    init(
        manager: VMManager, power: any PowerSource,
        freeBytes: @escaping @Sendable () throws(AviaryError) -> UInt64,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        diskInterval: Duration = DiskWatch.defaultInterval,
        pauseChanged: @escaping @Sendable (Set<VMID>) async -> Void,
        log: @escaping @Sendable (String) -> Void
    ) {
        self.manager = manager
        self.power = power
        self.freeBytes = freeBytes
        self.clock = clock
        self.diskInterval = diskInterval
        self.pauseChanged = pauseChanged
        self.log = log
        // Only the latest change matters: the consumer reads the paused set afresh each time.
        (ticks, tick) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    /// Starts both watches. A second call does nothing.
    func start() {
        let first = tasks.withLock { state -> Bool in
            guard !state.started else { return false }
            state.started = true
            return true
        }
        guard first else { return }
        let manager = manager
        let log = log
        let tick = tick
        let sleepWatch = SleepWatch(
            manager: manager, source: power, clock: clock,
            report: { report in
                Self.note(report, log: log)
                tick.yield()
            })
        let diskWatch = DiskWatch(
            manager: manager, freeBytes: freeBytes, clock: clock, interval: diskInterval)
        let clock = clock
        let interval = diskInterval
        let ticks = ticks
        let pauseChanged = pauseChanged
        let sleep = Task {
            do throws(AviaryError) {
                try await sleepWatch.run()
            } catch {
                let reason = error.message
                let effect = "VMs are not paused before the Mac sleeps."
                log("The sleep watch could not start: \(reason) \(effect)")
            }
        }
        // The loop of `DiskWatch.run`, with each outcome logged and passed on.
        let disk = Task {
            var last: DiskWatch.Outcome = .fine
            while !Task.isCancelled {
                let outcome = await diskWatch.check()
                // Spec is silent: a free space that stays unreadable is logged once, not at
                // every check.
                if outcome != last, let line = Self.note(outcome) { log(line) }
                last = outcome
                if outcome != .fine { tick.yield() }
                do {
                    try await clock.sleep(for: interval)
                } catch {
                    return
                }
            }
        }
        // One consumer, so the paused sets reach the coordinator in order. Plan ruling T13
        // (review B-6): a driver pause or resume that lands after its limit changes the paused
        // set too, so it ticks as well.
        let sync = Task {
            await manager.onLateLanding { tick.yield() }
            for await _ in ticks {
                await pauseChanged(Set(await manager.pausedVMs))
            }
        }
        tasks.withLock {
            $0.sleep = sleep
            $0.disk = disk
            $0.sync = sync
        }
    }

    /// Stops both watches and returns when they have ended. The sleep watch answers every
    /// sleep notice it holds and stops the power source. Safe to call more than once.
    func stop() async {
        let running = tasks.withLock { state -> Tasks? in
            defer {
                // A watch stopped before it started never starts.
                state.started = true
                state.stopped = true
            }
            guard state.started, !state.stopped else { return nil }
            return state
        }
        guard let running else { return }
        running.sleep?.cancel()
        running.disk?.cancel()
        await running.sleep?.value
        await running.disk?.value
        tick.finish()
        await running.sync?.value
    }

    private static func note(_ report: SleepWatch.Report, log: @Sendable (String) -> Void) {
        switch report {
        case .pausedForSleep(let change):
            log("The Mac is going to sleep. \(describe(change, done: "Paused"))")
        case .sleepAllowed(let atLimit):
            if atLimit {
                log(
                    "The Mac was allowed to sleep after \(SleepWatch.acknowledgeLimit), before "
                        + "every pause had finished.")
            }
        case .resumedAfterWake(let change):
            log("The Mac woke. \(describe(change, done: "Resumed"))")
        }
    }

    private static func describe(_ change: VMPauseChange, done: String) -> String {
        var text = "\(done): \(names(change.changed))."
        if !change.failed.isEmpty {
            text += " Failed: \(names(change.failed.keys.sorted()))."
        }
        return text
    }

    private static func names(_ ids: [VMID]) -> String {
        ids.isEmpty ? "no VM" : ids.map(\.rawValue).joined(separator: ", ")
    }

    private static func note(_ outcome: DiskWatch.Outcome) -> String? {
        switch outcome {
        case .fine: nil
        case .paused(let ids): "Free disk space is low. Paused: \(names(ids))."
        case .resumed(let ids): "Free disk space is back. Resumed: \(names(ids))."
        case .unreadable(let message): "The free disk space could not be read: \(message)"
        }
    }
}
