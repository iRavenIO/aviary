import AviaryChanges
import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryKit
import AviaryRemote
import AviaryRuns
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation
import Synchronization

/// The runs on clusters, as `DaemonAPI` uses them. A run that `holds` knows gets `services` in the
/// place of the local ones, and those have only what a cluster offers: every other method answers
/// that it is not available.
protocol ClusterServing: Sendable {
    func holds(_ run: RunID) async -> Bool
    func services(_ local: ServeServices) -> ServeServices
    func list(_ filter: RunListRequest) async throws(AviaryError) -> [Run]
    func state(_ run: RunID) async -> RunPlaceState?
    func openRequests() async -> [AccessRequest]
    func start(
        _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
    ) async throws(AviaryError) -> RunLaunch
    func places(_ request: PlacesRequest) async throws(AviaryError) -> PlacesReply
    func folder(_ request: RunFolderRequest, run: RunID) async throws(AviaryError) -> RunFolderReply
    func resume() async throws(AviaryError)
    func close() async
}

final class ClusterService: ClusterServing {
    struct Parts: Sendable {
        /// Of the daemon's own runs, for the folder, the settings and the agent of a run.
        var projects: any RunProjectResolving
        var config: any RunConfigResolving
        var agents: any RunAgentCatalog
        /// Below the data folder, and beside the local runs.
        var data: DataFolder
        var database: AviaryDatabase
        var forbidden: ForbiddenFolders
        var checkpoints: FinalCheckpoints?
        var changes: any ChangeManaging
        var credentials: CredentialStore?
        /// The public half of the key that runs may use, and its comment.
        var sshKey: @Sendable () async -> Data?
        var policy: @Sendable () -> PolicyDocument?
        var log: @Sendable (String) -> Void
    }

    let runs: ClusterRuns
    private let parts: Parts
    private let ids = ULIDGenerator()
    private let questions: ClusterQuestions
    private let records: ClusterRecords
    /// What went wrong with the changes of a run, for its notes.
    private let notes = Mutex<[String: [String]]>([:])

    /// `make` gets what `ClusterRuns` has to call when a run ended.
    init(
        parts: Parts, questions: ClusterQuestions,
        make: (any ClusterRunStore, @escaping @Sendable (ClusterRun) async -> Void) -> ClusterRuns
    ) {
        self.parts = parts
        self.questions = questions
        records = ClusterRecords(database: parts.database)
        let box = EndBox()
        runs = make(records) { await box.call($0) }
        box.set { [weak self] run in await self?.ended(run) }
    }

    /// Lets the runs be made before the service that they call.
    private final class EndBox: Sendable {
        private let body = Mutex<(@Sendable (ClusterRun) async -> Void)?>(nil)
        func set(_ new: @escaping @Sendable (ClusterRun) async -> Void) {
            body.withLock { $0 = new }
        }
        func call(_ run: ClusterRun) async { await body.withLock { $0 }?(run) }
    }

    // MARK: What is there

    func resume() async throws(AviaryError) { try await runs.resume() }
    func close() async { await runs.close() }
    func holds(_ run: RunID) async -> Bool { await runs.holds(run.rawValue) }

    func list(_ filter: RunListRequest) async throws(AviaryError) -> [Run] {
        try await StoredRunReader(database: parts.database).list(filter)
    }

    func openRequests() async -> [AccessRequest] {
        var all: [AccessRequest] = []
        for run in await runs.all() where !run.isEnded {
            all += questions.open(run, await runs.now(run.id))
        }
        return all
    }

    func state(_ run: RunID) async -> RunPlaceState? {
        guard let run = await runs.run(run.rawValue) else { return nil }
        let now = await runs.now(run.id)
        return Self.state(run, now)
    }

    static func state(_ run: ClusterRun, _ now: ClusterRuns.Live) -> RunPlaceState {
        RunPlaceState(
            placeId: run.placeId, name: run.placeName,
            askedLevel: RunLevel(rawValue: run.askedLevel) ?? .vm,
            level: run.level.flatMap(RunLevel.init(rawValue:)),
            standbySince: run.standbySince, away: run.logComplete ? nil : now.away,
            terminal: now.terminal, line: run.isEnded ? nil : now.line,
            verifiedRecords: run.verified, logComplete: run.logComplete, logFault: run.logFault,
            folder: run.folder.map { folder in
                let status = now.folder ?? LiveFolderStatus()
                return RunFolderState(
                    path: folder.dir, files: status.files, fromRun: status.took,
                    toRun: status.gave, conflicts: status.conflicts ?? [],
                    runDeletes: status.runDeletes ?? [], macDeletes: status.macDeletes ?? [],
                    left: status.left ?? [:], done: status.done ?? false)
            },
            signIn: run.signIn, changesPending: run.isEnded && run.changesTaken == false)
    }

    func services(_ local: ServeServices) -> ServeServices {
        var out = ServeServices(
            runs: ClusterRunControl(runs: runs, questions: questions),
            reader: StoredRunReader(database: parts.database), config: local.config,
            effectiveConfig: { _, _ async throws(AviaryError) in throw ClusterRunControl.notThere()
            },
            listImages: { _ async throws(AviaryError) in [] },
            recoverBuilds: { () async throws(AviaryError) in [] }, sweepStaging: { [] }, close: {})
        out.cluster = self
        out.currentPolicy = local.currentPolicy
        out.events = StoredEvents(database: parts.database)
        out.changes = parts.changes
        out.allow = ClusterAllow(runs: runs, policy: parts.policy)
        out.accessRequests = ClusterAccess(runs: runs, questions: questions)
        out.notes = { [weak self] run in self?.notes.withLock { $0[run.rawValue] } ?? [] }
        out.ending = { [runs] run in await runs.run(run.rawValue)?.state == "ending" }
        out.outputFolder = { [data = parts.data] run in
            let path = data.runFolder(run).appendingPathComponent("workspace").path
            return FileManager.default.fileExists(atPath: path) ? path : nil
        }
        out.setRunLabel = { [runs] run, title, pinned async throws(AviaryError) in
            try await runs.label(run.rawValue, title: title, pinned: pinned)
        }
        return out
    }

    // MARK: Places

    func places(_ request: PlacesRequest) async throws(AviaryError) -> PlacesReply {
        if let id = request.remove { try await runs.removePlace(id) }
        if let add = request.add { _ = try await runs.places.add(path: add.path, name: add.name) }
        var open: [String: Int] = [:]
        for run in await runs.all() where !run.isEnded { open[run.placeId, default: 0] += 1 }
        return PlacesReply(
            places: try await runs.places.all().map {
                RunPlace(id: $0.id, name: $0.name, address: $0.address, openRuns: open[$0.id] ?? 0)
            })
    }

    func folder(_ request: RunFolderRequest, run: RunID) async throws(AviaryError) -> RunFolderReply
    {
        switch request.action {
        case .undo: return RunFolderReply(kept: try await runs.undoFolder(run.rawValue))
        case .takeMac: try await runs.choose(run.rawValue, take: "mac", paths: request.paths)
        case .takeRun: try await runs.choose(run.rawValue, take: "run", paths: request.paths)
        }
        return RunFolderReply()
    }

    // MARK: Start

    /// Refuses what a start asks for and a cluster has not, so that nothing is left out in silence.
    static func check(_ request: StartRunRequest) throws(AviaryError) {
        let asked: [(Bool, String)] = [
            (request.directRoots != nil, "several shared folders"),
            (
                request.filesystemMode == .direct,
                "Direct mount (choose the live folder in its place)"
            ),
            (request.resumeOf != nil, "resuming a run"),
            (request.imageTag != nil || request.imageVersion != nil, "an image of this Mac"),
            (!(request.volumes ?? []).isEmpty, "further folders of this Mac"),
            (!(request.ports ?? []).isEmpty, "open ports"),
            (!(request.mcpAllow ?? []).isEmpty, "the MCP servers of this Mac"),
            (!(request.bypass ?? []).isEmpty, "hosts without inspection"),
            (request.keepRunning == true || request.restart != nil, "restarting a run by itself"),
            (request.guestUser == .root, "the user root"),
        ]
        if let (_, what) = asked.first(where: { $0.0 }) {
            throw AviaryError(.invalidState, message: "A run on a cluster does not offer \(what).")
        }
    }

    func start(
        _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
    ) async throws(AviaryError) -> RunLaunch {
        guard let place = request.place else {
            throw AviaryError(.internal, message: "The start names no cluster.")
        }
        try Self.check(request)
        let project = try await parts.projects.project(forFolder: request.workingFolder)
        let config = try await parts.config.resolve(request, projectFolder: project.path)
        guard config.agentEnabled else {
            throw AviaryError(
                .configInvalid, message: "The agent \(request.agentId) is turned off.")
        }
        if place.liveFolder == true { try await mayWriteTheFolder(request, project.path) }
        let agent = try parts.agents.launch(agentId: request.agentId)
        let ways = RunModelGateway.ways(agent.credentials, through: config.modelGateway)
        try RunSignIn.check(config.agentSignIn, credentials: ways, policy: config.policy)

        let (settings, unused) = ClusterSettings.of(config.effectiveConfig)
        var want = ClusterStart(
            placeId: place.id, agentId: request.agentId, projectRoot: project.path,
            cwd: request.workingFolder)
        want.projectId = project.id
        want.prompt = request.prompt?.text
        want.terminal = request.interaction != .nobody
        want.level = (place.level ?? .vm).rawValue
        want.settings = settings.data
        want.config = (try? JSONEncoder().encode(config.effectiveConfig)) ?? want.config
        want.environment = config.environment
        want.signIn = try await signIn(ways, wanted: config.agentSignIn, agent.displayName)
        want.signIn?.gateway = config.modelGateway?.host
        if place.sshKey == true {
            guard let key = await parts.sshKey() else {
                throw AviaryError(
                    .configInvalid,
                    message: "No SSH key is ready on this Mac. Choose one on the Keys page.")
            }
            want.signWith = Self.publicKeyText(key)
        }

        try await records.keep(
            Project(
                id: project.id, path: project.path, name: project.name, configValid: true,
                createdAt: Date().epochMicroseconds))
        let copy = RunID(generator: ids)
        if place.liveFolder == true {
            want.live = try liveFolder(project.path, copy, exclude: config.exclude)
        } else {
            progress(RunProgress(text: "Copying the project"))
            want.copy = try await makeCopy(project.path, copy, config)
            want.created = { [data = parts.data] run in
                guard let id = RunID(rawValue: run) else { return }
                try FileManager.default.moveItem(at: data.runFolder(copy), to: data.runFolder(id))
            }
        }
        let run: ClusterRun
        do {
            run = try await runs.start(want) { progress(RunProgress(text: $0)) }
        } catch {
            try? FileManager.default.removeItem(at: parts.data.runFolder(copy))
            // A run that was made keeps it: older versions of the person's files can be in it.
            if let state = want.live?.state,
                await !runs.all().contains(where: { $0.folder?.state == state })
            {
                try? FileManager.default.removeItem(atPath: state)
            }
            throw error
        }
        guard let id = RunID(rawValue: run.id) else {
            throw AviaryError(
                .internal, message: "The cluster gave the run a number of another form.")
        }
        var warnings = config.notices
        if !unused.isEmpty {
            warnings.append("No effect on a cluster: \(unused.joined(separator: ", ")).")
        }
        return RunLaunch(
            runId: id, banner: "\(agent.displayName) on \(run.placeName)", warnings: warnings,
            terminal: nil)
    }

    /// A live folder changes the files of the person without a review, as the Direct mount does. So a
    /// policy that closes the one closes the other.
    private func mayWriteTheFolder(
        _ request: StartRunRequest, _ folder: String
    ) async throws(AviaryError) {
        var direct = request
        direct.filesystemMode = .direct
        let mode = try await parts.config.resolve(direct, projectFolder: folder).filesystemMode
        guard mode == .direct else {
            throw AviaryError(
                .configInvalid, message: "A policy of this Mac does not allow a live folder.")
        }
    }

    /// The sign-in of this run. One that a program of this Mac keeps stays here, and the line gives
    /// it to the gateway for each call; any other is sealed for the run.
    private func signIn(
        _ credentials: [RunAgentCredential], wanted: String?, _ agent: String
    ) async throws(AviaryError) -> ClusterStart.SignIn? {
        guard !credentials.isEmpty else { return nil }
        guard let store = parts.credentials else {
            throw AviaryError(.credentialMissing, message: "No sign-in for \(agent) is set up.")
        }
        do {
            var held: [String: RunSignIn.Stored] = [:]
            for one in try await store.listWithSecretState() where one.hasSecret {
                switch one.slot.kind {
                case .header(let header, let format):
                    held[one.slot.name.rawValue] = .init(
                        header: header, format: format, hosts: one.slot.hosts)
                case .basicAuth: break
                }
            }
            var refusal: AviaryError?
            for credential in credentials {
                let mine = credential.choices.contains { $0.id == wanted }
                if wanted != nil, !mine { continue }
                do throws(AviaryError) {
                    let pick = try RunSignIn.pick(credential, wanted: wanted, stored: { held[$0] })
                    var value: Data?
                    if !pick.choice.isLink {
                        guard let slot = try? SlotName(pick.slot) else { continue }
                        let secret: Secret
                        do { secret = try await store.readForRun(slot: slot).secret } catch {
                            throw (error as? AviaryError)
                                ?? AviaryError(.internal, message: "The sign-in could not be read.")
                        }
                        guard !HostKeychainLink.isMarker(secret) else { continue }
                        value = secret.withBytes { Data($0) }
                    }
                    return .init(
                        slot: credential.slot, choice: pick.choice.id, title: pick.choice.title,
                        value: value)
                } catch { refusal = refusal ?? error }
            }
            throw refusal
                ?? AviaryError(.credentialMissing, message: "No sign-in for \(agent) is set up.")
        } catch {
            throw (error as? AviaryError)
                ?? AviaryError(.internal, message: "The sign-ins could not be read.")
        }
    }

    /// The key as the first two words of a file `.pub`.
    static func publicKeyText(_ blob: Data) -> String {
        KnownServers.kind(of: blob) + " " + blob.base64EncodedString()
    }

    private func liveFolder(_ path: String, _ id: RunID, exclude: [String])
        throws(AviaryError) -> LiveFolder
    {
        do {
            let root = try ShareRoot.open(path: path, forbidden: parts.forbidden)
            defer { root.close() }
            try root.verify()
            let state = parts.data.root.appendingPathComponent("live/\(id.rawValue)")
            try FileManager.default.createDirectory(
                at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            return LiveFolder(
                dir: path, state: state.path, exclude: exclude.isEmpty ? nil : exclude)
        } catch {
            throw Self.failure(error, "The folder could not be opened")
        }
    }

    /// Makes the copy the run begins with, just as for a run on this Mac: `baseline` with all files,
    /// and `workspace` without the files that often hold secrets.
    private func makeCopy(_ path: String, _ id: RunID, _ config: FrozenRunConfig)
        async throws(AviaryError) -> String
    {
        let data = parts.data
        let forbidden = parts.forbidden
        do {
            // No machine has this number here: the builder only names its folder by it.
            let vm = try await VMIDAllocator(database: parts.database).next()
            return try await Task.detached(executorPreference: DiskWork.executor) {
                try WorkspaceBuilder.probeProjectFolder(path, homeFolder: forbidden.homeFolder)
                let root = try ShareRoot.open(path: path, forbidden: forbidden)
                defer { root.close() }
                let folder = try data.shareFolder(vm)
                defer {
                    try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
                }
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                let share = try ShareRoot.open(
                    path: folder.path, forbidden: forbidden, kind: .workspace)
                defer { share.close() }
                let builder = WorkspaceBuilder(
                    data: data, vmLocalNames: config.vmLocalNames, exclude: config.exclude)
                do {
                    _ = try builder.build(project: root, share: share, run: id, vm: vm)
                    try RunProjectIdentity.write(
                        FolderIdentity(device: UInt64(root.device), inode: UInt64(root.inode)),
                        data: data, run: id)
                    return try builder.finish(run: id, vm: vm).path
                } catch {
                    try? FileManager.default.removeItem(at: data.runFolder(id))
                    throw error
                }
            }.value
        } catch {
            throw Self.failure(error, "The project could not be copied")
        }
    }

    // MARK: The end

    /// Brings the changed files of an ended run here, and makes its change set as for a local run.
    private func ended(_ run: ClusterRun) async {
        questions.end(run.id)
        guard let id = RunID(rawValue: run.id) else { return }
        let folder = parts.data.runFolder(id)
        let workspace = folder.appendingPathComponent("workspace")
        let coming = folder.appendingPathComponent("coming")
        guard FileManager.default.fileExists(atPath: workspace.path),
            let checkpoints = parts.checkpoints
        else {
            note(
                run.id, "The changes of this run cannot be shown: its copy of the project is gone.")
            return await done(run.id)
        }
        for wait in [0, 5, 30, 120, 600] {
            do {
                try await Task.sleep(for: .seconds(wait))
                // Taking can break off in the middle, so it works on a clone that is thrown away then.
                try? FileManager.default.removeItem(at: coming)
                guard clonefile(workspace.path, coming.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
                    throw AviaryError(
                        .internal, message: "The copy could not be cloned (error \(errno)).")
                }
                if try await runs.takeChanges(run.id, into: coming.path) {
                    try FileManager.default.removeItem(at: workspace)
                    try FileManager.default.moveItem(at: coming, to: workspace)
                } else {
                    try? FileManager.default.removeItem(at: coming)
                }
                notes.withLock { $0[run.id] = nil }
                for line in await checkpoints.captureReturned(run: id) { note(run.id, line) }
                for line in await checkpoints.makeChangeSet(run: id) { note(run.id, line) }
                return await done(run.id)
            } catch is CancellationError {
                return
            } catch {
                let text = Self.failure(error, "The changed files could not be fetched").message
                parts.log("Run \(run.id): \(text)")
                notes.withLock { $0[run.id] = ["The changes are not here yet: \(text)"] }
            }
        }
        // The next start of the daemon tries again.
    }

    private func note(_ run: String, _ text: String) {
        notes.withLock { $0[run, default: []].append(text) }
    }

    private func done(_ run: String) async {
        do { try await runs.changesAreTaken(run) } catch {
            parts.log("Run \(run): \(error.message)")
        }
    }

    private static func failure(_ error: any Error, _ what: String) -> AviaryError {
        (error as? AviaryError) ?? AviaryError(.internal, message: "\(what): \(error)")
    }
}
