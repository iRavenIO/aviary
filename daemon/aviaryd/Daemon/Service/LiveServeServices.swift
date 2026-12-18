import AviaryChanges
import AviaryConfig
import AviaryCredentials
import AviaryGateway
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

/// The `events`, `connections`, `exchanges` and `drop_counters` tables, read for the Timeline
/// and the Network tab (M5). Each call reads in one transaction.
struct StoredEvents: EventReading {
    let database: AviaryDatabase
    /// The blob store beside the database, for `eventBlob`.
    let blobs: BlobStore?

    init(database: AviaryDatabase, blobs: BlobStore? = nil) {
        self.database = database
        self.blobs = blobs ?? BlobStore.beside(database)
    }

    func eventBlob(_ request: EventBlobRequest, run: RunID) async throws(AviaryError)
        -> EventBlobReply
    {
        do {
            let lookup = try await database.read {
                try $0.eventBlobHash(run: run, eventId: request.eventId, name: request.name)
            }
            switch lookup {
            case .noRun: throw DaemonAPI.notFound(run.rawValue)
            case .noEvent:
                throw AviaryError(.notFound, message: "The event does not exist.")
            case .noName:
                throw AviaryError(.notFound, message: "The event has no blob of that name.")
            case .hash(let hash):
                guard let blobs else {
                    throw AviaryError(.internal, message: "The blob store could not be opened.")
                }
                let data = try blobs.get(hash: hash)
                let limit = EventBlobRequest.maxBytes
                return EventBlobReply(data: data.prefix(limit), cut: data.count > limit)
            }
        } catch {
            throw Self.failure(error)
        }
    }

    func events(_ request: EventsRequest, run: RunID) async throws(AviaryError) -> EventsPage {
        do {
            guard let page = try await database.read({ try $0.eventsPage(request, run: run) })
            else { throw DaemonAPI.notFound(run.rawValue) }
            return page
        } catch {
            throw Self.failure(error)
        }
    }

    func allEvents(_ request: AllEventsRequest) async throws(AviaryError) -> AllEventsPage {
        do {
            return try await database.read { try $0.allEventsPage(request) }
        } catch {
            throw Self.failure(error)
        }
    }

    func networkHosts(_ request: NetworkHostsRequest) async throws(AviaryError)
        -> NetworkHostsPage
    {
        do {
            return try await database.read { try $0.networkHostsPage(request) }
        } catch {
            throw Self.failure(error)
        }
    }

    func networkCoverage(run: RunID) async throws(AviaryError) -> NetworkCoverage {
        do {
            guard
                let coverage = try await database.read({ db -> NetworkCoverage? in
                    guard try db.run(id: run) != nil else { return nil }
                    return try db.networkCoverage(run: run)
                })
            else { throw DaemonAPI.notFound(run.rawValue) }
            return coverage
        } catch {
            throw Self.failure(error)
        }
    }

    /// A database error is not sent to the client; it can hold row text.
    private static func failure(_ error: any Error) -> AviaryError {
        (error as? AviaryError)
            ?? AviaryError(.internal, message: "The events could not be read.")
    }
}

enum LiveServeServices {
    static func make(_ setup: ServeSetup) async throws(AviaryError) -> ServeServices {
        try await make(setup, gateways: NoRunGateway())
    }

    /// The services, with `gateways` for the Allow push (ruling G1). The runs task supplies the
    /// real one; until then every push is refused and Allow saves nothing.
    static func make(_ setup: ServeSetup, gateways: any RunGatewayPushing) async throws(AviaryError)
        -> ServeServices
    {
        let base = try await LiveForegroundServices.make(
            ForegroundSetup(
                folder: setup.folder, resources: setup.resources, config: setup.config,
                output: setup.output, log: setup.log))
        guard let live = base as? LiveForegroundServices else {
            await base.close()
            throw AviaryError(.internal, message: "The live services are not the expected ones.")
        }
        do {
            return try await assemble(live, setup, gateways: gateways)
        } catch {
            await live.close()
            throw error
        }
    }

    private static func assemble(
        _ live: LiveForegroundServices, _ setup: ServeSetup, gateways: any RunGatewayPushing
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
            let settings = ImageSettings(resolved.config.settings.images)
            return RunImageSettings(
                image: image, maxAgeDays: settings.maxAgeDays,
                autoRebuild: settings.autoRebuild)
        }

        // The image builds of ruling T14. A build a Queued run waits for (R13) goes through the
        // same registry, so client builds and run builds share one queue and join each other.
        let failedBases = FailedBaseBuilds()
        let images = LiveImageBuilds(
            engine: LiveImageEngine(
                loader: loader, resolver: resolver, records: records, resources: resources,
                golden: golden, base: live.base, guest: guest, database: database),
            database: database, folder: setup.folder, failedBases: failedBases)
        let build:
            @Sendable (String, String, Bool, @escaping @Sendable (String) -> Void)
                async throws(AviaryError) -> Void = { projectId, agentId, start, progress in
                    guard start else { return }
                    try await images.buildForRun(
                        projectId: projectId, agentId: agentId, progress: progress)
                }
        // Ruling K2: what the daemon would build now for a base line, and the base build a run
        // start needs, through the same registry as `buildBase`.
        let baseBuilder = live.base
        let baseExpectation: @Sendable (String, String) -> BaseExpectation? = {
            agentId, definition in
            guard let agent = try? resources.definition(agentId) else { return nil }
            return baseBuilder.expectation(agent: agent, baseDefinition: definition)
        }
        let runBase = LiveRunImages.RunBaseImages(
            expectation: baseExpectation,
            build: { agentId, definition, trigger, progress async throws(AviaryError) in
                try await images.buildBaseForRun(
                    agentId: agentId, baseDefinition: definition, trigger: trigger,
                    progress: progress)
            })

        // Premium plan E4e: golden images. The session driver takes turns with the builds on
        // the build driver's queue; the store the calls use waits with a delete while a session
        // clones the version.
        let findProject: CustomImageStore.ProjectFinder = {
            ProjectLookup.find(folder: $0, in: loader.load())?.projectID
        }
        let sessionDriver = ImageSessionDriver(
            folder: setup.folder,
            store: CustomImageStore(
                folder: setup.folder, database: database, findProject: findProject),
            host: VMManagerSessionHost(manager: live.manager),
            workspace: LiveSessionWorkspace(
                data: setup.folder,
                forbidden: ForbiddenFolders(
                    homeFolder: setup.homeDirectory, configRoot: setup.configRoot.path,
                    dataFolder: setup.folder.root.path),
                rules: { (folder: String) throws(AviaryError) -> SessionCopyRules in
                    let run = try resolver.resolve(loader.load(), projectFolder: folder).config.run
                    return SessionCopyRules(
                        vmLocalNames: run.filesystem?.vmLocal ?? CloneWalk.defaultVMLocalNames,
                        exclude: run.security?.exclude ?? [])
                }),
            queue: live.driver.queue, gateways: LiveBuildGateways(network: live.network),
            notes: { [log = setup.log] line in log.write(line) })
        let goldenImages = LiveGoldenImages(
            store: CustomImageStore(
                folder: setup.folder, database: database, findProject: findProject,
                sourceInUse: { sessionDriver.isSourceInUse($0) }),
            driver: sessionDriver, database: database, folder: setup.folder,
            guestVersion: guest.version,
            agentVersion: { (id: String) throws(AviaryError) -> String in
                try resources.definition(id).install.version
            },
            settings: { (folder: String) async throws(AviaryError) -> GoldenSessionSettings in
                let resolved = try resolver.resolve(loader.load(), projectFolder: folder)
                guard resolved.project?.document?.root["image"] != nil else {
                    return GoldenSessionSettings(
                        baseDefinition: EffectiveImage.linuxBase, network: .base)
                }
                let image = try EffectiveImage(resolved.config)
                return GoldenSessionSettings(
                    baseDefinition: image.base ?? EffectiveImage.linuxBase,
                    network: try BuildNetworkPolicy(image))
            })
        // A crash between the install and the row insert leaves a golden image folder with no
        // row. No session runs yet; folders with a row and links are never touched.
        do {
            for name in try await goldenImages.store.sweepFoldersWithoutRow() {
                setup.log.write("Removed the golden image folder \(name), which had no row.")
            }
        } catch {
            setup.log.write("The golden image folders could not be checked: \(error.message)")
        }

        let workspaces = LiveRunWorkspaces(
            data: setup.folder,
            forbidden: ForbiddenFolders(
                homeFolder: setup.homeDirectory, configRoot: setup.configRoot.path,
                dataFolder: setup.folder.root.path),
            database: database)

        let keychainScope = KeychainScope(
            root: setup.configRoot.path, realRoot: realConfigRoot(),
            previewRoot: realPreviewRoot())
        let credentials = CredentialStore(
            database: database, secrets: KeychainSecretStore(scope: keychainScope))
        // Ruling G5 (premium plan) and C63: only a daemon on the real root or on exactly the
        // preview root reads the sign-in another program keeps on this Mac; a daemon on a test
        // folder never does.
        let hostKeychain = HostKeychainLinks(
            reader: Self.hostKeychainReader(for: keychainScope))
        // Task 15: the gateways of runs, also the target of the Allow push (ruling G1).
        let runGateways = live.runGateways(credentials: credentials, links: hostKeychain)

        // Task K3: the Mac's container image cache, av-registry, one for every run. Its size
        // limit holds before the helper writes and again after each run ends. A missing helper
        // leaves the cache off: every gateway then gets registry port 0.
        let registryStore = RegistryCacheStore(root: setup.folder.registryCache)
        let registryLimit: @Sendable () -> Int64 = {
            RegistryCacheStore.limitBytes(
                gib: (try? resolver.resolve(loader.load(), projectFolder: nil))?
                    .config.settings.images?.containerCacheLimitGiB)
        }
        let registryPlans = live.network.plans
        let registryLog = setup.log
        let registrySupervisor = HelperSupervisor { line in
            registryLog.write("\(line.helper)[\(line.pid)]: \(line.text)")
        }
        registryStore.enforce(limit: registryLimit())
        let registry = await RegistryHelper.start(
            helpersFolder: resources.helpers, sandboxFolder: resources.sandboxProfiles,
            cacheRoot: setup.folder.registryCache, supervisor: registrySupervisor,
            log: { line in registryLog.write(line) },
            onExit: { _ in registryPlans.registryPort = 0 })
        registryPlans.registryPort = registry?.port ?? 0

        // M4 plan task 10b: the final checkpoint and change set of every run. av-diff and
        // diff.sb come from the bundle's Contents/Helpers and Contents/Resources/sandbox, like
        // the gateway helpers.
        let checkpoints = try LiveRunCheckpoints.make(
            data: setup.folder, database: database, manager: live.manager,
            helpers: resources.helpers, sandboxProfiles: resources.sandboxProfiles,
            freeBytes: { () throws(AviaryError) -> UInt64 in
                try FreeSpace.freeBytes(at: setup.folder.root)
            },
            log: { [log = setup.log] line in log.write(line) })

        // M4 plan task 11: the Changes methods. A diff helper that can't be set up leaves
        // `fileDiff` unavailable; the rest works. Start-up recovery (H22, H25, review B-2)
        // runs here, before the listener opens.
        let diffHelper = try? DiffHelper(
            executable: resources.helpers.appendingPathComponent("av-diff").path,
            profile: resources.sandboxProfiles.appendingPathComponent("diff.sb").path)
        let changeForbidden = ChangeService.forbiddenIdentities(
            ForbiddenFolders(
                homeFolder: setup.homeDirectory, configRoot: setup.configRoot.path,
                dataFolder: setup.folder.root.path))
        let changes = ChangeService(
            data: setup.folder, database: database, helper: diffHelper,
            forbidden: changeForbidden)
        for line in await changes.start() { setup.log.write(line) }
        // Review M1: the folders a delete marked and could not remove after its commit. No
        // delete runs yet. Unmarked folders are never touched.
        do {
            let remover = RunDelete(
                database: database, store: BlobStore(folder: setup.folder), data: setup.folder)
            for name in try await remover.sweepDeletedFolders() {
                setup.log.write("Removed the folder of the deleted run \(name).")
            }
        } catch {
            setup.log.write("The folders of deleted runs could not be checked: \(error)")
        }
        // E63: live change sets of runs that are not running were left by a dead daemon.
        do {
            let removed = try await database.write { db in
                let running = Set(try db.activeRuns().filter { $0.state == .running }.map(\.id))
                return try db.removeStaleLiveChangeSets(running: running)
            }
            if removed > 0 { setup.log.write("Removed \(removed) stale live change sets.") }
        } catch {
            setup.log.write("The stale live change sets could not be removed: \(error)")
        }
        // M5 wave 5: when a turn ends, the run's live change set is made (one at a time per run).
        let turnLog = setup.log
        await changes.setLiveLog { line in turnLog.write(line) }
        // E91, E92: the clean-ups a stop cut short are finished, and ended runs with no size
        // are measured. Both walk run folders, so they run after the start; each clean-up
        // holds its project root's claim like any write. Review M2: `close` cancels and awaits
        // this task before the database closes; both loops check for the cancel before each run.
        let startCleanups = Task {
            for line in await changes.cleanUpReadyRuns() { turnLog.write(line) }
            guard !Task.isCancelled else { return }
            for line in await changes.measureUnmeasuredRuns() { turnLog.write(line) }
            guard !Task.isCancelled else { return }
            // Review 1, H1: base versions a run held at the last build go once no run holds them.
            for id in await baseBuilder.applyRetentionToAllLines() {
                turnLog.write("Removed the base image version \(id), which no run uses.")
            }
        }
        // E82: the runs' standby clocks hear of the gateway's records, follow the agent's turns
        // (review M1) and wait for a live change set.
        let standby = StandbyClocks()
        // Amendment C68: the turn gate of applies during a run follows the same turn signals.
        standby.setApplyGate(changes.applyGate)
        standby.listen(to: live.sink)

        let allow = LiveAllowRules(
            store: store, root: setup.configRoot, gateways: runGateways, database: database,
            log: { [log = setup.log] line in log.write(line) },
            agentOptions: { id in
                (try? resources.definition(id))?.modelOptions ?? .none
            },
            agentSignInWays: { id in
                (try? resources.definition(id)).map {
                    RunSignIn.wayIds(RunAgentCredential.from($0))
                } ?? []
            },
            agentHookSets: { id in
                (try? resources.definition(id))?.context?.hookSets ?? []
            })

        // Next version plan, task C3: the one request book of the daemon. A run's facts are read
        // from its frozen configuration and its live network mode; a run that is not Running
        // with a gateway raises nothing and can't be answered with a rule.
        let accessForbidden = ForbiddenFolders(
            homeFolder: setup.homeDirectory, configRoot: setup.configRoot.path,
            dataFolder: setup.folder.root.path)
        let accessReader = StoredRunReader(database: database)
        // Shared folder plan, W4: the project-level list of allowed protected paths.
        let allowedPaths = ProjectAllowedPaths(fileFor: { id in
            setup.configRoot.projectFilePath(id: id).map {
                ($0 as NSString).deletingLastPathComponent + "/allowed-paths.json"
            }
        })
        let desktopHooks = DesktopAccessHooks()
        let access = LiveAccessRequests(
            rules: allow,
            facts: { id in
                guard let run = try? await accessReader.get(id) else {
                    AccessEvents.systemLine("access: run \(id.rawValue) not found")
                    return nil
                }
                guard run.state == .running else {
                    AccessEvents.systemLine(
                        "access: run \(id.rawValue) is \(run.state.rawValue), not running")
                    return nil
                }
                // A path request (W4) is answered in the guest; it needs no gateway. Host and
                // port answers still need one: without it their rule cannot be written.
                guard runGateways.livePolicy(run: id) != nil || run.filesystemMode == .direct
                else {
                    AccessEvents.systemLine("access: run \(id.rawValue) has no live gateway")
                    return nil
                }
                let mode = await allow.networkMode(run: run)
                return (
                    run,
                    AccessRule.facts(
                        run: run, mode: mode, forbidden: accessForbidden, paths: allowedPaths,
                        desktopRoots: await desktopHooks.roots(of: id))
                )
            },
            events: AccessEvents(
                store: { event in
                    do {
                        _ = try await database.write { try $0.appendEvent(event) }
                    } catch {
                        AccessEvents.systemLine(
                            "the event of run \(event.runId.rawValue) was not written")
                    }
                },
                line: AccessEvents.systemLine),
            waker: AppWaker(appContents: setup.appContents), paths: allowedPaths,
            desktopHooks: desktopHooks)
        live.sink.setRefusedHost { run, host, port, _ in
            // The port holds the scheme (`AccessRule.rule`); the plain mark adds nothing. The
            // gate decides in memory before any task or database read (review S3).
            access.offerRefused(run: run, host: host, port: port)
        }

        // E70: the share watcher of each run records the versions of its files.
        let history = FileHistoryService(
            data: setup.folder, database: database, helper: diffHelper,
            log: { [log = setup.log] line in log.write(line) })
        // A diff cut short by a crash leaves copies of file content: remove them.
        history.sweepStaleWork()

        let parts = RunCoordinatorParts(
            records: StoredRunRecords(database: database), projects: projects,
            config: LiveRunConfigResolver(
                snapshot: { loader.load() }, resolver: resolver, imageSettings: imageSettings),
            agents: DefinitionAgentCatalog(
                load: { (id: String) throws(AviaryError) in
                    try resources.definition(id)
                },
                hookSet: { try resources.hookSetSettings(agent: $0, set: $1) }),
            images: LiveRunImages(
                store: ImageStore(folder: setup.folder), database: database, guest: guest,
                build: build, base: runBase, failedBases: failedBases,
                customImages: CustomImageStore(
                    folder: setup.folder, database: database,
                    findProject: { ProjectLookup.find(folder: $0, in: loader.load())?.projectID })),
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
            gateways: runGateways,
            // Plan ruling T16, C-16: notes about the agent's state go to the daemon log.
            log: { [log = setup.log] line in log.write(line) },
            checkpoints: checkpoints, history: history,
            cleanup: AccessEndAtRunEnd(
                inner: RegistryCacheLimitAtRunEnd(
                    inner: BaseRetentionAtRunEnd(inner: changes, base: baseBuilder),
                    store: registryStore, limit: registryLimit),
                access: access))

        var standbyParts = parts
        standbyParts.standby = standby
        // Stage E review: the Mac sync shares the change service's gate (S1) and its forbidden
        // folders (N1).
        let macCopy = LiveMacCopyWatchers(gate: changes.macSyncGate, forbidden: changeForbidden)
        standbyParts.macCopy = macCopy
        // Migration 11: a resume of a run whose Changes are not decided carries them.
        standbyParts.carrier = changes
        // Amendment C71: the person's own MCP files, read at the start of a run whose
        // configuration sets a server to connect or copy. The home is the setup's, so a test
        // setup never reads the real one.
        let mcpHome = setup.homeDirectory
        standbyParts.hostMcpRead = {
            HostMcpReader.read(
                claudeUserFile: mcpHome + "/.claude.json",
                codexFile: mcpHome + "/.codex/config.toml")
        }
        // Design C72: the read-only notebook copy of a linked pair at a run's start.
        let memoryRoot = setup.folder.root.path
        let memoryNotebooks = MemoryNotebookStore(storageRoot: memoryRoot)
        standbyParts.memoryNotebook = { projectId, agentId in
            await LiveMemory.notebook(
                database: database, notebooks: memoryNotebooks, projectId: projectId,
                agentId: agentId)
        }
        // Design C72: at a run's end the saved memory of a linked pair becomes proposals.
        let offerReader = AgentStateMemoryReader(store: AgentStateStore(storageRoot: memoryRoot))
        let offerProposals = MemoryProposals(
            database: database, notebooks: memoryNotebooks, now: { Date().epochMicroseconds })
        standbyParts.memoryOffer = { runId, projectId, agentId in
            await LiveMemory.offer(
                database: database, reader: offerReader, proposals: offerProposals,
                places: (try? resources.definition(agentId)).map(MemoryAgentPlaces.from),
                runId: runId, projectId: projectId, agentId: agentId)
        }
        // Next version plan, task C6: the agent's own access requests go to the one book.
        standbyParts.allowedPaths = { allowedPaths.allowed(project: $0) }
        // Desktop SSH plan, D3b: the person's key pair, made at the first run that asks for it.
        let sshKeys = SSHKeyPair(dataRoot: setup.folder.root.path)
        standbyParts.sshPublicKey = { () throws(AviaryError) -> String in try sshKeys.publicKey() }
        // Task D3c: the Desktop run's folders and the optional list that narrows them. The file
        // is read at each start of the run and never created by Aviary.
        standbyParts.desktop = DesktopRunSetup(
            home: setup.homeDirectory, settingsFile: setup.folder.root.path + "/desktop.json")
        standbyParts.accessAsk = { run, request in
            await access.answerForAgent(run: run, request)
        }
        let coordinator = RunCoordinator(parts: standbyParts)

        live.sink.setTurnEnd { run, turn in
            // Amendment C68: the number of the turn that ended, before its listing is made.
            changes.applyGate.turnNumbered(run: run, turn: turn)
            let blocked = standby.begin(.changeSet, run: run)
            Task {
                defer { blocked?.end(.changeSet) }
                if let line = await changes.refreshLive(run: run, turn: turn) {
                    turnLog.write(line)
                }
                // Review L5: a refresh that came too soon runs as a trailing one within the
                // live gap. The block lasts that long, so the trailing one never meets a frozen
                // VM; the block's end then gives it a full idle limit more.
                try? await Task.sleep(for: ChangeService.defaultLiveGap)
            }
        }
        // Plan ruling T5, ADR 0007: the sleep watch and the disk watch run as long as the
        // services do. `close` stops them before the database closes.
        let log = setup.log
        let watches = ServeWatches(
            manager: live.manager, power: SystemPowerSource(),
            freeBytes: { () throws(AviaryError) -> UInt64 in
                try FreeSpace.freeBytes(at: setup.folder.root)
            },
            pauseChanged: { await coordinator.vmPauseChanged($0) },
            log: { log.write($0) })
        watches.start()

        await cleanCredentials(credentials, setup: setup)

        let mcp = LiveMcpServers(
            store: store, root: setup.configRoot, homeDirectory: setup.homeDirectory,
            projectId: { ProjectLookup.find(folder: $0, in: store.loader.load())?.projectID })

        var services = ServeServices(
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
            setRunLabel: { (id: RunID, title: String??, pinned: Bool?) async throws(AviaryError) in
                do {
                    try await database.write {
                        try $0.setRunLabel(id: id, title: title, pinned: pinned)
                    }
                } catch {
                    throw (error as? AviaryError)
                        ?? AviaryError(.internal, message: "The run label could not be saved.")
                }
            },
            importFiles: { (id: RunID, files: [RunFileInbox.File]) async throws(AviaryError) in
                let vm = try await coordinator.inboxVM(id)
                let share: URL
                do {
                    share = try setup.folder.shareFolder(vm)
                } catch {
                    throw AviaryError(.internal, message: "The run's share is not there.")
                }
                let inbox = RunFileInbox(
                    share: share,
                    freeBytes: { () throws(AviaryError) -> UInt64 in
                        try FreeSpace.freeBytes(at: setup.folder.root)
                    })
                // Review finding 5: the run must still be Running on the same VM after the copy.
                return try await inbox.importFilesDetached(
                    files,
                    stillRunning: { () async throws(AviaryError) in
                        let now = try await coordinator.inboxVM(id)
                        guard now == vm else { throw RunCoordinator.notRunningForFiles(id) }
                    })
            },
            globalImageSettings: {
                // The global values (ruling L8): a list and the app's base build have no
                // project. Nil when the configuration does not load.
                (try? resolver.resolve(loader.load(), projectFolder: nil))
                    .map { ImageSettings($0.config.settings.images) }
            },
            listImages: { (maxAge: Int) async throws(AviaryError) -> [ImageSummary] in
                // The base of the one agent and the one base definition of v1 (ruling K2).
                let bases = [
                    baseExpectation(ForegroundArguments.firstVersionAgent, EffectiveImage.linuxBase)
                ].compactMap { $0 }
                let imageStore = ImageStore(folder: setup.folder)
                return try await ImageListing.read(
                    database, maxAgeDays: maxAge, now: Date().epochMicroseconds, bases: bases,
                    hasDisk: { imageStore.hasDisk($0) })
            },
            images: images,
            agentCredentials: { id in
                (try? resources.definition(id)).map { RunAgentCredential.from($0) }
            },
            credentials: StoredCredentials(store: credentials),
            hostKeychain: hostKeychain,
            hostFiles: .live,
            allow: allow, mcp: mcp,
            changes: changes,
            events: StoredEvents(database: database),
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
                // Section 1.9: an open image session ends with the daemon; its VM stops and its
                // folders go before the VM manager and the database close.
                await goldenImages.endAll()
                await watches.stop()
                // Review M2: the clean-ups and measures stop, and the one in progress ends,
                // before the database closes.
                await changes.stop()
                startCleanups.cancel()
                await startCleanups.value
                await coordinator.stopCleanups()
                await images.close()
                await registry?.stop()
                await live.close()
            })
        services.goldenImages = goldenImages
        services.sshKeyPath = { () throws(AviaryError) -> String in
            try sshKeys.privateKeyPathMakingPair()
        }
        // Task D8: the app shows and edits the Desktop run's folders.
        desktopHooks.set(
            roots: { await coordinator.desktopRunRoots($0) },
            always: { (run, folder) async throws(AviaryError) in
                try await coordinator.addDesktopWritable(run: run, folder: folder)
            })
        services.desktopRoots = { () async throws(AviaryError) -> DesktopRootsReply in
            let now = try await coordinator.desktopRoots()
            return Self.desktopReply(now, writable: try await coordinator.desktopWritable())
        }
        services.setDesktopRoots = {
            (list: [String]) async throws(AviaryError) -> DesktopRootsReply in
            let now = try await coordinator.setDesktopRoots(list)
            return Self.desktopReply(now, writable: try await coordinator.desktopWritable())
        }
        services.removeDesktopWritable = {
            (folder: String) async throws(AviaryError) -> DesktopRootsReply in
            try await coordinator.removeDesktopWritable(folder)
            let now = try await coordinator.desktopRoots()
            return Self.desktopReply(now, writable: try await coordinator.desktopWritable())
        }
        // Task C3: task C6 reaches the book as `(services.accessRequests as? LiveAccessRequests)`.
        services.accessRequests = access
        // Next version plan, E6: "Take the Mac's" on the run's live Mac sync.
        let macSyncReader = StoredRunReader(database: database)
        services.macSync = LiveMacSync(
            isRunning: { id in
                guard let run = try? await macSyncReader.get(id), run.state == .running else {
                    return false
                }
                return await coordinator.activeRuns.contains(id)
            },
            watchers: macCopy)
        // Next version plan, K5: a run's containers and the Mac's image cache of K3.
        services.containers = LiveContainers(coordinator: coordinator, store: registryStore)
        // Design C72. Spec is silent: the overview lists the bundled agents only.
        services.memory = LiveMemory(
            database: database, dataRoot: memoryRoot, agentIds: V1Defaults.bundledAgentIDs,
            places: { id in (try? resources.definition(id)).map(MemoryAgentPlaces.from) },
            now: { Date().epochMicroseconds })
        return services
    }
}

extension LiveServeServices {
    /// The XPC reply for the coordinator's Desktop folders.
    static func desktopReply(
        _ now: (roots: [String], custom: Bool, skipped: [DesktopSkippedRoot], running: Bool),
        writable: [String] = []
    ) -> DesktopRootsReply {
        DesktopRootsReply(
            roots: now.roots, custom: now.custom,
            skipped: now.skipped.map { DesktopSkippedFolder(path: $0.path, reason: $0.reason) },
            running: now.running, writable: writable)
    }

    /// The reader of the sign-in other programs keep on this Mac: the Keychain only when the
    /// scope says so (`KeychainScope.readsHostSignIn`), otherwise a reader that refuses.
    static func hostKeychainReader(for scope: KeychainScope) -> any HostKeychainReading {
        scope.readsHostSignIn ? SecurityHostKeychainReader() : RefusingHostKeychainReader()
    }
}

/// C63: `<real home>/.aviary-preview`, the root the preview build uses, from the user database
/// like `realConfigRoot()`. With no entry it names no folder, so no root matches it.
func realPreviewRoot() -> String {
    guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else {
        return "/nonexistent/aviary-no-home-folder/.aviary-preview"
    }
    return String(cString: directory) + "/.aviary-preview"
}

/// Ruling G19, A-5: deletes the Keychain items that have no row in `credentials`, once at start.
/// The configuration root under the real home folder of the process user, from the user
/// database: not `HOME` and not `ServeSetup.homeDirectory`, which a test or a Debug option may
/// set. With no entry the result names no folder, so every root gets a scope of its own.
func realConfigRoot() -> String {
    guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else {
        return "/nonexistent/aviary-no-home-folder"
    }
    return ConfigRoot(homeDirectory: String(cString: directory)).path
}

/// Removes the Keychain items of this root's scope that have no row (ruling G19, A-5). It runs
/// for every root: the store sees only its own scope (`KeychainScope`), so a daemon on another
/// root cannot take the real root's slots for orphans.
private func cleanCredentials(_ store: CredentialStore, setup: ServeSetup) async {
    do {
        let removed = try await store.removeOrphanSecrets()
        if !removed.isEmpty {
            setup.log.write(
                "Removed \(removed.count) Keychain item(s) with no credential record: "
                    + removed.map(\.rawValue).joined(separator: ", ") + ".")
        }
    } catch {
        let reason = (error as? AviaryError)?.message ?? "the Keychain could not be read"
        setup.log.write("The credential cleanup did not run: \(reason)")
    }
}

/// The credential slots of ruling G14, over the store and the Keychain.
struct StoredCredentials: CredentialManaging {
    let store: CredentialStore

    func set(_ credential: CheckedCredential, secret: Secret) async throws(AviaryError)
        -> CredentialSummary
    {
        do {
            try await store.set(
                slot: credential.slot, label: credential.label, kind: credential.kind,
                hosts: credential.hosts, placeholderPrefix: credential.placeholderPrefix,
                secret: secret)
        } catch {
            throw DaemonAPI.credentialError(error)
        }
        guard let listed = try await list().first(where: { $0.slot == credential.slot.rawValue })
        else {
            throw AviaryError(.internal, message: "The credential slot was saved but not found.")
        }
        return listed
    }

    func remove(_ slot: SlotName) async throws(AviaryError) {
        do {
            try await store.remove(slot: slot)
        } catch {
            throw DaemonAPI.credentialError(error)
        }
    }

    func list() async throws(AviaryError) -> [CredentialSummary] {
        do {
            return try await store.listWithSecretState().map(Self.summary)
        } catch {
            throw DaemonAPI.credentialError(error)
        }
    }

    static func summary(_ listing: CredentialListing) -> CredentialSummary {
        let slot = listing.slot
        let header: String
        switch slot.kind {
        case .header(let name, _): header = name
        case .basicAuth: header = "authorization"
        }
        return CredentialSummary(
            slot: slot.name.rawValue, label: slot.label,
            kind: slot.kind == .basicAuth ? .basic : .header, header: header,
            formatPrefix: slot.kind.formatPrefix, hosts: slot.hosts,
            placeholderPrefix: slot.placeholderPrefix, hasSecret: listing.hasSecret,
            createdAt: slot.createdAt, lastUsedAt: slot.lastUsedAt)
    }
}

/// Allow (spec 10.11, 13.8; ruling G1). The rule goes to `run.network.allow` of the run's
/// Project file, the level spec 10.11 names (the Agent level is deferred, ADR 0006).
///
/// Order: the edited file text is checked by the configuration's own three passes, then the
/// rule is pushed to the run's gateway, then the file is saved atomically by `ConfigStore`. A
/// refused rule, a run that is not Running and a failed push leave the file unchanged. Only a
/// save that fails after the push leaves the rule in force for this run but not saved, and the
/// error says so.
struct LiveAllowRules: AllowRuleAdding, AccessRuleActing {
    let store: ConfigStore
    let root: ConfigRoot
    let gateways: any RunGatewayPushing
    /// Where each add and removal is written as an event (ruling E32), and where an ended run's
    /// added rules are read from. Nil in a test that needs neither.
    var database: AviaryDatabase?
    /// One line for the daemon log; a failed event write is reported here.
    var log: @Sendable (String) -> Void = { _ in }
    /// How an agent takes a model and an effort level, from its definition (amendment C33).
    /// `.none` for an agent whose definition cannot be read or names neither.
    var agentOptions: @Sendable (String) -> AgentModelOptions = { _ in .none }
    /// The sign-in way ids of an agent's definition, in its order (wave 14, ruling N6). Empty
    /// for an agent whose definition cannot be read or has no credentials block.
    var agentSignInWays: @Sendable (String) -> [String] = { _ in [] }
    /// The `context.hookSets` of an agent's definition (stage 3, ruling S4). Empty for an agent
    /// whose definition cannot be read or names none.
    var agentHookSets: @Sendable (String) -> [String] = { _ in [] }
    /// One at a time: an add and a remove each read the project file, change the gateway and
    /// write the file, so two of them at once would lose one edit (review L6). Copies of this
    /// value share the gate.
    let gate = AsyncGate()

    func add(_ rule: GatewayRule, written: ConfigRule, run: Run) async throws(AviaryError)
        -> AllowRuleReply
    {
        await gate.acquire()
        defer { gate.release() }
        return try await addLocked(rule, written: written, run: run)
    }

    func remove(ruleId: String, run: Run) async throws(AviaryError) -> RemoveRuleReply {
        await gate.acquire()
        defer { gate.release() }
        return try await removeLocked(ruleId: ruleId, run: run)
    }

    /// The path of `add` for this run only (task C3, answers `once` and `session`): the rule is
    /// pushed to the run's gateway and the event written; the project file is not touched. The
    /// caller has made the rule with `AccessRule.rule`.
    func addForRun(_ rule: GatewayRule, run: Run) async throws(AviaryError) {
        await gate.acquire()
        defer { gate.release() }
        try await gateways.push(allowRule: rule, run: run.id)
        await writeRuleEvent(run: run.id, note: "rule-added", ruleId: rule.id, host: rule.host)
    }

    private func addLocked(_ rule: GatewayRule, written: ConfigRule, run: Run)
        async throws(AviaryError)
        -> AllowRuleReply
    {
        guard let path = root.projectFilePath(id: run.projectId) else {
            throw AviaryError(
                .invalidState, message: "The run \(run.id.rawValue) has no project file.")
        }
        let file = try await store.read(path: path)
        guard file.diagnostics.isEmpty else {
            throw AviaryError.configInvalid(
                file.diagnostics,
                message: "The project file has problems, so the rule was not added. Fix the file "
                    + "first.")
        }
        let text = try AllowRuleFile.adding(written, to: file.text, path: path)
        let problems = try await store.validate(path: path, text: text)
        guard problems.isEmpty else {
            throw AviaryError.configInvalid(
                problems, message: "The rule was not added: the project file would not be valid.")
        }
        try await gateways.push(allowRule: rule, run: run.id)
        await writeRuleEvent(run: run.id, note: "rule-added", ruleId: rule.id, host: rule.host)
        do {
            _ = try await store.save(path: path, text: text, baseHash: file.hash)
        } catch {
            throw AviaryError(
                error.code,
                message: "The rule \(rule.id) is in force for run \(run.id.rawValue) until it "
                    + "ends, but it was not saved in the project file: \(error.message)")
        }
        return AllowRuleReply(runId: run.id.rawValue, ruleId: rule.id, file: path)
    }

    /// Takes a rule that was added during a live run out of the gateway, then out of the project
    /// file when the file holds it (the add wrote it there for later runs, so the removal takes
    /// it out for later runs). The gateway decides first: a start rule, a rule with a credential
    /// and an unknown id are refused there, and the file stays as it is. A file that cannot be
    /// edited does not hold the removal back: the rule is already out of this run, and the error
    /// says that the file still has it.
    private func removeLocked(ruleId: String, run: Run) async throws(AviaryError)
        -> RemoveRuleReply
    {
        guard let live = gateways.livePolicy(run: run.id) else {
            throw AviaryError(
                .invalidState,
                message: "The run \(run.id.rawValue) has no running network gateway.")
        }
        guard let held = live.rules.first(where: { $0.rule.id == ruleId }) else {
            throw AviaryError(.notFound, message: "The run has no rule with the id \(ruleId).")
        }
        // The file text is prepared before anything changes.
        var edit: (path: String, text: String, hash: String)?
        var fileProblem: String?
        if held.removable, let path = root.projectFilePath(id: run.projectId) {
            do {
                let file = try await store.read(path: path)
                if file.diagnostics.isEmpty,
                    let text = try AllowRuleFile.removing(id: ruleId, from: file.text, path: path)
                {
                    let problems = try await store.validate(path: path, text: text)
                    if problems.isEmpty {
                        edit = (path, text, file.hash)
                    } else {
                        fileProblem = "the project file would not be valid without it"
                    }
                } else if !file.diagnostics.isEmpty {
                    fileProblem = "the project file has problems"
                }
            } catch {
                fileProblem = error.message
            }
        }
        try await gateways.push(removeRule: ruleId, run: run.id)
        await writeRuleEvent(
            run: run.id, note: "rule-removed", ruleId: ruleId, host: held.rule.host)
        if let edit {
            do {
                _ = try await store.save(path: edit.path, text: edit.text, baseHash: edit.hash)
            } catch {
                fileProblem = error.message
            }
        }
        if let fileProblem {
            throw AviaryError(
                .invalidState,
                message: "The rule \(ruleId) is removed for run \(run.id.rawValue), but it "
                    + "is still in the project file: \(fileProblem).")
        }
        return RemoveRuleReply(runId: run.id.rawValue, ruleId: ruleId, file: edit?.path)
    }

    /// What the run may do. A live run reads its gateway; an ended run reads the configuration
    /// stored with it, and the rules its events say were added.
    func policy(run: Run) async throws(AviaryError) -> RunPolicyReply {
        let live = gateways.livePolicy(run: run.id)
        let permission = await currentPermission(run: run)
        let model = await currentModel(run: run)
        if let live {
            let rules = live.rules.map { entry in
                RunPolicyRule(
                    id: entry.rule.id, host: entry.rule.host, port: entry.rule.port,
                    methods: entry.rule.methods, paths: entry.rule.paths,
                    hasCredential: entry.hasCredential, addedDuringRun: entry.addedDuringRun,
                    removable: entry.removable)
            }
            return RunPolicyReply(
                live: true, profile: run.profile,
                networkMode: Self.networkMode(live.mode), rules: rules,
                credentialSlots: live.credentialSlots, filesystemMode: run.filesystemMode,
                changeApplyMode: run.changeApply, agentPermissionMode: permission,
                agentPermissionsFixedByOpenMode: Self.openModeFixesPermissions,
                networkModeChangeable: true, agentModel: model.model, agentEffort: model.effort,
                agentModels: model.models, agentEffortLevels: model.levels)
        }
        var rules = StoredPolicy.rules(of: run.effectiveConfig)
        var changes: [RuleChange] = []
        var endedMode = run.networkMode
        if let database {
            do {
                changes = try await database.read { try $0.ruleChanges(run: run.id) }
                endedMode = try await Self.lastMode(run: run, database: database)
            } catch {
                throw AviaryError(.internal, message: "The run's rules could not be read.")
            }
        }
        // The last change of an id decides; a rule removed again is not listed.
        var added: [String: String] = [:]
        var order: [String] = []
        for change in changes {
            if change.added {
                if added[change.ruleId] == nil { order.append(change.ruleId) }
                added[change.ruleId] = change.host
            } else {
                added[change.ruleId] = nil
                order.removeAll { $0 == change.ruleId }
            }
        }
        for id in order where !rules.contains(where: { $0.id == id }) {
            rules.append(
                RunPolicyRule(id: id, host: added[id] ?? "", addedDuringRun: true))
        }
        var slots: [String] = []
        for name in StoredPolicy.slots(of: run.effectiveConfig) where !slots.contains(name) {
            slots.append(name)
        }
        return RunPolicyReply(
            live: false, profile: run.profile, networkMode: endedMode, rules: rules,
            credentialSlots: slots, filesystemMode: run.filesystemMode,
            changeApplyMode: run.changeApply, agentPermissionMode: permission,
            agentPermissionsFixedByOpenMode: Self.openModeFixesPermissions,
            networkModeChangeable: false, agentModel: model.model, agentEffort: model.effort,
            agentModels: model.models, agentEffortLevels: model.levels)
    }

    /// Amendment C12 opens the agent's network rules in open mode and nothing else, so open
    /// mode fixes no permission setting and this stays false. It is a constant, not a guess:
    /// if a later ruling fixes the value, set it here and the change is refused with a sentence
    /// that names open mode.
    static let openModeFixesPermissions = false

    /// The setting as the project file holds it now, else as the run froze it, else `ask`.
    private func currentPermission(run: Run) async -> AgentPermissionMode {
        if let path = root.projectFilePath(id: run.projectId),
            let file = try? await store.read(path: path), file.diagnostics.isEmpty,
            let url = Optional(URL(fileURLWithPath: path)),
            let value = AgentPermissionFile.skipPermissions(in: file.text, url: url)
        {
            return value ? .skip : .ask
        }
        if case .object(let root)? = run.effectiveConfig, case .object(let inner)? = root["run"],
            case .object(let agent)? = inner["agent"], case .bool(true)? = agent["skipPermissions"]
        {
            return .skip
        }
        return .ask
    }

    func networkMode(run: Run) async -> NetworkMode {
        if let live = gateways.livePolicy(run: run.id) {
            return Self.networkMode(live.mode)
        }
        guard let database else { return run.networkMode }
        // A failed read keeps the mode the run started with; the summary still answers.
        return (try? await Self.lastMode(run: run, database: database)) ?? run.networkMode
    }

    /// The mode of the run's last switch, else the mode it started in (review L4).
    private static func lastMode(run: Run, database: AviaryDatabase) async throws -> NetworkMode {
        guard let last = try await database.read({ try $0.lastModeChange(run: run.id) }),
            let mode = NetworkMode(rawValue: last)
        else { return run.networkMode }
        return mode
    }

    func setNetworkMode(_ mode: NetworkMode, run: Run) async throws(AviaryError)
        -> SetNetworkModeReply
    {
        await gate.acquire()
        defer { gate.release() }
        let wanted = Self.gatewayMode(mode)
        // The mode the run already has: nothing is sent and nothing is written (review L3).
        if let live = gateways.livePolicy(run: run.id), live.mode == wanted {
            return SetNetworkModeReply(runId: run.id.rawValue, mode: mode)
        }
        let old = try await gateways.push(setMode: wanted, run: run.id)
        let from = Self.networkMode(old).rawValue
        await writeEvent(
            run: run.id, summary: "Network mode: \(from) to \(mode.rawValue)",
            attrs: [
                "note": .string("mode-changed"), "from": .string(from),
                "to": .string(mode.rawValue),
            ])
        return SetNetworkModeReply(runId: run.id.rawValue, mode: mode)
    }

    /// The gateway's mode for a run's network mode (amendment C65 adds `blocked`, C71
    /// `agentMcp`; task J4 pushes the MCP hosts and the Mac forwards with it).
    static func gatewayMode(_ mode: NetworkMode) -> GatewayMode {
        switch mode {
        case .allowlist: .allowlist
        case .open: .open
        case .blocked: .blocked
        case .agentMcp: .agentMcp
        }
    }

    /// The run's network mode for the gateway's mode.
    static func networkMode(_ mode: GatewayMode) -> NetworkMode {
        switch mode {
        case .allowlist: .allowlist
        case .open: .open
        case .blocked: .blocked
        case .agentMcp: .agentMcp
        }
    }

    func setAgentPermissions(_ mode: AgentPermissionMode, run: Run) async throws(AviaryError)
        -> SetAgentPermissionsReply
    {
        if Self.openModeFixesPermissions {
            throw AviaryError(
                .invalidState,
                message: "Open network mode fixes the agent's permissions, so they cannot change.")
        }
        guard mode != .acceptEdits else {
            throw AviaryError(
                .invalidState,
                message: "The permission setting acceptEdits is not available: no agent file and "
                    + "no configuration value of this version of Aviary back it. Use ask or skip.")
        }
        await gate.acquire()
        defer { gate.release() }
        guard let path = root.projectFilePath(id: run.projectId) else {
            throw AviaryError(
                .invalidState, message: "The run \(run.id.rawValue) has no project file.")
        }
        let file = try await store.read(path: path)
        guard file.diagnostics.isEmpty else {
            throw AviaryError.configInvalid(
                file.diagnostics,
                message: "The project file has problems, so the setting was not saved. Fix the "
                    + "file first.")
        }
        let before = AgentPermissionFile.skipPermissions(
            in: file.text, url: URL(fileURLWithPath: path))
        // The value the file already has: no write and no event (review L3).
        if (before ?? false) == (mode == .skip) {
            return SetAgentPermissionsReply(
                runId: run.id.rawValue, mode: mode, fixedByOpenMode: false)
        }
        let text = try AgentPermissionFile.setting(
            skipPermissions: mode == .skip, in: file.text, path: path)
        if text != file.text {
            let problems = try await store.validate(path: path, text: text)
            guard problems.isEmpty else {
                throw AviaryError.configInvalid(
                    problems,
                    message: "The setting was not saved: the project file would not be valid.")
            }
            _ = try await store.save(path: path, text: text, baseHash: file.hash)
        }
        let from = (before ?? false) ? "skip" : "ask"
        await writeEvent(
            run: run.id, summary: "Agent permissions: \(mode.rawValue), from the next start",
            attrs: [
                "note": .string("agent-permissions-changed"), "from": .string(from),
                "to": .string(mode.rawValue),
            ])
        return SetAgentPermissionsReply(runId: run.id.rawValue, mode: mode, fixedByOpenMode: false)
    }

    /// The model and effort the project file holds now, and the choices of the run's agent
    /// (amendment C33). A value the agent's definition would not pass is still shown as the file
    /// holds it, so the person sees it and can change it.
    private func currentModel(run: Run) async -> (
        model: String?, effort: String?, models: [String]?, levels: [String]?
    ) {
        let options = agentOptions(run.agentId)
        var model: String?
        var effort: String?
        if let path = root.projectFilePath(id: run.projectId),
            let file = try? await store.read(path: path), file.diagnostics.isEmpty
        {
            let url = URL(fileURLWithPath: path)
            model = AgentPermissionFile.string("model", in: file.text, url: url)
            effort = AgentPermissionFile.string("effort", in: file.text, url: url)
        }
        return (
            model, effort, options.takesModel ? options.models : nil,
            options.takesEffort ? options.effortLevels : nil
        )
    }

    /// One `system` event of the host: who changed what and when (ruling E32). A failed write is
    /// logged nowhere and never fails the change, which is already in force.
    private func writeRuleEvent(run: RunID, note: String, ruleId: String, host: String) async {
        let text = note == "rule-added" ? "Rule added: \(host)" : "Rule removed: \(host)"
        await writeEvent(
            run: run, summary: text,
            attrs: ["note": .string(note), "ruleId": .string(ruleId), "host": .string(host)])
    }

    func writeEvent(run: RunID, summary: String, attrs: [String: RecordJSON]) async {
        guard let database else { return }
        let event = Event(
            runId: run, id: 0, ts: Date().epochMicroseconds, kind: .system, source: .hostVM,
            trust: .host, summary: Event.truncatedSummary(summary), status: .ok,
            attrs: .object(attrs))
        do {
            _ = try await database.write { try $0.appendEvent(event) }
        } catch {
            log("The event \"\(event.summary)\" of run \(run.rawValue) was not written.")
        }
    }
}

/// Reads and sets one key `run.<section>.<key>` in a project file's text: `run.agent`'s
/// `skipPermissions` (amendment C18), `model` and `effort` (amendment C33), and the keys of
/// `setProjectSetting` (ruling L2), keeping every other line and comment. A present key is
/// rewritten in place or, for a removal, taken out; a missing key is added under the deepest of
/// `run` and `<section>` that exists, or at the end of the file. A scalar is written on the
/// key's line; a list as a flow sequence on the key's line, and a block sequence's item lines
/// are replaced. Anything unusual (a flow mapping, a value of another type, a value on more
/// than one line, an anchor or alias) is refused. Every edit is parsed again before it is
/// returned: the key must hold exactly the value, and nothing else in the file may differ.
enum AgentPermissionFile {
    /// A value to write. A string is written in double quotes with `\` and `"` escaped; one
    /// with a control character or a YAML line break is refused.
    enum Scalar: Equatable {
        case bool(Bool)
        case string(String)
        case int(Int)
        case list([String])

        var yaml: String? {
            switch self {
            case .bool(let value): return value ? "true" : "false"
            case .int(let value): return String(value)
            case .string(let value): return Self.quoted(value)
            case .list(let items):
                var parts: [String] = []
                for item in items {
                    guard let text = Self.quoted(item) else { return nil }
                    parts.append(text)
                }
                return "[" + parts.joined(separator: ", ") + "]"
            }
        }

        /// A YAML double-quoted scalar, or nil for text that no single line can hold safely.
        static func quoted(_ text: String) -> String? {
            guard !ProjectSettingLimits.hasControl(text) else { return nil }
            var out = "\""
            for character in text {
                switch character {
                case "\\": out += "\\\\"
                case "\"": out += "\\\""
                default: out.append(character)
                }
            }
            return out + "\""
        }

        func matches(_ node: ConfigNode?) -> Bool {
            switch self {
            case .bool(let value): return node?.bool == value
            case .string(let value): return node?.string == value
            case .int(let value): return node?.int == value
            case .list(let items):
                guard let sequence = node?.sequence else { return false }
                return sequence.map(\.string) == items.map { Optional($0) }
            }
        }

        func fits(_ node: ConfigNode) -> Bool {
            switch self {
            case .bool: return node.bool != nil
            case .string: return node.string != nil
            case .int: return node.int != nil
            case .list: return node.sequence != nil
            }
        }
    }

    static func skipPermissions(in text: String, url: URL) -> Bool? {
        node("skipPermissions", in: text, url: url)?.bool
    }

    /// The string value of `run.<section>.<key>`, or nil when the key is missing or not a
    /// string.
    static func string(_ key: String, section: String = "agent", in text: String, url: URL)
        -> String?
    {
        node(key, section: section, in: text, url: url)?.string
    }

    /// The node of `run.<section>.<key>`, or nil when the text does not parse or lacks it.
    static func node(_ key: String, section: String = "agent", in text: String, url: URL)
        -> ConfigNode?
    {
        guard let root = try? YamsParser().parse(Data(text.utf8), fileURL: url).root else {
            return nil
        }
        return root.node(at: KeyPath(keys: "run", section, key))
    }

    static func setting(skipPermissions value: Bool, in text: String, path file: String)
        throws(AviaryError) -> String
    {
        try setting("skipPermissions", to: .bool(value), in: text, path: file)
    }

    /// The text with `run.<section>.<key>` set to `value`, or removed when `value` is nil.
    static func setting(
        _ key: String, section: String = "agent", to value: Scalar?, in text: String,
        path file: String
    ) throws(AviaryError) -> String {
        try setting(keys: ["run", section, key], to: value, in: text, path: file)
    }

    /// The node at `keys` (`run` and one or two more keys), or nil when the text does not
    /// parse or lacks it.
    static func node(keys: [String], in text: String, url: URL) -> ConfigNode? {
        guard let root = try? YamsParser().parse(Data(text.utf8), fileURL: url).root else {
            return nil
        }
        return root.node(at: KeyPath(keys.map { .key($0) }))
    }

    /// The text with the key at `keys` set to `value`, or removed when `value` is nil. `keys`
    /// is `run` and one to three more keys: `run.<key>` (wave 13, `run.ports`),
    /// `run.<section>.<key>`, or `run.<section>.<sub>.<key>` (amendment C46,
    /// `run.agent.mcp.allow`).
    static func setting(
        keys: [String], to value: Scalar?, in text: String, path file: String
    ) throws(AviaryError) -> String {
        // `auto.<key>` (amendment C45) is a two-level key of its own top-level section. Any other
        // shape is an error of the caller, refused rather than trapped (review L4).
        guard
            (keys.first == "run" && (2...4).contains(keys.count))
                || (keys.first == "auto" && keys.count == 2)
                // Amendment C71: `mcp.servers.<name>.way`, the name checked by the caller.
                || (keys.count == 4 && keys[0] == "mcp" && keys[1] == "servers"
                    && keys[3] == "way" && McpChecks.isValidName(keys[2]))
        else {
            throw AviaryError(
                .internal, message: "The setting cannot be written: its key path is not supported.")
        }
        let key = keys[keys.count - 1]
        let last = keys.count - 1
        let dotted = keys.joined(separator: ".")
        func refuse(_ reason: String) -> AviaryError { Self.refuse(reason, key: dotted) }
        func layout() -> AviaryError { Self.layout(key: dotted) }
        let written: String?
        if let value {
            guard let yaml = value.yaml else { throw refuse("the value cannot be written safely") }
            written = yaml
        } else {
            written = nil
        }
        let url = URL(fileURLWithPath: file)
        // Characters that some YAML readers take for a line break and others do not, so the
        // lines Aviary counts may not be the lines the parser counts (review L6).
        let odd: [Unicode.Scalar] = ["\u{85}", "\u{2028}", "\u{2029}", "\u{FEFF}"]
        if text.unicodeScalars.contains(where: odd.contains) {
            throw refuse("it holds a byte order mark or an unusual line separator")
        }
        let crlf = text.contains("\r\n")
        let separator = crlf ? "\r\n" : "\n"
        var lines = text.isEmpty ? [] : text.components(separatedBy: separator)
        if lines.contains(where: { $0.contains("\r") || (crlf && $0.contains("\n")) }) {
            throw refuse("it mixes line endings or holds a lone carriage return")
        }
        let root: ConfigNode
        do {
            root = try YamsParser().parse(Data(text.utf8), fileURL: url).root
        } catch {
            throw layout()
        }
        if text.hasSuffix(separator) { lines.removeLast() }

        var found: [ConfigNode.Entry] = []
        var node: ConfigNode? = root
        for name in keys {
            guard let entry = node?.entry(name) else { break }
            found.append(entry)
            node = entry.value
        }
        try refuseAnchors(lines, found: found, depth: keys.count, key: dotted)
        if found.count == keys.count {
            let stored = found[last].value
            let fits: Bool
            if stored.isNull {
                // `key:` with no value, `~` or `null` is replaced or removed (review L7).
                fits = true
            } else if let value {
                fits = value.fits(stored)
            } else {
                fits =
                    stored.bool != nil || stored.string != nil || stored.int != nil
                    || stored.sequence != nil
            }
            guard fits else { throw layout() }
            let at = found[last].keyMark.line - 1
            guard at >= 0, at < lines.count else { throw layout() }
            let line = lines[at]
            let indent = line.prefix(while: { $0 == " " })
            let rest = line.dropFirst(indent.count)
            guard rest.hasPrefix(key + ":") else { throw layout() }
            let after = rest.dropFirst(key.count + 1)
            // The item lines of a block sequence below the key, replaced with the key's line.
            var itemLines: [Int] = []
            let tail: Substring
            if let items = stored.sequence, stored.mark.line != found[last].keyMark.line {
                // Only a comment may follow the key on its line.
                let trimmed = after.drop(while: { $0 == " " })
                guard trimmed.isEmpty || trimmed.hasPrefix("#") else { throw layout() }
                tail = trimmed.isEmpty ? "" : " " + trimmed
                for item in items {
                    let index = item.mark.line - 1
                    guard index > at, index < lines.count, !itemLines.contains(index),
                        lines[index].drop(while: { $0 == " " }).hasPrefix("-")
                    else { throw layout() }
                    itemLines.append(index)
                }
            } else if stored.isNull, case let body = after.drop(while: { $0 == " " }),
                body.isEmpty || body.hasPrefix("#")
            {
                // `key:` with nothing after it but a comment, which stays.
                tail = body.isEmpty ? "" : " " + body
            } else {
                // The value is on the key's line, so one line holds all of it.
                guard stored.mark.line == found[last].keyMark.line else { throw layout() }
                let body = after.drop(while: { $0 == " " })
                guard !body.isEmpty, !body.hasPrefix("#"), !body.hasPrefix("|"),
                    !body.hasPrefix(">")
                else { throw layout() }
                guard let comment = commentStart(body) else { throw layout() }
                // The spaces before a comment stay with it.
                let valueEnd =
                    body[..<comment].lastIndex(where: { $0 != " " }).map { body.index(after: $0) }
                    ?? comment
                tail = body[valueEnd...]
            }
            if let written {
                lines[at] = indent + key + ": " + written + tail
                for index in itemLines.sorted(by: >) { lines.remove(at: index) }
            } else {
                // A removal that empties the section, and then `run`, takes their lines too:
                // the schema refuses a section or a `run:` with nothing under it. A comment at
                // the end of such a line stays, on a line of its own (review L7).
                var drop = [at] + itemLines
                // The parents the removal empties, innermost first, up to the first that
                // keeps another key.
                var emptied: [Int] = []
                for parent in stride(from: last - 1, through: 0, by: -1) {
                    guard found[parent].value.entries?.count == 1 else { break }
                    emptied.append(found[parent].keyMark.line - 1)
                }
                if !emptied.isEmpty {
                    for index in emptied {
                        guard index >= 0, index < lines.count else { throw layout() }
                        if let comment = trailingComment(lines[index]) {
                            let indent = lines[index].prefix(while: { $0 == " " })
                            lines[index] = String(indent) + comment
                        } else {
                            drop.append(index)
                        }
                    }
                }
                for index in drop.sorted(by: >) {
                    guard index >= 0, index < lines.count else { throw layout() }
                    lines.remove(at: index)
                }
            }
        } else if written == nil {
            // Nothing to remove.
            return text
        } else if found.isEmpty, let written {
            for (depth, name) in keys.enumerated() {
                let pad = String(repeating: " ", count: 2 * depth)
                lines.append(depth == last ? pad + name + ": " + written : pad + name + ":")
            }
        } else if let written {
            let entry = found[found.count - 1]
            let indent: Int
            if let first = entry.value.entries?.first {
                indent = first.keyMark.column - 1
            } else if entry.value.isNull {
                indent = entry.keyMark.column - 1 + 2
            } else {
                throw layout()
            }
            let missing = keys.dropFirst(found.count)
            var added: [String] = []
            for (depth, name) in missing.enumerated() {
                let pad = String(repeating: " ", count: indent + 2 * depth)
                added.append(
                    depth == missing.count - 1 ? pad + name + ": " + written : pad + name + ":")
            }
            let keyLine = entry.keyMark.line - 1
            guard keyLine >= 0, keyLine < lines.count else { throw layout() }
            lines.insert(contentsOf: added, at: keyLine + 1)
        }
        let edited = lines.isEmpty ? "" : lines.joined(separator: separator) + separator
        let path = KeyPath(keys.map { .key($0) })
        guard let new = try? YamsParser().parse(Data(edited.utf8), fileURL: url).root,
            value.map({ $0.matches(new.node(at: path)) }) ?? (new.node(at: path) == nil),
            without(root, keys: keys).isEqualIgnoringMarks(to: without(new, keys: keys))
        else { throw layout() }
        return edited
    }

    /// Where a comment starts in `body`, the text after `key:` with its leading spaces gone:
    /// the index of a `#` after a space outside quotes, or `endIndex` when there is none. Nil
    /// when a quote is not closed on the line.
    static func commentStart(_ body: Substring) -> Substring.Index? {
        var single = false
        var double = false
        var escaped = false
        var previous: Character = " "
        var index = body.startIndex
        while index < body.endIndex {
            let character = body[index]
            if double {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    double = false
                }
            } else if single {
                // `''` inside single quotes is one quote: it closes and opens again.
                if character == "'" { single = false }
            } else if character == "\"" {
                double = true
            } else if character == "'" {
                single = true
            } else if character == "#", previous == " " || previous == "\t" {
                return index
            }
            previous = character
            index = body.index(after: index)
        }
        return single || double ? nil : body.endIndex
    }

    /// The comment at the end of a `name:` line with no value, or nil when it has none.
    static func trailingComment(_ line: String) -> String? {
        let content = line.drop(while: { $0 == " " })
        guard let colon = content.firstIndex(of: ":") else { return nil }
        let body = content[content.index(after: colon)...].drop(while: { $0 == " " })
        guard body.hasPrefix("#") else { return nil }
        return String(body)
    }

    /// Refuses a YAML anchor or alias on the `run` line or anywhere in the section's block: an
    /// alias there would stand for text Aviary does not see.
    /// For `run.<key>` (`depth` 2) the block scanned is the whole of `run`. For
    /// `run.<section>.<sub>.<key>` (`depth` 4) it is the whole of `<section>`, which holds the
    /// `<sub>` line and its block too.
    private static func refuseAnchors(
        _ lines: [String], found: [ConfigNode.Entry], depth: Int = 3, key: String
    ) throws(AviaryError) {
        var scan: [Int] = []
        if let run = found.first { scan.append(run.keyMark.line - 1) }
        let parent = min(depth - 2, 1)
        if found.count > parent {
            let section = found[parent]
            let start = section.keyMark.line - 1
            let indent = section.keyMark.column - 1
            var end = start
            var index = start + 1
            while index < lines.count {
                let content = lines[index].drop(while: { $0 == " " })
                if !content.isEmpty, !content.hasPrefix("#"),
                    lines[index].count - content.count <= indent
                {
                    break
                }
                end = index
                index += 1
            }
            if start >= 0 { scan += Array(start...max(start, end)) }
        }
        for index in scan where index >= 0 && index < lines.count {
            if hasAnchorOrAlias(lines[index]) {
                throw refuse("the section uses a YAML anchor or alias", key: key)
            }
        }
    }

    /// True when `line` has `&name` or `*name` where a YAML node can start, outside a comment.
    private static func hasAnchorOrAlias(_ line: String) -> Bool {
        let body = line.components(separatedBy: " #")[0]
        let scalars = Array(body.unicodeScalars)
        for (index, scalar) in scalars.enumerated() where scalar == "&" || scalar == "*" {
            let before = index == 0 ? " " : scalars[index - 1]
            guard " [{,:-".unicodeScalars.contains(before), index + 1 < scalars.count else {
                continue
            }
            let next = scalars[index + 1]
            if next.properties.isAlphabetic || next == "_" || next.properties.numericType != nil {
                return true
            }
        }
        return false
    }

    /// `root` without the key at `keys`, and without its section and `run` when that leaves
    /// them empty or null.
    private static func without(_ root: ConfigNode, keys: [String]) -> ConfigNode {
        func pruned(_ node: ConfigNode, _ keys: ArraySlice<String>) -> ConfigNode? {
            guard let key = keys.first else { return nil }
            guard let entries = node.entries else { return node }
            var kept: [ConfigNode.Entry] = []
            for entry in entries {
                if entry.key != key {
                    kept.append(entry)
                    continue
                }
                let child = keys.count == 1 ? nil : pruned(entry.value, keys.dropFirst())
                if let child, !(child.isNull || child.entries?.isEmpty == true) {
                    kept.append(
                        ConfigNode.Entry(key: entry.key, keyMark: entry.keyMark, value: child))
                }
            }
            return ConfigNode(.mapping(kept), mark: node.mark)
        }
        let result = pruned(root, keys[...]) ?? root
        // An empty file is a null root; it equals a mapping with no entries.
        return result.isNull ? ConfigNode(.mapping([]), mark: result.mark) : result
    }

    private static func refuse(_ reason: String, key: String) -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The project file was not changed, because \(reason). Set \(key) in the "
                + "file by hand.")
    }

    private static func layout(key: String) -> AviaryError {
        AviaryError(
            .invalidState,
            message:
                "The project file has a layout Aviary cannot edit. Set \(key) in the file by hand."
        )
    }
}

/// A lock for async code: waiters go in first-come order, and nothing blocks a thread.
final class AsyncGate: Sendable {
    private struct State {
        var held = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wait = state.withLock { state -> Bool in
                if state.held {
                    state.waiters.append(continuation)
                    return true
                }
                state.held = true
                return false
            }
            if !wait { continuation.resume() }
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if state.waiters.isEmpty {
                state.held = false
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}

/// The rules and slots of a run's stored configuration (`run.network.allow` of the effective
/// tree). It reads only names and match fields; a credential's header, format and placeholder
/// are never copied.
enum StoredPolicy {
    private static func allow(_ config: RecordJSON?) -> [[String: RecordJSON]] {
        guard case .object(let root)? = config, case .object(let run)? = root["run"],
            case .object(let network)? = run["network"], case .array(let items)? = network["allow"]
        else { return [] }
        return items.compactMap {
            if case .object(let members) = $0 { return members }
            return nil
        }
    }

    private static func strings(_ value: RecordJSON?) -> [String] {
        guard case .array(let items)? = value else { return [] }
        return items.compactMap {
            if case .string(let text) = $0 { return text }
            return nil
        }
    }

    static func rules(of config: RecordJSON?) -> [RunPolicyRule] {
        allow(config).compactMap { member in
            guard case .string(let id)? = member["id"], case .string(let host)? = member["host"]
            else { return nil }
            var port: Int?
            if case .int(let number)? = member["port"] { port = Int(exactly: number) }
            var hasCredential = false
            if case .string(let slot)? = member["credential"], !slot.isEmpty {
                hasCredential = true
            }
            return RunPolicyRule(
                id: id, host: host, port: port, methods: strings(member["methods"]),
                paths: strings(member["paths"]), hasCredential: hasCredential)
        }
    }

    static func slots(of config: RecordJSON?) -> [String] {
        allow(config).compactMap {
            if case .string(let slot)? = $0["credential"], !slot.isEmpty { return slot }
            return nil
        }
    }
}

/// Adds one rule to `run.network.allow` of a configuration file's text, keeping every other
/// line, comment and blank line as it is.
///
/// The rule is written as one line in flow form (JSON, which YAML reads). The new text is parsed
/// again and must hold exactly the old tree plus the new rule at the end of the list; anything
/// else (a flow-style section, an unusual layout) is refused, and the person adds the rule to
/// the file by hand.
enum AllowRuleFile {
    static func adding(_ rule: ConfigRule, to text: String, path: String) throws(AviaryError)
        -> String
    {
        let url = URL(fileURLWithPath: path)
        let old = try parse(text, url)
        let flow = try flowText(rule)
        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        // A text that ends with a newline splits into a last empty line; it stays last.
        let endsWithNewline = text.hasSuffix("\n")
        if endsWithNewline { lines.removeLast() }

        let allowPath = ["run", "network", "allow"]
        var existing: [(key: String, entry: ConfigNode.Entry)] = []
        var node: ConfigNode? = old
        for key in allowPath {
            guard let entry = node?.entry(key) else { break }
            existing.append((key, entry))
            node = entry.value
        }

        if existing.isEmpty {
            lines += ["run:", "  network:", "    allow:", "      - " + flow]
        } else if existing.count == 3, let items = existing[2].entry.value.sequence,
            let first = items.first, let last = items.last
        {
            guard let dash = dashColumn(lines, before: first.mark) else { throw layout() }
            var end = last.mark.line - 1
            var index = end + 1
            while index < lines.count {
                let line = lines[index]
                let content = line.drop(while: { $0 == " " })
                if content.isEmpty || content.hasPrefix("#") {
                    index += 1
                    continue
                }
                if line.count - content.count <= dash { break }
                end = index
                index += 1
            }
            lines.insert(String(repeating: " ", count: dash) + "- " + flow, at: end + 1)
        } else {
            let (_, entry) = existing[existing.count - 1]
            let value = entry.value
            let indent: Int
            if let children = value.entries, let firstChild = children.first {
                indent = firstChild.keyMark.column - 1
            } else if value.isNull {
                indent = entry.keyMark.column - 1 + 2
            } else {
                throw layout()
            }
            let missing = allowPath.dropFirst(existing.count)
            var added: [String] = []
            for (depth, key) in missing.enumerated() {
                added.append(String(repeating: " ", count: indent + 2 * depth) + key + ":")
            }
            added.append(String(repeating: " ", count: indent + 2 * missing.count) + "- " + flow)
            let keyLine = entry.keyMark.line - 1
            guard keyLine >= 0, keyLine < lines.count else { throw layout() }
            lines.insert(contentsOf: added, at: keyLine + 1)
        }

        let edited = lines.joined(separator: "\n") + "\n"
        try confirm(old: old, new: try parse(edited, url), flow: flow, url: url)
        return edited
    }

    /// `text` without the rule `id` of `run.network.allow`, or nil when no rule has that id.
    ///
    /// Only the one-line flow form that `adding` writes is removed. A rule written by hand in
    /// block form, or with a comment after it, is refused with the layout error and the person
    /// takes it out of the file by hand. When it is the only rule, `allow:` becomes `allow: []`.
    /// The new text is parsed again and must be the old tree without that rule.
    static func removing(id: String, from text: String, path: String) throws(AviaryError)
        -> String?
    {
        let url = URL(fileURLWithPath: path)
        let old = try parse(text, url)
        let allowPath = KeyPath(keys: "run", "network", "allow")
        guard let items = old.node(at: allowPath)?.sequence,
            let index = items.firstIndex(where: { $0["id"]?.string == id })
        else { return nil }
        var lines = text.components(separatedBy: "\n")
        let at = items[index].mark.line - 1
        guard at >= 0, at < lines.count else { throw layout() }
        let content = lines[at].drop(while: { $0 == " " })
        guard content.hasPrefix("- {"), content.hasSuffix("}") else { throw layout() }
        if items.count == 1 {
            guard let network = old.node(at: KeyPath(keys: "run", "network")),
                let key = network.entry("allow")
            else { throw layout() }
            let keyLine = key.keyMark.line - 1
            guard keyLine >= 0, keyLine < lines.count, keyLine < at else { throw layout() }
            let keyText = lines[keyLine].drop(while: { $0 == " " })
            guard keyText == "allow:" else { throw layout() }
            let indent = String(repeating: " ", count: lines[keyLine].count - keyText.count)
            lines[keyLine] = indent + "allow: []"
        }
        lines.remove(at: at)
        let edited = lines.joined(separator: "\n")
        let new = try parse(edited, url)
        let newItems = new.node(at: allowPath)?.sequence ?? []
        var expected = items
        expected.remove(at: index)
        guard newItems.count == expected.count,
            zip(newItems, expected).allSatisfy({ $0.isEqualIgnoringMarks(to: $1) }),
            withoutAllow(old).isEqualIgnoringMarks(to: withoutAllow(new))
        else { throw layout() }
        return edited
    }

    /// The rule as one JSON object with sorted keys.
    static func flowText(_ rule: ConfigRule) throws(AviaryError) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return String(decoding: try encoder.encode(rule), as: UTF8.self)
        } catch {
            throw AviaryError(.internal, message: "The rule could not be written as text.")
        }
    }

    /// The 0-based column of the `-` of the sequence item that starts at `mark`, or nil when
    /// the item is not in block form.
    private static func dashColumn(_ lines: [String], before mark: SourceMark) -> Int? {
        guard mark.line >= 1, mark.line <= lines.count else { return nil }
        let scalars = Array(lines[mark.line - 1].unicodeScalars)
        var index = min(mark.column - 2, scalars.count - 1)
        while index >= 0, scalars[index] == " " { index -= 1 }
        guard index >= 0, scalars[index] == "-" else { return nil }
        // Only spaces before the dash: a block sequence item at the start of its line.
        guard scalars[..<index].allSatisfy({ $0 == " " }) else { return nil }
        return index
    }

    /// Refuses the edit unless `new` is `old` with one more rule, `flow`, at the end of
    /// `run.network.allow`, and nothing else changed.
    private static func confirm(old: ConfigNode, new: ConfigNode, flow: String, url: URL)
        throws(AviaryError)
    {
        let expected = try parse("rule: " + flow + "\n", url)["rule"]
        let oldItems = old.node(at: KeyPath(keys: "run", "network", "allow"))?.sequence ?? []
        guard let newItems = new.node(at: KeyPath(keys: "run", "network", "allow"))?.sequence,
            newItems.count == oldItems.count + 1,
            let expected, let added = newItems.last, added.isEqualIgnoringMarks(to: expected),
            zip(oldItems, newItems).allSatisfy({ $0.isEqualIgnoringMarks(to: $1) }),
            withoutAllow(old).isEqualIgnoringMarks(to: withoutAllow(new))
        else { throw layout() }
    }

    /// `root` without `run.network.allow`, and without `run.network` and `run` when they are
    /// left empty or null.
    static func withoutAllow(_ root: ConfigNode) -> ConfigNode {
        func pruned(_ node: ConfigNode, _ keys: ArraySlice<String>) -> ConfigNode? {
            guard let key = keys.first else { return nil }
            guard let entries = node.entries else { return node }
            var kept: [ConfigNode.Entry] = []
            for entry in entries {
                if entry.key != key {
                    kept.append(entry)
                    continue
                }
                let child = keys.count == 1 ? nil : pruned(entry.value, keys.dropFirst())
                if let child, !(child.isNull || child.entries?.isEmpty == true) {
                    kept.append(
                        ConfigNode.Entry(key: entry.key, keyMark: entry.keyMark, value: child))
                }
            }
            return ConfigNode(.mapping(kept), mark: node.mark)
        }
        return pruned(root, ["run", "network", "allow"][...]) ?? root
    }

    private static func parse(_ text: String, _ url: URL) throws(AviaryError) -> ConfigNode {
        do {
            return try YamsParser().parse(Data(text.utf8), fileURL: url).root
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The project file could not be read.")
        }
    }

    private static func layout() -> AviaryError {
        AviaryError(
            .invalidState,
            message: "The rule was not added: Aviary cannot add it to this layout of "
                + "run.network.allow without changing other lines. Add it to the project file "
                + "by hand.")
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
    private let pauseChanged: @Sendable (VMPauseSnapshot) async -> Void
    private let log: @Sendable (String) -> Void
    private let tasks = Mutex(Tasks())
    private let ticks: AsyncStream<Void>
    private let tick: AsyncStream<Void>.Continuation

    init(
        manager: VMManager, power: any PowerSource,
        freeBytes: @escaping @Sendable () throws(AviaryError) -> UInt64,
        clock: any TelemetryClock = SuspendingTelemetryClock(),
        diskInterval: Duration = DiskWatch.defaultInterval,
        pauseChanged: @escaping @Sendable (VMPauseSnapshot) async -> Void,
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
        // set too, so it ticks as well. W6-D8 review M2: each snapshot carries the number of
        // the manager's last pause turn, so the coordinator drops one older than a standby
        // change it read itself.
        let sync = Task {
            await manager.onLateLanding { tick.yield() }
            for await _ in ticks {
                await pauseChanged(await manager.pauseSnapshot)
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

/// The end-of-run clean-up, then the size limit of the container image cache (task K3). The
/// run's end is the hook because a run's pulls are what grow the cache, and the clean-up of
/// `RunCleaning` already runs once per ended run, off the run's own path.
struct RegistryCacheLimitAtRunEnd: RunCleaning {
    let inner: any RunCleaning
    let store: RegistryCacheStore
    let limit: @Sendable () -> Int64

    func runEnded(run: RunID) async -> [String] {
        await inner.runEnded(run: run) + enforce()
    }

    func runEndedWithoutWork(run: RunID) async -> [String] {
        await inner.runEndedWithoutWork(run: run) + enforce()
    }

    private func enforce() -> [String] {
        let removed = store.enforce(limit: limit())
        return removed > 0
            ? [
                "Removed \(removed) bytes of container images, the oldest used, to keep the cache "
                    + "within its limit."
            ] : []
    }
}

/// The end-of-run clean-up, then base retention (review 1, H1): a base version that a run held
/// while it waited for a build goes once that run has ended and no run or VM uses it.
struct BaseRetentionAtRunEnd: RunCleaning {
    let inner: any RunCleaning
    let base: BaseImageBuilder

    func runEnded(run: RunID) async -> [String] {
        let lines = await inner.runEnded(run: run)
        return lines + (await retention())
    }

    func runEndedWithoutWork(run: RunID) async -> [String] {
        await inner.runEndedWithoutWork(run: run) + (await retention())
    }

    private func retention() async -> [String] {
        await base.applyRetentionToAllLines().map {
            "Removed the base image version \($0), which no run uses."
        }
    }
}
