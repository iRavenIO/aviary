import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryVM
import AviaryWorkspace
import Foundation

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

        // The build a Queued run waits for (R13): the daemon builds the project's image itself.
        let build:
            @Sendable (String, String, Bool, @escaping @Sendable (String) -> Void)
                async throws(AviaryError) -> Void = { projectId, agentId, start, progress in
                    guard start else { return }
                    guard let project = try await records.find(id: projectId) else {
                        throw AviaryError(.notFound, message: "The project \(projectId) is gone.")
                    }
                    let resolved = try resolver.resolve(
                        loader.load(), projectFolder: project.path)
                    let agent = try resources.definition(agentId)
                    let request = try ForegroundPlan.goldenRequest(
                        resolved, folder: project.path, agent: agent)
                    progress("The image build started.")
                    let outcome = try await golden.build(request)
                    if case .built(let report) = outcome,
                        report.outcome == .failed
                            || report.outcome == .cancelled
                    {
                        throw AviaryError(
                            .imageBuildFailed,
                            message: "The image build did not finish: "
                                + (report.message ?? report.outcome.rawValue) + ".")
                    }
                    progress("The image build ended.")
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
            vms: LiveRunVMHost(manager: live.manager), relays: LiveRunRelays(),
            freeBytes: { () throws(AviaryError) -> UInt64 in
                try FreeSpace.freeBytes(at: setup.folder.root)
            },
            network: ServeBuild.network)

        return ServeServices(
            runs: RunCoordinator(parts: parts), reader: StoredRunReader(database: database),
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
            listImages: { () async throws(AviaryError) -> [ImageSummary] in
                // The age limit is the global one; a list has no project.
                let maxAge =
                    (try? resolver.resolve(loader.load(), projectFolder: nil))
                    .map { ImageSettings($0.config.settings.images).maxAgeDays }
                    ?? ImageSettings.defaultMaxAgeDays
                return try await ImageListing.read(
                    database, maxAgeDays: maxAge, now: Date().epochMicroseconds)
            },
            recoverBuilds: { () async throws(AviaryError) -> [String] in
                try await live.recoverBuilds()
            },
            sweepStaging: { await live.sweepStaging() },
            close: { await live.close() })
    }
}
