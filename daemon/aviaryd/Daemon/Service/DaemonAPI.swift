import AviaryConfig
import AviaryCredentials
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryRuns
import AviaryTelemetry
import AviaryWorkspace
import Foundation
import Synchronization
import os

/// The daemon's XPC API: `AviaryDaemonProtocol` over the run coordinator and the
/// configuration services. One object serves one connection; all share the same services.
///
/// Every argument comes from a client the daemon does not trust. Each one is bounded and
/// checked before use, and every failure goes back as an `AviaryError` in the reply. Nothing
/// here traps on client input.
final class DaemonAPI: NSObject, AviaryDaemonProtocol, ConnectionLifecycleObserver,
    @unchecked Sendable
{
    /// The limits. They are far above any real request.
    enum Limit {
        static let requestBytes = 1 << 20
        static let textBytes = 4 << 20
        static let pathBytes = 4096
        static let nameBytes = 128
        static let environmentEntries = 1024
        static let environmentBytes = 64 << 10
        static let allowRules = 4096
        static let terminalSide = 10_000
        static let cpus = 256
        static let page = 500
        /// The largest offset `readBuildLog` takes (1 TiB), so the next offset cannot overflow.
        static let logOffset = 1 << 40
        /// The largest `setCredential` request without its secret. Starting
        /// value, far above 32 hosts of 253 bytes.
        static let credentialRequestBytes = 64 << 10
        /// The largest `allowRule` request. Starting value.
        static let allowRequestBytes = 64 << 10
    }

    private static let logger = Logger(subsystem: "com.iraven.aviary", category: "api")
    private let services: ServeServices
    private let state: ServeState

    /// Whether this connection has ended, and who wants to know.
    private let lifecycle = Mutex<(ended: Bool, watchers: [UUID: @Sendable () -> Void])>(
        (false, [:]))

    init(services: ServeServices, state: ServeState) {
        self.services = services
        self.state = state
    }

    func connectionEnded() {
        let watchers = lifecycle.withLock { value -> [@Sendable () -> Void] in
            value.ended = true
            defer { value.watchers = [:] }
            return Array(value.watchers.values)
        }
        for watcher in watchers { watcher() }
    }

    /// Calls `watcher` once when the connection ends, at once when it has ended already. Returns
    /// the token for `unwatch`.
    private func watch(_ watcher: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        let ended = lifecycle.withLock { value -> Bool in
            if !value.ended { value.watchers[token] = watcher }
            return value.ended
        }
        if ended { watcher() }
        return token
    }

    private func unwatch(_ token: UUID) {
        lifecycle.withLock { $0.watchers[token] = nil }
    }

    // MARK: Session

    func hello(clientVersion: Int, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        // The client compares the versions (`ProtocolVersion.check`), so every client gets the
        // daemon's own and can show the mismatch message.
        let gate = state.gate
        respond(reply, gated: false) {
            DaemonInfo(
                protocolVersion: ProtocolVersion.current, daemonVersion: DaemonVersion.app,
                starting: gate.isStarting ? true : nil)
        }
    }

    // MARK: Configuration

    func effectiveConfig(
        projectId: String, agentId: String, overrides: Data,
        reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        let gate = state.gate
        Task {
            do throws(AviaryError) {
                try await gate.wait()
                try Self.check(text: projectId, limit: Limit.nameBytes, what: "The project id")
                try Self.check(text: agentId, limit: Limit.nameBytes, what: "The agent id")
                guard overrides.count <= Limit.requestBytes else {
                    throw Self.tooLarge("The overrides")
                }
                // No caller passes `overrides`
                // yet, so only none (empty data or an empty object) is accepted.
                let text = String(decoding: overrides, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard text.isEmpty || text == "{}" || text == "null" else {
                    throw AviaryError(
                        .invalidState,
                        message: "Run-level overrides are not in this version of Aviary.")
                }
                // The reply is the effective configuration's own JSON, not wrapped again.
                reply(try await services.effectiveConfig(projectId, agentId), nil)
            } catch {
                reply(nil, XPCEnvelope.reply(Result<DaemonInfo, AviaryError>.failure(error)).error)
            }
        }
    }

    func readConfigFile(path: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ConfigFileText in
            try Self.check(text: path, limit: Limit.pathBytes, what: "The path")
            return try await services.config.read(path: path)
        }
    }

    func validateConfig(
        path: String, text: String, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> [Diagnostic] in
            try Self.check(text: path, limit: Limit.pathBytes, what: "The path")
            try Self.check(text: text, limit: Limit.textBytes, what: "The text")
            return try await services.config.validate(path: path, text: text)
        }
    }

    func saveConfigFile(
        path: String, text: String, baseHash: String,
        reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ConfigSaveResult in
            try Self.check(text: path, limit: Limit.pathBytes, what: "The path")
            try Self.check(text: text, limit: Limit.textBytes, what: "The text")
            try Self.check(text: baseHash, limit: Limit.nameBytes, what: "The base hash")
            try Self.checkPolicy(save: path, text: text, store: services.config)
            let saved = try await services.config.save(path: path, text: text, baseHash: baseHash)
            await services.recordPolicy()
            return saved
        }
    }

    /// `saveConfigFile` has no run: the policy refuses either
    /// policy path, and the policy the daemon reads now refuses a file that sets a forced key to
    /// another value or a value outside its `allow`. A text that does not parse is left to the
    /// save, which refuses it as invalid.
    static func checkPolicy(save path: String, text: String, store: ConfigStore)
        throws(AviaryError)
    {
        let loader = store.loader
        try PolicyGate.checkWriteTarget(
            path,
            policyPaths: [loader.root.policyFilePath, loader.systemPolicyPath]
                + [loader.managedPath].compactMap { $0 })
        guard let policy = loader.load().policyInForce else { return }
        // Before the text is read: with no policy to check against nothing is saved.
        try PolicyGate.checkReadable(policy)
        guard
            let root = try? YamsParser().parse(
                Data(text.utf8), fileURL: URL(fileURLWithPath: path)
            ).root
        else { return }
        try PolicyGate.checkFile(root, under: policy)
    }

    // MARK: Runs

    func resumeLog(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ResumeLogReply in
            ResumeLogReply(problem: await services.resumeLog())
        }
    }

    func startRun(
        request: Data, progress: RunProgressSink,
        reply: @escaping @Sendable (Data?, FileHandle?, Data?) -> Void
    ) {
        let services = services
        let state = state
        let sink = ProgressRelay(progress)
        let starter = StartWatch()
        // A client that goes away before it has the reply must not leave a run behind. The
        // run is stopped at once when its id is known, or as soon as the start returns.
        let token = watch {
            if let id = starter.markGone(), let run = RunID(rawValue: id) {
                Task { try? await services.runs.stopForLostClient(run) }
            }
        }
        let gate = state.gate
        Task {
            defer { unwatch(token) }
            let launch: RunLaunch
            let payload: Data
            do throws(AviaryError) {
                try await gate.wait()
                // Counted, so a stop that begins now waits for this start.
                guard state.beginStart() else {
                    throw AviaryError.daemonStopping
                }
                defer { state.endStart() }
                let parsed = try Self.parse(startRequest: request)
                // A folder check nobody waits for any more is ended.
                let outcome: Result<RunLaunch, AviaryError> = await FolderScanStop.$requested
                    .withValue({ starter.isGone }) {
                        do throws(AviaryError) {
                            let progress: @Sendable (RunProgress) -> Void = {
                                starter.note($0.runId)
                                sink.send($0)
                            }
                            if parsed.place != nil {
                                guard let cluster = services.cluster else {
                                    throw ClusterRunControl.notThere()
                                }
                                return .success(try await cluster.start(parsed, progress: progress))
                            }
                            return .success(
                                try await services.runs.start(parsed, progress: progress))
                        } catch {
                            return .failure(error)
                        }
                    }
                launch = try outcome.get()
                let filter = await Self.terminalFilter(of: launch.runId, services)
                do throws(AviaryError) {
                    payload = try XPCEnvelope.encode(
                        StartRunReply(
                            runId: launch.runId.rawValue, banner: launch.banner,
                            warnings: launch.warnings, terminalFilter: filter,
                            liveRun: launch.liveRun ? true : nil))
                } catch {
                    Self.closeDaemonCopy(of: launch.terminal)
                    throw error
                }
            } catch {
                let failed = XPCEnvelope.reply(Result<StartRunReply, AviaryError>.failure(error))
                reply(nil, nil, failed.error)
                return
            }
            // A resume that met the live run of its chain
            // started nothing. That run is not this client's to stop when it goes away.
            if launch.liveRun {
                reply(payload, nil, nil)
                return
            }
            if starter.finish(launch.runId.rawValue) {
                Self.closeDaemonCopy(of: launch.terminal)
                Self.logger.notice("the client of a start went away; stopping the run")
                try? await services.runs.stopForLostClient(launch.runId)
                return
            }
            reply(payload, launch.terminal, nil)
            // The reply is encoded by now and the system holds its own copy of the descriptor.
            // The daemon's copy must go, or the relay never sees the client close.
            Self.closeDaemonCopy(of: launch.terminal)
        }
    }

    func attachRun(runId: String, reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        let services = services
        let state = state
        let gate = state.gate
        Task {
            let terminal: FileHandle
            do throws(AviaryError) {
                try await gate.wait()
                guard !state.isStopping else { throw AviaryError.daemonStopping }
                let id = try Self.runID(runId)
                let services = await Self.holder(runId, services)
                do throws(AviaryError) {
                    terminal = try await services.runs.attach(id)
                } catch  where error.code == .notFound {
                    // A run the coordinator no longer holds but the database knows has ended.
                    if try await services.reader.get(id) != nil {
                        throw AviaryError(
                            .invalidState,
                            message: "The run \(id.rawValue) is not Running. "
                                + "Only a Running run can be attached.")
                    }
                    throw error
                }
            } catch {
                reply(nil, XPCEnvelope.reply(Result<RunSummary, AviaryError>.failure(error)).error)
                return
            }
            reply(terminal, nil)
            // As for `startRun`: the system holds its own copy now, and the daemon's must go so
            // the relay sees the client close.
            Self.closeDaemonCopy(of: terminal)
        }
    }

    func openShell(
        runId: String, rows: Int, columns: Int,
        reply: @escaping @Sendable (FileHandle?, Data?) -> Void
    ) {
        let services = services
        let state = state
        let gate = state.gate
        Task {
            let shell: FileHandle
            do throws(AviaryError) {
                try await gate.wait()
                guard !state.isStopping else { throw AviaryError.daemonStopping }
                let id = try Self.runID(runId)
                guard ShellLimits.dimension.contains(rows), ShellLimits.dimension.contains(columns)
                else {
                    throw AviaryError(.invalidState, message: ShellLimits.sizeMessage)
                }
                do throws(AviaryError) {
                    shell = try await services.runs.openShell(id, rows: rows, columns: columns)
                } catch  where error.code == .notFound {
                    // A run the coordinator no longer holds but the database knows has ended.
                    if try await services.reader.get(id) != nil {
                        throw RunCoordinator.notRunningForShells(id)
                    }
                    throw error
                }
            } catch {
                reply(nil, XPCEnvelope.reply(Result<RunSummary, AviaryError>.failure(error)).error)
                return
            }
            reply(shell, nil)
            // As for `attachRun`: the system holds its own copy now, and the daemon's must go
            // so the relay sees the client close.
            Self.closeDaemonCopy(of: shell)
        }
    }

    func openSSH(runId: String, reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        let services = services
        let state = state
        let gate = state.gate
        Task {
            let connection: FileHandle
            do throws(AviaryError) {
                try await gate.wait()
                guard !state.isStopping else { throw AviaryError.daemonStopping }
                let id = try Self.runID(runId)
                let guest: any GuestConnection
                do throws(AviaryError) {
                    guest = try await services.runs.openSSH(id)
                } catch  where error.code == .notFound {
                    // As for the shell: a run the database knows has ended.
                    if try await services.reader.get(id) != nil {
                        throw RunCoordinator.notRunningForShells(id)
                    }
                    throw error
                }
                connection = try SSHRelay.open(guest: guest)
            } catch {
                reply(nil, XPCEnvelope.reply(Result<RunSummary, AviaryError>.failure(error)).error)
                return
            }
            reply(connection, nil)
            // As for the shell: the system holds its own copy now, and the daemon's must go so
            // the relay sees the client close.
            Self.closeDaemonCopy(of: connection)
        }
    }

    func openDesktopSSH(reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        let services = services
        let state = state
        let gate = state.gate
        Task {
            let connection: FileHandle
            do throws(AviaryError) {
                try await gate.wait()
                guard !state.isStopping else { throw AviaryError.daemonStopping }
                try await Self.checkFeature(.desktopSSH, run: nil, services)
                connection = try SSHRelay.open(guest: try await services.runs.openDesktopSSH())
            } catch {
                reply(nil, XPCEnvelope.reply(Result<RunSummary, AviaryError>.failure(error)).error)
                return
            }
            reply(connection, nil)
            Self.closeDaemonCopy(of: connection)
        }
    }

    /// The path of the person's private key; the pair is made first when
    /// it is missing. Only the path leaves the daemon, never a key byte.
    func sshKeyPath(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> SSHKeyPathReply in
            try await Self.checkFeature(.desktopSSH, run: nil, services)
            return SSHKeyPathReply(path: try services.sshKeyPath())
        }
    }

    /// The folders the Desktop run shares, and whether the person's list
    /// is in force.
    func desktopRoots(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> DesktopRootsReply in
            try await Self.checkFeature(.desktopSSH, run: nil, services)
            return try await services.desktopRoots()
        }
    }

    /// Saves the person's list; a folder the share rules refuse refuses
    /// the whole list.
    func setDesktopRoots(
        roots: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> DesktopRootsReply in
            try await Self.checkFeature(.desktopSSH, run: nil, services)
            let list = try XPCEnvelope.decode([String].self, from: roots)
            return try await services.setDesktopRoots(list)
        }
    }

    /// Takes one folder out of the always-writable list.
    func removeDesktopWritable(
        path: String, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> DesktopRootsReply in
            try await Self.checkFeature(.desktopSSH, run: nil, services)
            return try await services.removeDesktopWritable(path)
        }
    }

    func stopRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunSummary in
            let id = try Self.runID(runId)
            let services = await Self.holder(runId, services)
            try await services.runs.stop(id)
            return try await Self.summary(of: id, services)
        }
    }

    /// Pause by hand. The run id is checked before the coordinator sees it.
    func pauseRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> RunSummary in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let id = try Self.runID(runId)
            do throws(AviaryError) {
                try await services.runs.pause(id)
            } catch  where error.code == .notFound {
                // A run the coordinator no longer holds but the database knows has ended.
                if try await services.reader.get(id) != nil {
                    throw RunCoordinator.notPausable(id)
                }
                throw error
            }
            return try await Self.summary(of: id, services)
        }
    }

    func setRunLabel(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunSummary in
            guard request.count <= Limit.requestBytes else { throw Self.tooLarge("The request") }
            let label = try XPCEnvelope.decode(SetRunLabelRequest.self, from: request)
            let id = try Self.runID(label.runId)
            let services = await Self.holder(label.runId, services)
            guard try await services.reader.get(id) != nil else { throw Self.notFound(label.runId) }
            // A given title is cleaned; an empty one clears. No title and no clear leaves it.
            let title: String??
            if let given = label.title {
                title = .some(SetRunLabelRequest.cleanTitle(given))
            } else if label.clearTitle {
                title = .some(nil)
            } else {
                title = nil
            }
            try await services.setRunLabel(id, title, label.pinned)
            return try await Self.summary(of: id, services)
        }
    }

    func setKeepRunning(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunSummary in
            guard request.count <= Limit.requestBytes else { throw Self.tooLarge("The request") }
            let wanted = try XPCEnvelope.decode(SetKeepRunningRequest.self, from: request)
            let id = try Self.runID(wanted.runId)
            guard let run = try await services.reader.get(id) else {
                throw Self.notFound(wanted.runId)
            }
            try await services.setKeepRunning(run, wanted)
            return try await Self.summary(of: id, services)
        }
    }

    func listRuns(filter: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> [RunSummary] in
            guard filter.count <= Limit.requestBytes else { throw Self.tooLarge("The filter") }
            // An empty filter means the default one.
            let request =
                filter.isEmpty
                ? RunListRequest() : try XPCEnvelope.decode(RunListRequest.self, from: filter)
            guard request.limit >= 1, request.limit <= Limit.page, request.offset >= 0,
                request.offset <= 1_000_000
            else {
                throw AviaryError(
                    .invalidState,
                    message: "The page must hold 1 to \(Limit.page) runs and start at 0 or more.")
            }
            if let projectId = request.projectId {
                try Self.check(text: projectId, limit: Limit.nameBytes, what: "The project id")
            }
            var summaries: [RunSummary] = []
            let (runs, there) = try await Self.page(request, services)
            // One call for the page; only ended runs are checked.
            let refusals = await services.runs.resumeRefusals(runs)
            for run in runs {
                if there.contains(run.id) {
                    summaries.append(
                        try await Self.summary(of: run.id, Self.holder(run.id.rawValue, services)))
                    continue
                }
                var summary = Self.summary(run, services)
                summary.networkMode = await services.allow.networkMode(run: run)
                summary.resumeRefusal = refusals[run.id]
                summaries.append(summary)
            }
            return summaries
        }
    }

    func getRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunSummary in
            let id = try Self.runID(runId)
            return try await Self.summary(of: id, Self.holder(runId, services))
        }
    }

    func runResult(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunResultReply in
            guard let run = try await services.reader.get(try Self.runID(runId)) else {
                throw Self.notFound(runId)
            }
            return try HeadlessResult.reply(for: run)
        }
    }

    func listImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ImageListReply in
            // The app starts a base build by itself only when this is true. A
            // configuration that does not load answers false: a base build is a
            // download and a long job, and the person may have turned it off in that file.
            let settings = await services.globalImageSettings()
            return ImageListReply(
                images: try await services.listImages(
                    settings?.maxAgeDays ?? ImageSettings.defaultMaxAgeDays),
                autoRebuild: settings?.autoRebuild ?? false)
        }
    }

    // MARK: Image builds

    func imageStatus(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ImageStatusReply in
            try await services.images.status(try Self.parse(imageRequest: request))
        }
    }

    func buildImage(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BuildStartReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            return try await services.images.buildImage(try Self.parse(imageRequest: request))
        }
    }

    func buildBase(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BuildStartReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            return try await services.images.buildBase(try Self.parse(baseRequest: request))
        }
    }

    func cancelBuild(buildId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> BuildSummary in
            try await services.images.cancel(try Self.buildID(buildId))
        }
    }

    func listBuilds(filter: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> [BuildSummary] in
            try await services.images.list(try Self.parse(buildFilter: filter))
        }
    }

    func readBuildLog(
        buildId: String, offset: Int, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> BuildLogChunk in
            let id = try Self.buildID(buildId)
            guard offset >= 0, offset <= Limit.logOffset else {
                throw AviaryError(
                    .invalidState, message: "The log offset must be 0 or more and in range.")
            }
            let chunk = try await services.images.readLog(
                id, offset: offset, maxBytes: BuildLogChunk.maxBytes)
            return Self.bounded(chunk, of: id, from: offset)
        }
    }

    /// The chunk as it may leave the daemon: never more than `BuildLogChunk.maxBytes`, with the
    /// id asked for and the next offset counted from the bytes it really holds. A chunk cut here
    /// is not the end of the log, so it is not `ended`.
    static func bounded(_ chunk: BuildLogChunk, of id: BuildID, from offset: Int) -> BuildLogChunk {
        var bounded = chunk
        bounded.buildId = id.rawValue
        if chunk.bytes.count > BuildLogChunk.maxBytes {
            bounded.bytes = Data(chunk.bytes.prefix(BuildLogChunk.maxBytes))
            bounded.ended = false
        }
        bounded.nextOffset = offset + bounded.bytes.count
        return bounded
    }

    /// A build id of the daemon's own form, `build_<ULID>`. Anything else is an unknown build,
    /// and its text is not echoed back.
    static func buildID(_ text: String) throws(AviaryError) -> BuildID {
        guard text.utf8.count <= Limit.nameBytes, let id = BuildID(rawValue: text) else {
            throw AviaryError(.notFound, message: "No build with this id exists.")
        }
        return id
    }

    /// Checks a request field the way `startRun` does, with the same refusal.
    private static func refuse(_ what: String) -> AviaryError {
        AviaryError(.invalidState, message: "The request is not valid: \(what).")
    }

    /// An agent id: not empty, bounded, and without control characters.
    static func checkAgent(_ agentId: String) throws(AviaryError) {
        guard !agentId.isEmpty, agentId.utf8.count <= Limit.nameBytes,
            !agentId.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { throw refuse("the agent id") }
    }

    /// A project root: absolute, bounded, and without a NUL, as in `startRun`.
    static func checkProjectRoot(_ path: String) throws(AviaryError) {
        guard path.hasPrefix("/"), path.utf8.count <= Limit.pathBytes, !path.contains("\0")
        else { throw refuse("the project root") }
    }

    static func parse(imageRequest data: Data) throws(AviaryError) -> ImageRequest {
        guard data.count <= Limit.requestBytes else { throw tooLarge("The request") }
        let request = try XPCEnvelope.decode(ImageRequest.self, from: data)
        try checkProjectRoot(request.projectRoot)
        try checkAgent(request.agentId)
        return request
    }

    static func parse(baseRequest data: Data) throws(AviaryError) -> BuildBaseRequest {
        guard data.count <= Limit.requestBytes else { throw tooLarge("The request") }
        let request = try XPCEnvelope.decode(BuildBaseRequest.self, from: data)
        try checkAgent(request.agentId)
        if let base = request.baseDefinition {
            guard !base.isEmpty, base.utf8.count <= Limit.nameBytes,
                !base.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
            else { throw refuse("the base definition") }
        }
        return request
    }

    static func parse(buildFilter data: Data) throws(AviaryError) -> BuildListRequest {
        guard data.count <= Limit.requestBytes else { throw tooLarge("The filter") }
        // An empty filter means the default one.
        let filter =
            data.isEmpty
            ? BuildListRequest() : try XPCEnvelope.decode(BuildListRequest.self, from: data)
        guard filter.limit >= 1, filter.limit <= Limit.page, filter.offset >= 0,
            filter.offset <= 1_000_000
        else {
            throw AviaryError(
                .invalidState,
                message: "The page must hold 1 to \(Limit.page) builds and start at 0 or more.")
        }
        if let root = filter.projectRoot { try checkProjectRoot(root) }
        if let agent = filter.agentId { try checkAgent(agent) }
        return filter
    }

    // MARK: Helpers

    /// Runs `work` in a task and sends its result, or its error, as the reply.
    /// Every call writes one outcome line: its name, the time it took and, when
    /// it was refused, the reason. A read that worked is a debug line; a change is a notice.
    private func respond<T: Encodable & Sendable>(
        _ reply: @escaping @Sendable (Data?, Data?) -> Void, function: String = #function,
        gated: Bool = true,
        _ work: @escaping @Sendable () async throws(AviaryError) -> T
    ) {
        let name = AviaryLog.callName(function)
        let gate = state.gate
        Task {
            let began = ContinuousClock.now
            let result: Result<T, AviaryError>
            do throws(AviaryError) {
                // Every call but `hello` waits for the start-up recovery.
                if gated { try await gate.wait() }
                result = .success(try await work())
            } catch {
                result = .failure(error)
            }
            let failure: AviaryError? =
                if case .failure(let error) = result { error } else { nil }
            AviaryLog.outcome(
                Self.logger, side: "daemon", call: name,
                ms: AviaryLog.milliseconds(since: began), error: failure)
            let made = XPCEnvelope.reply(result)
            reply(made.payload, made.error)
        }
    }

    // MARK: Credentials

    func setCredential(
        request: Data, secret: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> CredentialSummary in
            // The secret becomes a `Secret` before anything else is read. The errors of its
            // checks name a length or a rule, never a byte of the value.
            let value = try Self.secret(secret)
            // Only `chooseLink` stores the link marker. Pasted, it could make a
            // slot look linked, so it is refused for every slot.
            guard !HostKeychainLink.isMarker(value) else {
                throw AviaryError(
                    .configInvalid,
                    message: "This value is reserved by Aviary and cannot be stored as a secret.")
            }
            guard request.count <= Limit.credentialRequestBytes else {
                throw Self.tooLarge("The request")
            }
            let parsed = try XPCEnvelope.decode(SetCredentialRequest.self, from: request)
            let checked = try Self.check(parsed)
            let agents = V1Defaults.bundledAgentIDs.compactMap(services.agentCredentials)
            if let use = checked.use,
                agents.joined().flatMap(\.choices).contains(where: {
                    $0.environment == use.variable
                })
            {
                throw KeyUse.reserved(use.variable)
            }
            return try await services.credentials.set(checked, secret: value)
        }
    }

    func removeCredential(slot: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> CredentialRemoved in
            let name = try Self.slotName(slot)
            try await services.credentials.remove(name)
            return CredentialRemoved(slot: name.rawValue)
        }
    }

    func listCredentials(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> [CredentialSummary] in
            try await services.credentials.list()
        }
    }

    /// The secret of `setCredential` as a `Secret`: 1 to `Secret.maximumBytes` bytes of
    /// printable ASCII.
    static func secret(_ data: Data) throws(AviaryError) -> Secret {
        guard data.count <= Secret.maximumBytes else {
            throw AviaryError(
                .invalidState,
                message: "The credential is longer than \(Secret.maximumBytes) bytes.")
        }
        do {
            return try Secret(bytes: data)
        } catch {
            throw credentialError(error)
        }
    }

    /// A slot name of the schema's `identifier` form. The text is not echoed back.
    static func slotName(_ text: String) throws(AviaryError) -> SlotName {
        guard text.utf8.count <= SlotName.maximumLength else {
            throw credentialError(AviaryError(.invalidState, message: "The slot name is too long."))
        }
        // The real Keychain scope holds no `root-` name: other roots' items start so.
        guard !text.hasPrefix(KeychainScope.reservedSlotPrefix) else {
            throw KeychainSecretStore.reserved
        }
        do {
            return try SlotName(text)
        } catch {
            throw credentialError(error)
        }
    }

    /// The checks of a `setCredential` request, with the validators of the credential store:
    /// the slot name, the label, the hosts (at least one), the kind and the placeholder prefix.
    static func check(_ request: SetCredentialRequest) throws(AviaryError) -> CheckedCredential {
        let slot = try slotName(request.slot)
        let kind: CredentialKind
        switch request.kind {
        case .header:
            guard let header = request.header else {
                throw refuse("a header credential needs a header name")
            }
            // A secret in a header that routes or frames the request could
            // move or split it, so those names are refused (defence in depth; the gateway's
            // HTTP client also sets them itself).
            let lowered = header.lowercased()
            guard !Self.reservedHeaders.contains(lowered), !lowered.hasPrefix("proxy-") else {
                throw refuse("the header name is one the gateway sets itself")
            }
            kind = .header(
                name: header, format: request.format ?? CredentialKind.secretMarker)
        case .basic:
            guard request.header == nil, request.format == nil else {
                throw refuse("a basic auth credential takes no header and no format")
            }
            kind = .basicAuth
        }
        // A slot with no host. The secret could go nowhere, so it is refused.
        guard !request.hosts.isEmpty else { throw refuse("a credential names at least one host") }
        let prefix = request.placeholderPrefix ?? Placeholder.defaultPrefix
        guard request.variable != nil || request.projects == nil else {
            throw refuse("only a key with a variable names projects")
        }
        let use: KeyUse?
        do {
            use = try request.variable.map { try KeyUse(variable: $0, projects: request.projects) }
            try CredentialStore.validate(label: request.label)
            try CredentialStore.validate(hosts: request.hosts)
            try kind.validate()
            try CredentialStore.validate(placeholderPrefix: prefix)
        } catch {
            throw credentialError(error)
        }
        return CheckedCredential(
            slot: slot, label: request.label, kind: kind, hosts: request.hosts,
            placeholderPrefix: prefix, use: use)
    }

    /// Header names a credential may not fill: the ones that route or frame a request, and the
    /// hop-by-hop ones (RFC 9110 7.6.1).
    static let reservedHeaders: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection", "keep-alive", "te",
        "trailer", "upgrade", "expect",
    ]

    /// An error of the credential code as an `AviaryError`. Another error's text is not
    /// passed on, since it is not known to be free of the value.
    static func credentialError(_ error: any Error) -> AviaryError {
        (error as? AviaryError)
            ?? AviaryError(.internal, message: "The credential request could not be handled.")
    }

    // MARK: Session settings

    func runPolicy(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunPolicyReply in
            guard request.count <= Limit.allowRequestBytes else {
                throw Self.tooLarge("The request")
            }
            let parsed = try XPCEnvelope.decode(RunPolicyRequest.self, from: request)
            let id = try Self.runID(parsed.runId)
            let services = await Self.holder(parsed.runId, services)
            guard let run = try await services.reader.get(id) else {
                throw Self.notFound(id.rawValue)
            }
            return try await services.allow.policy(run: run)
        }
    }

    func setNetworkMode(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> SetNetworkModeReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            guard request.count <= Limit.allowRequestBytes else {
                throw Self.tooLarge("The request")
            }
            let parsed = try XPCEnvelope.decode(SetNetworkModeRequest.self, from: request)
            let id = try Self.runID(parsed.runId)
            let services = await Self.holder(parsed.runId, services)
            guard let run = try await services.reader.get(id) else {
                throw Self.notFound(id.rawValue)
            }
            // An ended run keeps the mode for its next start; the service decides.
            let ended = run.state == .completed || run.state == .failed || run.state == .interrupted
            let isActive = await services.runs.activeRuns.contains(id)
            guard ended || (run.state == .running && isActive) else {
                throw AviaryError(
                    .invalidState,
                    message: "The run \(id.rawValue) is not Running. The network mode of a "
                        + "run can only change while it runs.")
            }
            return try await services.allow.setNetworkMode(parsed.mode, run: run)
        }
    }

    func setAgentPermissions(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> SetAgentPermissionsReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            guard request.count <= Limit.allowRequestBytes else {
                throw Self.tooLarge("The request")
            }
            let parsed = try XPCEnvelope.decode(SetAgentPermissionsRequest.self, from: request)
            let id = try Self.runID(parsed.runId)
            let services = await Self.holder(parsed.runId, services)
            guard let run = try await services.reader.get(id) else {
                throw Self.notFound(id.rawValue)
            }
            var answer = try await services.allow.setAgentPermissions(parsed.mode, run: run)
            // The project file is written for the next start as before;
            // a Running run is also asked to move its live mode.
            if run.state == .running {
                let live = await Self.setLivePermission(parsed.mode, run: run, services)
                answer.liveAsked = live.asked
                answer.liveRefusal = live.refusal
            }
            return answer
        }
    }

    /// The live part of `setAgentPermissions` for a Running run. Only Claude Code reports and
    /// takes a live mode; Codex and any other agent are told the setting waits for the next
    /// start. The agent is known by its id `claude-code`.
    static func setLivePermission(
        _ setting: AgentPermissionMode, run: Run, _ services: ServeServices
    ) async -> (asked: AgentLiveMode?, refusal: String?) {
        guard run.agentId == "claude-code" else {
            return (
                nil,
                "This agent has no live permission mode: the setting applies at the next start."
            )
        }
        guard let target = AgentLiveMode(setting: setting) else {
            return (nil, "This setting has no live mode: it applies at the next start.")
        }
        return await services.runs.setLivePermissionMode(run.id, target)
    }

    // MARK: Run settings. Protocol 16.

    func runSettings(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunSettingsReply in
            guard request.count <= Limit.allowRequestBytes else {
                throw Self.tooLarge("The request")
            }
            let parsed = try XPCEnvelope.decode(RunSettingsRequest.self, from: request)
            let id = try Self.runID(parsed.runId)
            guard let run = try await services.reader.get(id) else {
                throw Self.notFound(id.rawValue)
            }
            return try await services.allow.runSettings(run: run)
        }
    }

    /// The service checks the key and the value; here only the size and the run. No message
    /// quotes the request's key or value: only a key of the fixed list is ever named.
    func setProjectSetting(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> SetProjectSettingReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            guard request.count <= Limit.allowRequestBytes else {
                throw Self.tooLarge("The request")
            }
            let parsed = try XPCEnvelope.decode(SetProjectSettingRequest.self, from: request)
            let id = try Self.runID(parsed.runId)
            guard let run = try await services.reader.get(id) else {
                throw AviaryError(.notFound, message: "The run does not exist.")
            }
            return try await services.allow.setProjectSetting(parsed, run: run)
        }
    }

    /// The open access requests of one run or of all runs. Read only.
    func accessRequests(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> [AccessRequest] in
            guard request.count <= Limit.requestBytes else { throw Self.tooLarge("The request") }
            let parsed = try XPCEnvelope.decode(AccessRequestsRequest.self, from: request)
            var run: RunID?
            if let text = parsed.runId { run = try Self.runID(text) }
            if let run {
                return await Self.holder(run.rawValue, services).accessRequests.open(run: run)
            }
            let all = await services.accessRequests.open(run: nil)
            guard let there = await services.cluster?.openRequests(), !there.isEmpty else {
                return all
            }
            return (all + there).sorted { $0.raisedAt < $1.raisedAt }
        }
    }

    /// Answers one open request. An id that is not open, or a run that does not exist, is
    /// `notFound`. No message quotes the request's text.
    func answerAccessRequest(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> AccessRequest in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            guard request.count <= Limit.requestBytes else { throw Self.tooLarge("The request") }
            let parsed = try XPCEnvelope.decode(AnswerAccessRequestRequest.self, from: request)
            let run = try Self.runID(parsed.runId)
            let services = await Self.holder(parsed.runId, services)
            guard parsed.id.utf8.count <= Limit.nameBytes, !parsed.id.isEmpty else {
                throw AviaryError(.notFound, message: "The request does not exist.")
            }
            guard
                let answered = try await services.accessRequests.answer(
                    run: run, id: parsed.id, answer: parsed.answer)
            else {
                throw AviaryError(.notFound, message: "The request does not exist.")
            }
            return answered
        }
    }

    /// Takes the Mac's version of one file changed on both sides. The
    /// path is checked for its form here; the service checks that the run is active and that
    /// the path is one of its current conflicts. No message quotes the path.
    func takeMacVersion(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> TakeMacVersionReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            guard request.count <= Limit.requestBytes else { throw Self.tooLarge("The request") }
            let parsed = try XPCEnvelope.decode(TakeMacVersionRequest.self, from: request)
            let run = try Self.runID(parsed.runId)
            if let violation = parsed.violation { throw violation }
            try await services.macSync.takeMacVersion(run: run, path: parsed.path)
            return TakeMacVersionReply(runId: parsed.runId, path: parsed.path)
        }
    }

    func importFiles(
        request: Data, files: [FileHandle], reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        // Too many handles are closed at once, before any task starts.
        guard files.count <= FileImportLimits.maxFiles else {
            Self.logImport(runId: nil, files: files, outcome: AviaryError.Code.capacity.rawValue)
            for handle in files { try? handle.close() }
            respond(reply) { () async throws(AviaryError) -> ImportFilesReply in
                throw AviaryError(
                    .capacity,
                    message: "At most \(FileImportLimits.maxFiles) files can be given at once.")
            }
            return
        }
        let services = services
        let state = state
        let handed = files.map { RunFileInbox.File(name: "", handle: $0) }
        respond(reply) { () async throws(AviaryError) -> ImportFilesReply in
            // The daemon's copies of the descriptors go whatever the outcome.
            defer { for file in handed { try? file.handle.close() } }
            // One log line per call, written before the handles close.
            var runId: String?
            var outcome = "ok"
            defer { Self.logImport(runId: runId, files: files, outcome: outcome) }
            do throws(AviaryError) {
                return try await Self.importParsed(
                    request: request, handed: handed, services: services, state: state,
                    runId: &runId)
            } catch {
                outcome = error.code.rawValue
                throw error
            }
        }
    }

    /// One line per `importFiles` call: the run, the number of files, their bytes
    /// and the outcome. No file name is written.
    private static func logImport(runId: String?, files: [FileHandle], outcome: String) {
        var bytes: Int64 = 0
        for handle in files {
            var info = stat()
            if fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
                bytes += Int64(info.st_size)
            }
        }
        let line =
            "importFiles run \(runId ?? "none") files \(files.count) bytes \(bytes) "
            + "outcome \(outcome)"
        logger.notice("\(line, privacy: .public)")
    }

    private static func importParsed(
        request: Data, handed: [RunFileInbox.File], services: ServeServices, state: ServeState,
        runId: inout String?
    ) async throws(AviaryError) -> ImportFilesReply {
        guard !state.isStopping else { throw AviaryError.daemonStopping }
        guard request.count <= Limit.allowRequestBytes else {
            throw Self.tooLarge("The request")
        }
        let parsed = try XPCEnvelope.decode(ImportFilesRequest.self, from: request)
        let id = try Self.runID(parsed.runId)
        runId = id.rawValue
        guard parsed.names.count == handed.count else {
            throw AviaryError(
                .invalidState, message: "Each file needs exactly one name.")
        }
        guard parsed.names.allSatisfy({ $0.utf8.count <= FileImportLimits.maxGivenNameBytes })
        else {
            throw Self.tooLarge("A file name")
        }
        let named = zip(parsed.names, handed).map {
            RunFileInbox.File(name: $0.0, handle: $0.1.handle)
        }
        do throws(AviaryError) {
            let paths = try await services.importFiles(id, named)
            return ImportFilesReply(runId: id.rawValue, paths: paths)
        } catch  where error.code == .notFound {
            // A run the coordinator no longer holds but the database knows has ended.
            if try await services.reader.get(id) != nil {
                throw RunCoordinator.notRunningForFiles(id)
            }
            throw error
        }
    }

    func removeRule(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> RemoveRuleReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            guard request.count <= Limit.allowRequestBytes else {
                throw Self.tooLarge("The request")
            }
            let parsed = try XPCEnvelope.decode(RemoveRuleRequest.self, from: request)
            let id = try Self.runID(parsed.runId)
            let services = await Self.holder(parsed.runId, services)
            guard SlotName.isValid(parsed.ruleId) else {
                throw AviaryError(.invalidState, message: "The rule id is not valid.")
            }
            guard let run = try await services.reader.get(id) else {
                throw Self.notFound(id.rawValue)
            }
            // An ended run takes the change for its next start; the service decides.
            let isActive = await services.runs.activeRuns.contains(id)
            guard LiveAllowRules.hasEnded(run) || (run.state == .running && isActive) else {
                throw AviaryError(
                    .invalidState,
                    message: "The run \(id.rawValue) is not Running. A rule can only be removed "
                        + "while it runs or after it ended.")
            }
            return try await services.allow.remove(ruleId: parsed.ruleId, run: run)
        }
    }

    // MARK: Allow

    func allowRule(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> AllowRuleReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            guard request.count <= Limit.allowRequestBytes else {
                throw Self.tooLarge("The request")
            }
            let parsed = try XPCEnvelope.decode(AllowRuleRequest.self, from: request)
            let id = try Self.runID(parsed.runId)
            let services = await Self.holder(parsed.runId, services)
            let rule = try AllowRules.gatewayRule(parsed.rule)
            guard let run = try await services.reader.get(id) else {
                throw Self.notFound(id.rawValue)
            }
            // An ended run takes the change for its next start; the service decides.
            let isActive = await services.runs.activeRuns.contains(id)
            guard LiveAllowRules.hasEnded(run) || (run.state == .running && isActive) else {
                throw AviaryError(
                    .invalidState,
                    message: "The run \(id.rawValue) is not Running. A rule can only be added "
                        + "while it runs or after it ended.")
            }
            return try await services.allow.add(rule, written: parsed.rule, run: run)
        }
    }

    // MARK: Changes. Checks: `ChangeRequests`; ids against the database: service.

    func changeSets(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> [ChangeSetSummary] in
            let id = try Self.runID(runId)
            return try await Self.holder(runId, services).changes.changeSets(run: id)
        }
    }

    func changeSet(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ChangeSetPage in
            let checked = try ChangeRequests.changeSet(request)
            return try await Self.holder(checked.runId, services).changes.changeSet(checked)
        }
    }

    func apply(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ApplyResult in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked = try ChangeRequests.apply(request)
            return try await Self.holder(checked.runId, services).changes.apply(checked)
        }
    }

    func discard(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ChangeSetSummary in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked = try ChangeRequests.discard(request)
            return try await Self.holder(checked.runId, services).changes.discard(checked)
        }
    }

    func undo(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ApplyResult in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked = try ChangeRequests.undo(request)
            return try await Self.holder(checked.runId, services).changes.undo(checked)
        }
    }

    func fileDiff(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> FileDiffReply in
            let checked = try ChangeRequests.fileDiff(request)
            return try await Self.holder(checked.runId, services).changes.fileDiff(checked)
        }
    }

    func fileHistory(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> FileHistoryReply in
            let checked = try ChangeRequests.fileHistory(request)
            return try await Self.holder(checked.runId, services).changes.fileHistory(checked)
        }
    }

    func deleteRun(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> DeleteRunReply in
            // A shutdown must not cut a delete between its commit and the folder.
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked = try ChangeRequests.deleteRun(request)
            let services = await Self.holder(checked.runId, services)
            if let id = RunID(rawValue: checked.runId) {
                // First, so a run whose end cannot be stored keeps everything.
                try await services.runs.settleEnd(id)
                // The disks the run kept go with it; only its row says which they are.
                await services.runs.willDelete(id)
            }
            let reply = try await services.changes.deleteRun(checked)
            // The run's browser data scope and its Keychain passwords go with it.
            if let id = RunID(rawValue: reply.runId) { await services.runs.runDeleted(id) }
            return reply
        }
    }

    // MARK: Advice. Protocol 19.

    // MARK: Advice order and undo. Protocol 23.

    // MARK: Golden images. Protocol 26.
    //
    // The daemon trusts no client: every request is decoded (which checks it), checked again
    // here, and only then handed to `services.goldenImages`, which resolves the root to a
    // registered project and refuses an unknown agent.

    /// Decodes a golden image request; any fault is one plain refusal.
    private static func goldenRequest<T: Decodable>(_ type: T.Type, _ data: Data)
        throws(AviaryError) -> T
    {
        do {
            return try XPCEnvelope.decode(type, from: data)
        } catch {
            throw AviaryError(.invalidState, message: "The request is not valid.")
        }
    }

    func listCustomImages(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> [CustomImageSummary] in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked = try Self.goldenRequest(ListCustomImagesRequest.self, request)
            try checked.validate()
            return try await services.goldenImages.list(
                projectRoot: checked.projectRoot, agentId: checked.agentId)
        }
    }

    func startImageSession(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ImageSessionStarted in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.customImages, run: nil, services)
            let checked = try Self.goldenRequest(StartImageSessionRequest.self, request)
            try checked.validate()
            if let tag = checked.tag { _ = try CustomImageTag.parse(tag.rawValue) }
            if let source = checked.sourceId {
                _ = try CustomImageLimits.parse(source.rawValue, as: CustomImageID.self)
            }
            return try await services.goldenImages.startSession(checked)
        }
    }

    func imageSessionStatus(sessionId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ImageSessionStatusReply in
            let id = try CustomImageLimits.parse(sessionId, as: BuildID.self)
            return try await services.goldenImages.sessionStatus(id)
        }
    }

    func openImageSessionShell(
        sessionId: String, rows: Int, columns: Int,
        reply: @escaping @Sendable (FileHandle?, Data?) -> Void
    ) {
        let services = services
        let state = state
        let gate = state.gate
        Task {
            let shell: FileHandle
            do throws(AviaryError) {
                try await gate.wait()
                guard !state.isStopping else { throw AviaryError.daemonStopping }
                try await Self.checkFeature(.customImages, run: nil, services)
                let id = try CustomImageLimits.parse(sessionId, as: BuildID.self)
                try CustomImageLimits.checkShellSize(rows: rows, columns: columns)
                shell = try await services.goldenImages.openSessionShell(
                    id, rows: rows, columns: columns)
            } catch {
                let refusal = Result<CustomImageDone, AviaryError>.failure(error)
                reply(nil, XPCEnvelope.reply(refusal).error)
                return
            }
            reply(shell, nil)
            // As for `openShell`: the system holds its own copy now.
            Self.closeDaemonCopy(of: shell)
        }
    }

    func createCustomImage(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> CreateCustomImageReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.customImages, run: nil, services)
            let checked = try Self.goldenRequest(CreateCustomImageRequest.self, request)
            _ = try CustomImageLimits.parse(checked.sessionId.rawValue, as: BuildID.self)
            if let tag = checked.tag { _ = try CustomImageTag.parse(tag.rawValue) }
            return try await services.goldenImages.create(checked)
        }
    }

    func cancelImageSession(sessionId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> CustomImageDone in
            let id = try CustomImageLimits.parse(sessionId, as: BuildID.self)
            try await services.goldenImages.cancelSession(id)
            return CustomImageDone()
        }
    }

    func renameCustomImageTag(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> CustomImageDone in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.customImages, run: nil, services)
            let checked = try Self.goldenRequest(RenameCustomImageTagRequest.self, request)
            let id = try CustomImageLimits.parse(checked.imageId.rawValue, as: CustomImageID.self)
            if let tag = checked.newTag { _ = try CustomImageTag.parse(tag.rawValue) }
            try await services.goldenImages.renameTag(id, to: checked.newTag)
            return CustomImageDone()
        }
    }

    func deleteCustomImage(imageId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> CustomImageDone in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let id = try CustomImageLimits.parse(imageId, as: CustomImageID.self)
            try await services.goldenImages.delete(id)
            return CustomImageDone()
        }
    }

    func setCustomImageChoice(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> CustomImageDone in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.customImages, run: nil, services)
            let checked = try Self.goldenRequest(SetCustomImageChoiceRequest.self, request)
            try checked.validate()
            if case .tag(let tag) = checked.choice { _ = try CustomImageTag.parse(tag.rawValue) }
            try await services.goldenImages.setChoice(checked)
            return CustomImageDone()
        }
    }

    // MARK: MCP servers. Protocol 33.

    // The list reads the Mac's MCP files and the settings; the write sets
    // mcp.servers.<name>.way at the Global or the project level.

    func mcpServers(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> McpServersReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked = try Self.goldenRequest(McpServersRequest.self, request)
            try checked.validate()
            var answer = try await services.mcp.servers(checked)
            let policy = services.config.loader.load().policyInForce
            answer.servers = answer.servers.map { Self.closed($0, under: policy) }
            return answer
        }
    }

    /// A way a policy leaves nothing to choose for names the policy, and shows its value.
    static func closed(_ row: McpServerRow, under policy: PolicyDocument?) -> McpServerRow {
        let path = PolicyGate.mcpWayPath(row.name)
        guard
            let facts = ConfigKeyRows.facts(
                keys: ["mcp", "servers", row.name, "way"], under: policy),
            facts.locked || facts.allowed?.choices?.count == 1
        else { return row }
        var out = row
        let value =
            policy.flatMap { PolicyGate.forcedValue(at: path, $0)?.string }
            ?? facts.allowed?.choices?.first
        out.way = value.flatMap(McpWay.init(rawValue:)) ?? row.way
        out.policyId = facts.policyId
        out.policyVersion = facts.policyVersion
        return out
    }

    func setMcpServerWay(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> McpServerWayDone in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked = try Self.goldenRequest(SetMcpServerWayRequest.self, request)
            try checked.validate()
            // No run here, so the policy the daemon reads now decides.
            try PolicyGate.checkSet(
                PolicyGate.mcpWayPath(checked.name), to: .string(checked.way.rawValue),
                under: services.config.loader.load().policyInForce)
            try await services.mcp.setWay(checked)
            return McpServerWayDone()
        }
    }

    // MARK: Memory. Protocol 35.

    func memoryOverview(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> MemoryOverviewReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.memory, run: nil, services)
            let checked = try Self.goldenRequest(MemoryOverviewRequest.self, request)
            try checked.validate()
            return try await services.memory.overview(checked)
        }
    }

    func readMemoryFile(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> MemoryFileReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.memory, run: nil, services)
            let checked = try Self.goldenRequest(ReadMemoryFileRequest.self, request)
            try checked.validate()
            return try await services.memory.readFile(checked)
        }
    }

    func memoryLinks(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> MemoryLinksReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.memory, run: nil, services)
            let checked = try Self.goldenRequest(MemoryLinksRequest.self, request)
            try checked.validate()
            return try await services.memory.links(checked)
        }
    }

    func setMemoryLink(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> MemoryLinkDone in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.memory, run: nil, services)
            let checked = try Self.goldenRequest(SetMemoryLinkRequest.self, request)
            try checked.validate()
            return try await services.memory.setLink(checked)
        }
    }

    func memoryProposals(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> MemoryProposalsReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.memory, run: nil, services)
            let checked = try Self.goldenRequest(MemoryProposalsRequest.self, request)
            try checked.validate()
            return try await services.memory.proposals(checked)
        }
    }

    func decideMemoryProposal(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> MemoryProposalDone in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.memory, run: nil, services)
            let checked = try Self.goldenRequest(DecideMemoryProposalRequest.self, request)
            try checked.validate()
            return try await services.memory.decide(checked)
        }
    }

    // MARK: Containers. Protocol 43.

    func containers(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ContainersReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try ContainerRequests.decode(ContainersRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.containers, run: run, services)
            return try await services.containers.containers(run: run)
        }
    }

    func containerLog(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ContainerLogReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try ContainerRequests.decode(ContainerLogRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.containers, run: run, services)
            try ContainerRequests.checkId(parsed.id)
            try ContainerRequests.checkAfter(parsed.after)
            return try await services.containers.log(run: run, id: parsed.id, after: parsed.after)
        }
    }

    func containerAction(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ContainerActionReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try ContainerRequests.decode(ContainerActionRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.containers, run: run, services)
            try ContainerRequests.checkId(parsed.id)
            return try await services.containers.action(
                run: run, id: parsed.id, action: parsed.action)
        }
    }

    func containerImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ContainerImagesReply in
            try await Self.checkFeature(.containers, run: nil, services)
            return try await services.containers.images()
        }
    }

    func removeContainerImage(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ContainerImagesReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try ContainerRequests.decode(RemoveContainerImageRequest.self, request)
            return try await services.containers.removeImage(
                repository: parsed.repository, tag: parsed.tag)
        }
    }

    func clearContainerImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ContainerImagesReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            return try await services.containers.clearImages()
        }
    }

    // MARK: The agent browser. Protocol 46.

    func browserState(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserStateReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserStateRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.browser, run: run, services)
            return try await services.browser.state(run: run)
        }
    }

    func browserWatch(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserDoneReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserWatchRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.browser, run: run, services)
            try await services.browser.watch(
                run: run,
                Self.browserWatch(parsed))
            return BrowserDoneReply(runId: parsed.runId)
        }
    }

    /// The guest's watch of a request. The view goes only when all three of its
    /// members came; the wire check refuses one out of range.
    static func browserWatch(_ parsed: BrowserWatchRequest) -> BrowserWatch {
        guard let width = parsed.viewWidth, let height = parsed.viewHeight,
            let scale = parsed.scale
        else {
            return BrowserWatch(
                target: parsed.target, maxWidth: parsed.maxWidth, maxHeight: parsed.maxHeight)
        }
        return BrowserWatch(
            target: parsed.target, maxWidth: parsed.maxWidth, maxHeight: parsed.maxHeight,
            viewWidth: width, viewHeight: height, scale: scale)
    }

    func browserFrames(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserFramesReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserFramesRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.browser, run: run, services)
            try BrowserRequests.checkAfterSeq(parsed.afterSeq)
            return try await services.browser.frames(run: run, afterSeq: parsed.afterSeq)
        }
    }

    func browserInput(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserDoneReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserInputRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.browser, run: run, services)
            try await services.browser.input(run: run, parsed.input.input)
            return BrowserDoneReply(runId: parsed.runId)
        }
    }

    func browserAction(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserDoneReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserActionRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.browser, run: run, services)
            try await services.browser.action(run: run, parsed.action)
            return BrowserDoneReply(runId: parsed.runId)
        }
    }

    func browserDialogAnswer(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserDoneReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserDialogAnswerRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.browser, run: run, services)
            try await services.browser.dialogAnswer(
                run: run,
                BrowserDialogAnswer(
                    id: parsed.id, accept: parsed.accept, promptText: parsed.promptText))
            return BrowserDoneReply(runId: parsed.runId)
        }
    }

    func browserFileChooserAnswer(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserDoneReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserFileChooserAnswerRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.browser, run: run, services)
            try await services.browser.fileChooserAnswer(
                run: run,
                BrowserFileChooserAnswer(id: parsed.id, cancel: parsed.cancel, paths: parsed.paths))
            return BrowserDoneReply(runId: parsed.runId)
        }
    }

    /// The user and password are never logged or echoed; a refusal names neither.
    func browserAuthAnswer(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserDoneReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserAuthAnswerRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.browser, run: run, services)
            try await services.browser.authAnswer(
                run: run,
                BrowserAuthAnswer(
                    id: parsed.id, cancel: parsed.cancel, user: parsed.user,
                    password: parsed.password))
            return BrowserDoneReply(runId: parsed.runId)
        }
    }

    /// The secret is never logged or echoed; a refusal names neither it nor the fake.
    func browserSecret(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserDoneReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserSecretRequest.self, request)
            let run = try Self.runID(parsed.runId)
            try await Self.checkFeature(.browser, run: run, services)
            let drop = parsed.drop == true
            let secret: Secret
            do {
                // A drop carries no value; `Secret` holds at least one byte, so a
                // stand-in that is never sent fills it.
                secret = try Secret(text: drop ? "-" : parsed.secret)
            } catch {
                throw AviaryError(
                    .invalidState, message: "The password is not valid: use printable characters.")
            }
            if drop, !parsed.secret.isEmpty || !parsed.fake.isEmpty {
                throw AviaryError(.invalidState, message: "A drop carries no password.")
            }
            try await services.browser.secret(
                run: run, host: parsed.host, user: parsed.user, fake: parsed.fake, secret: secret,
                target: parsed.target, field: parsed.field ?? "", drop: drop)
            return BrowserDoneReply(runId: parsed.runId)
        }
    }

    func browserSignIns(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserSignInsReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            try await Self.checkFeature(.browser, run: nil, services)
            let parsed = try BrowserRequests.decode(BrowserSignInsRequest.self, request)
            return try await services.browser.signIns(
                keep: parsed.keep, startPage: parsed.startPage)
        }
    }

    func browserSignInsRemove(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserSignInsRemoveReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserSignInsRemoveRequest.self, request)
            guard BrowserScopeID.isValid(parsed.scope), parsed.site?.isEmpty != true else {
                throw AviaryError(.invalidState, message: "That is not a browser sign-in scope.")
            }
            let removed = try await services.browser.removeSignIns(
                scope: parsed.scope, site: parsed.site)
            return BrowserSignInsRemoveReply(removed: removed)
        }
    }

    func browserLock(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> BrowserDoneReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let parsed = try BrowserRequests.decode(BrowserLockRequest.self, request)
            let run = try Self.runID(parsed.runId)
            // A release always passes, so a lock taken before the policy changed can end.
            if parsed.held { try await Self.checkFeature(.browser, run: run, services) }
            try await services.browser.lock(run: run, held: parsed.held)
            self.keepBrowserLock(run, held: parsed.held)
            return BrowserDoneReply(runId: parsed.runId)
        }
    }

    /// The runs whose browser this connection holds, and whether the release at
    /// the connection's end is set up. Another client of the same person may
    /// release the lock; only the holder's end releases it on its own.
    private let browserLocks = Mutex<(runs: Set<RunID>, watching: Bool)>(([], false))

    private func keepBrowserLock(_ run: RunID, held: Bool) {
        let startWatch = browserLocks.withLock { value -> Bool in
            if held { value.runs.insert(run) } else { value.runs.remove(run) }
            guard held, !value.watching else { return false }
            value.watching = true
            return true
        }
        guard startWatch else { return }
        let services = services
        _ = watch { [self] in
            let runs = self.browserLocks.withLock { value -> Set<RunID> in
                defer { value.runs = [] }
                return value.runs
            }
            guard !runs.isEmpty else { return }
            Task {
                for run in runs { try? await services.browser.lock(run: run, held: false) }
            }
        }
    }

    // MARK: Context commands. Protocol 20.

    func signInWays(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> SignInWaysReply in
            let checked: SignInWaysRequest
            do {
                checked = try XPCEnvelope.decode(SignInWaysRequest.self, from: request)
            } catch {
                throw AviaryError(.invalidState, message: "The request is not valid.")
            }
            // Only the form of an agent id; any other text is an unknown agent and is not echoed.
            guard let all = services.agentCredentials(checked.agentId) else {
                throw AviaryError(.notFound, message: "The agent does not exist.")
            }
            let credentials = RunModelGateway.ways(all, through: services.modelGateway())
            if let link = checked.link {
                try await Self.chooseLink(link, credentials: credentials, services: services)
            }
            // The store's listing holds no secret, only whether one exists.
            let held = try await services.credentials.list()
            let links = services.hostKeychain
            return SignInWayList.reply(
                credentials, held: held, policy: services.currentPolicy(),
                note: { links.note(slot: $0) })
        }
    }

    /// Chooses a link way. The item is read once first, so macOS asks
    /// while the person is looking and a way that cannot work is not chosen. Then the way's slot
    /// gets the way's header, format and hosts and the marker, never the token. The token read
    /// here is dropped (and wiped) when this returns.
    static func chooseLink(
        _ id: String, credentials: [RunAgentCredential], services: ServeServices
    ) async throws(AviaryError) {
        // The id is never echoed: only a link way of this agent is accepted.
        guard let credential = credentials.first(where: { $0.choices.contains { $0.id == id } }),
            let choice = credential.choices.first(where: { $0.id == id }), choice.isLink
        else {
            throw AviaryError(
                .invalidState, message: "The way to link is not a link way of this agent.")
        }
        let slot = try slotName(RunSignIn.slot(of: credential, way: choice.id))
        if let file = choice.fileSource {
            // A sign-in file is read once now, so a way that cannot work is not chosen.
            _ = try services.hostFiles.read(file.item, tokenPrefix: file.tokenPrefix)
        } else {
            guard let link = choice.linkSource else { throw HostKeychainLink.notAllowed() }
            // The only read that may show macOS's prompt: the person is choosing the way now.
            _ = try services.hostKeychain.read(
                link.source, tokenPrefix: link.tokenPrefix, slot: slot.rawValue, mode: .mayPrompt)
        }
        let marker: Secret
        do {
            marker = try HostKeychainLink.marker()
        } catch {
            throw AviaryError(.internal, message: "The link marker could not be made.")
        }
        _ = try await services.credentials.set(
            CheckedCredential(
                slot: slot, label: choice.title,
                kind: .header(name: choice.header, format: choice.format),
                hosts: credential.hosts, placeholderPrefix: Placeholder.defaultPrefix),
            secret: marker)
    }

    // MARK: Context files. Protocol 22.

    func contextFiles(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ContextFilesReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked: ContextFilesRequest
            do {
                checked = try XPCEnvelope.decode(ContextFilesRequest.self, from: request)
            } catch {
                throw AviaryError(.invalidState, message: "The request is not valid.")
            }
            let id = try Self.runID(checked.runId)
            try await Self.checkFeature(.contextFiles, run: id, services)
            return try await services.runs.contextFiles(runId: id)
        }
    }

    func readContextFile(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ContextFileReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked: ContextFileRequest
            do {
                checked = try XPCEnvelope.decode(ContextFileRequest.self, from: request)
            } catch {
                throw AviaryError(.invalidState, message: "The request is not valid.")
            }
            let id = try Self.runID(checked.runId)
            try await Self.checkFeature(.contextFiles, run: id, services)
            // The entry and the number are checked against the run's entries in the
            // coordinator; neither is echoed.
            return try await services.runs.readContextFile(
                runId: id, entry: checked.entry, index: checked.index)
        }
    }

    func runDiskUse(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> RunDiskUseReply in
            // It writes the size to the run's row, so a shutdown refuses it like a delete.
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            // Only the form the daemon makes: another spelling could name the same folder on a
            // case-insensitive volume. Any other text is an unknown run and is never echoed.
            let id = try Self.runID(runId)
            guard id.rawValue == RunIDPrefix.prefix + id.ulid.string else {
                throw AviaryError(.notFound, message: "The run does not exist.")
            }
            return try await Self.holder(id.rawValue, services).changes.runDiskUse(id)
        }
    }

    /// The memory files of a run's saved agent state. Read only, so a shutdown does not
    /// refuse it. The run id is checked for the daemon's own spelling, as `runDiskUse` does.
    func runMemory(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunMemoryReply in
            let id = try Self.runID(runId)
            guard id.rawValue == RunIDPrefix.prefix + id.ulid.string else {
                throw AviaryError(.notFound, message: "The run does not exist.")
            }
            return try await services.memory.runMemory(id)
        }
    }

    /// A new seal over every run head and the installation head. Refused while the
    /// daemon stops.
    func resealLog(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ResealLogReply in
            if state.isStopping { throw AviaryError.daemonStopping }
            return try await services.logSeals.reseal()
        }
    }

    /// The public seal keys of the daemon's key store, read from the holder of the
    /// Keychain's keys and never from the database.
    func logKeys(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> LogKeysReply in
            try await services.logSeals.keys()
        }
    }

    /// How the log stands against the marks of the newest sealed heads. Read only.
    func logMarks(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> LogMarksReply in
            try await services.logSeals.marks()
        }
    }

    /// A person accepts an older log after a restore. The service checks the
    /// administrator's authorisation before anything else. Refused while the daemon stops.
    func acceptRestore(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> LogMarksReply in
            let checked = try Self.goldenRequest(AcceptRestoreRequest.self, request)
            if state.isStopping { throw AviaryError.daemonStopping }
            return try await services.logSeals.acceptRestore(checked)
        }
    }

    /// The SSH key of the runs. Only Aviary's own programs reach this call; a run does not.
    func sshKey(
        request: Data, passphrase: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> SSHKeyState in
            let checked = try Self.goldenRequest(SSHKeyRequest.self, request)
            if checked.action != .state, state.isStopping { throw AviaryError.daemonStopping }
            return try await services.sshKey.answer(checked, passphrase: passphrase)
        }
    }

    /// The lock before the actions that need a password. Only Aviary's own programs reach this
    /// call; a run does not.
    func actionLock(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ActionLockState in
            let checked = try Self.goldenRequest(ActionLockRequest.self, request)
            if checked.action != .state, state.isStopping { throw AviaryError.daemonStopping }
            return try await services.actionLock.answer(checked)
        }
    }

    /// Every policy or preference key with its folded value. Needs no run; read only.
    func configKeys(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ConfigKeysReply in
            let loader = services.config.loader
            let snapshot = loader.load()
            var reply = ConfigKeyRows.make(
                snapshot: snapshot, resolver: RunConfigResolver(loader: loader))
            // What the New Run sheet needs to offer only what a run takes.
            reply.disabledAgents = Self.disabledAgents(snapshot: snapshot, loader: loader)
            let policy = snapshot.policyInForce
            reply.allowedModels = PolicyDocument.allowedList(
                at: PolicyDocument.modelPath, under: policy)
            reply.allowedEfforts = PolicyDocument.allowedList(
                at: PolicyDocument.effortPath, under: policy)
            return reply
        }
    }

    /// The agents `agents.<id>.enabled: false` stops, from the Global file and the policy.
    static func disabledAgents(snapshot: ConfigSnapshot, loader: ConfigLoader) -> [String] {
        guard
            let tree = try? RunConfigResolver(loader: loader)
                .resolve(snapshot, projectFolder: nil, starting: false).config.tree
        else { return [] }
        return (tree["agents"]?.entries ?? [])
            .filter { $0.value["enabled"]?.bool == false }.map(\.key).sorted()
    }

    /// ADR 0015: the app hands over a server's document; only the store judges it.
    func takeServerPolicy(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ServerPolicyReply in
            if state.isStopping { throw AviaryError.daemonStopping }
            let checked = try Self.goldenRequest(TakeServerPolicyRequest.self, request)
            try Self.check(text: checked.server, limit: Limit.pathBytes, what: "The address")
            let store = try Self.serverPolicyStore(services)
            // A document is taken only of the server in force.
            try Self.checkInForce(checked.server, services)
            var verdict: ServerPolicyVerdict?
            do throws(AviaryError) {
                verdict = try store.take(
                    address: checked.server, bytes: checked.document,
                    fetchedAt: checked.fetchedAt)
            } catch  where error.code == .internal {
                verdict = nil
            }
            await services.recordPolicy()
            var answer = Self.reply(store.status(), services)
            switch verdict {
            case .noPolicy: answer.outcome = .noPolicy
            case .taken: answer.outcome = .taken
            case .unchanged: answer.outcome = .unchanged
            case .refused: answer.outcome = .refused
            case nil: answer.kept = false
            }
            return answer
        }
    }

    /// ADR 0015: the fetch failed; somebody is signed in to the server in force.
    func reportFetchFailure(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ServerPolicyReply in
            if state.isStopping { throw AviaryError.daemonStopping }
            let checked = try Self.goldenRequest(ReportFetchFailureRequest.self, request)
            try Self.check(text: checked.server, limit: Limit.pathBytes, what: "The address")
            let store = try Self.serverPolicyStore(services)
            try Self.checkInForce(checked.server, services)
            var kept = true
            do throws(AviaryError) {
                try store.reportFailure(
                    address: checked.server, reason: checked.reason, at: checked.at)
            } catch  where error.code == .internal {
                kept = false
            }
            await services.recordPolicy()
            var answer = Self.reply(store.status(), services)
            answer.kept = kept
            return answer
        }
    }

    private static func checkInForce(_ server: String, _ services: ServeServices)
        throws(AviaryError)
    {
        let setting = services.config.loader.load().server
        guard let address = setting.address, ServerPolicyJudge.address(server) == address else {
            throw AviaryError(
                .invalidState,
                message: setting.problem.map { "The administrator's file cannot be used: \($0)." }
                    ?? "That is not the server in force.")
        }
    }

    /// ADR 0015: the sign-out.
    func forgetServerPolicy(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ServerPolicyReply in
            if state.isStopping { throw AviaryError.daemonStopping }
            let store = try Self.serverPolicyStore(services)
            var kept = true
            do throws(AviaryError) {
                try store.forget()
            } catch  where error.code == .internal {
                kept = false
            }
            await services.recordPolicy()
            var answer = Self.reply(store.status(), services)
            answer.kept = kept
            return answer
        }
    }

    /// ADR 0015: what is in force. Read only.
    func serverPolicy(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ServerPolicyReply in
            let store = try Self.serverPolicyStore(services)
            // The load follows the server in force before the state is read.
            _ = services.config.loader.load()
            return Self.reply(store.status(), services)
        }
    }

    private static func serverPolicyStore(_ services: ServeServices)
        throws(AviaryError) -> ServerPolicyStore
    {
        guard let store = services.serverPolicy else {
            throw AviaryError(.invalidState, message: "A server's policy is not available here.")
        }
        return store
    }

    /// The store's state, and what a new run meets now.
    private static func reply(_ status: ServerPolicyStatus, _ services: ServeServices)
        -> ServerPolicyReply
    {
        var reply = ServerPolicyReply(
            server: status.address, id: status.id, version: status.version,
            fetchedAt: status.fetchedAt, lastRefusal: status.lastRefusal,
            unreadable: status.unreadable, offersNone: status.offersNone)
        let snapshot = services.config.loader.load()
        reply.address = snapshot.server.address
        reply.addressSource = snapshot.server.source.rawValue
        reply.clientId = snapshot.server.clientId
        reply.signInRequired = snapshot.server.signInRequired
        reply.needsSignOut = status.needsSignOut
        reply.lastFailure = status.lastFailure
        reply.notices = (snapshot.server.notices + snapshot.policy.notices).map {
            "\($0.filePath): \($0.problem)"
        }
        switch snapshot.policy {
        case .none:
            break
        case .refused(_, let message, _):
            reply.refusal = message
        case .invalid(let path, _, _):
            reply.refusal = "The policy file \(path) is not valid, so no run can start."
        case .active(let active):
            let parts =
                active.documents.isEmpty
                ? [
                    PolicyPart(
                        source: active.source, id: active.document.id,
                        version: active.document.version, sha384: active.sha384,
                        fetchedAt: active.fetchedAt)
                ] : active.documents
            reply.documents = parts.map {
                PolicyDocumentEntry(
                    source: $0.source.rawValue, id: $0.id, version: $0.version,
                    sha384: $0.sha384, fetchedAt: $0.fetchedAt)
            }
            reply.rules = active.document.ruleLines
        }
        // What is wrong with the policy itself is said first.
        if let refusal = snapshot.startRefusal, !snapshot.policy.stopsRuns {
            reply.refusal = refusal.message
        }
        return reply
    }

    /// The inputs of the log verifier for one run. Read only.
    func exportRun(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> ExportRunReply in
            let checked = try Self.goldenRequest(ExportRunRequest.self, request)
            if let id = checked.runId { _ = try Self.runID(id) }
            return try await services.logSeals.exportRun(checked)
        }
    }

    /// The installation log entry of an export. Refused while the daemon stops.
    func noteExport(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> NoteExportReply in
            let checked = try Self.goldenRequest(NoteExportRequest.self, request)
            _ = try Self.runID(checked.runId)
            guard checked.fileSha384.utf8.count == 103, checked.fileSha384.hasPrefix("sha384:")
            else { throw AviaryError(.invalidState, message: "The request is not valid.") }
            if state.isStopping { throw AviaryError.daemonStopping }
            return try await services.logSeals.noteExport(checked)
        }
    }

    /// The run's choice of MCP servers to switch off. A save is refused while the daemon
    /// stops, and for a run that has ended.
    func runTools(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> RunToolsReply in
            let checked = try Self.goldenRequest(RunToolsRequest.self, request)
            try checked.validate()
            if checked.disabledMcp != nil, state.isStopping { throw AviaryError.daemonStopping }
            return try await services.runTools.apply(checked)
        }
    }

    func fileVersionDiff(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> FileDiffReply in
            let checked = try ChangeRequests.fileVersionDiff(request)
            return try await Self.holder(checked.runId, services).changes.fileVersionDiff(checked)
        }
    }

    func resumeApply(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> ApplyResult in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            let checked = try ChangeRequests.resume(request)
            return try await Self.holder(checked.runId, services).changes.resumeApply(checked)
        }
    }

    // MARK: Events. Protocol 3.

    // Checks: `EventRequests`. The service answers for a run that has no row.
    func events(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> EventsPage in
            let checked = try EventRequests.events(request)
            return try await Self.holder(checked.run.rawValue, services).events.events(
                checked.request, run: checked.run)
        }
    }

    // Checks: `EventRequests`. Protocol 4.
    func eventBlob(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> EventBlobReply in
            let checked = try EventRequests.eventBlob(request)
            return try await Self.holder(checked.run.rawValue, services).events.eventBlob(
                checked.request, run: checked.run)
        }
    }

    // Checks: `EventRequests.allEvents`, then the cursor in the store. Read only. Protocol 25.
    func allEvents(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> AllEventsPage in
            let checked = try EventRequests.allEvents(request)
            return try await services.events.allEvents(checked)
        }
    }

    // Checks: `EventRequests.networkHosts`, then the cursor in the store. Read only.
    // Protocol 30.
    func networkHosts(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> NetworkHostsPage in
            let checked = try EventRequests.networkHosts(request)
            return try await services.events.networkHosts(checked)
        }
    }

    func networkCoverage(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> NetworkCoverage in
            let id = try Self.runID(runId)
            return try await Self.holder(runId, services).events.networkCoverage(run: id)
        }
    }

    /// The services of the run: those of its cluster, or the ones of this Mac. Only the calls that
    /// ask here reach a run on a cluster; to every other call such a run does not exist.
    static func holder(_ run: String, _ services: ServeServices) async -> ServeServices {
        guard let cluster = services.cluster, let id = RunID(rawValue: run), await cluster.holds(id)
        else { return services }
        return cluster.services(services)
    }

    /// One page of all runs, the newest first, and which of them are on a cluster.
    private static func page(_ request: RunListRequest, _ services: ServeServices)
        async throws(AviaryError) -> (runs: [Run], there: Set<RunID>)
    {
        guard let cluster = services.cluster else {
            return (try await services.reader.list(request), [])
        }
        // Each page is cut out of the two lists together, so both are read from their start.
        var all = request
        all.offset = 0
        all.limit = request.offset + request.limit
        let there = try await cluster.list(all)
        guard !there.isEmpty else { return (try await services.reader.list(request), []) }
        let both = (try await services.reader.list(all) + there)
            .sorted { $0.id.rawValue > $1.id.rawValue }
        return (Array(both.dropFirst(request.offset).prefix(request.limit)), Set(there.map(\.id)))
    }

    // MARK: Clusters. Protocol 70.

    func places(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> PlacesReply in
            guard request.count <= Limit.requestBytes else { throw Self.tooLarge("The request") }
            let parsed = try XPCEnvelope.decode(PlacesRequest.self, from: request)
            guard let cluster = services.cluster else { return PlacesReply(places: []) }
            if let add = parsed.add {
                try Self.check(text: add.name, limit: Limit.nameBytes, what: "The name")
                guard add.path.hasPrefix("/"), add.path.utf8.count < Int(PATH_MAX) else {
                    throw AviaryError(
                        .invalidState, message: "Name the place file by its full path.")
                }
            }
            return try await cluster.places(parsed)
        }
    }

    func runFolder(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        let state = state
        respond(reply) { () async throws(AviaryError) -> RunFolderReply in
            guard !state.isStopping else { throw AviaryError.daemonStopping }
            guard request.count <= Limit.requestBytes else { throw Self.tooLarge("The request") }
            let parsed = try XPCEnvelope.decode(RunFolderRequest.self, from: request)
            let id = try Self.runID(parsed.runId)
            guard let cluster = services.cluster, await cluster.holds(id) else {
                throw Self.notFound(id.rawValue)
            }
            return try await cluster.folder(parsed, run: id)
        }
    }

    /// Closes the daemon's end of the terminal socket. A closed or null handle is left alone.
    static func closeDaemonCopy(of terminal: FileHandle?) {
        guard let terminal, terminal !== FileHandle.nullDevice else { return }
        try? terminal.close()
    }

    static func summary(of id: RunID, _ services: ServeServices) async throws(AviaryError)
        -> RunSummary
    {
        // Asked before the record is read: a run that is ending stays so until its record is
        // final, so a record still Running or Paused read after it is one that is ending.
        let ending = await services.ending(id)
        guard let run = try await services.reader.get(id) else {
            throw notFound(id.rawValue)
        }
        var summary = summary(run, services)
        summary.place = await services.cluster?.state(id)
        summary.networkMode = await services.allow.networkMode(run: run)
        summary.notes = await services.notes(id)
        summary.sift = await services.sift(run)
        if run.state == .running || run.state == .paused { summary.ending = ending }
        if run.state == .paused {
            summary.standby = await services.runs.isStandby(id)
            summary.pauseReason = await services.runs.pauseReason(id)
        }
        summary.resumeRefusal = await services.runs.resumeRefusals([run])[id]
        if run.state == .running {
            let live = await services.runs.livePermissionMode(id)
            summary.permissionMode = live.reported
            summary.permissionModeAsked = live.asked
        }
        return summary
    }

    static func summary(_ run: Run, _ services: ServeServices) -> RunSummary {
        RunSummary(
            id: run.id.rawValue, projectId: run.projectId, agentId: run.agentId, state: run.state,
            exitCode: run.exitCode, startedAt: run.startedAt, endedAt: run.endedAt, cwd: run.cwd,
            profile: run.profile, outputFolder: services.outputFolder(run.id),
            title: run.title, pinned: run.pinned, diskBytes: run.diskBytes,
            diskApparentBytes: run.diskApparentBytes, diskMeasuredAt: run.diskMeasuredAt,
            cleanedAt: run.cleanedAt, resumeOf: run.resumeOf,
            startPermissionMode: startPermissionMode(of: run), chainHead: run.chainHead,
            keepRunning: run.keepRunning,
            restartRule: run.restartRule.flatMap(RestartRule.init(rawValue:)),
            interaction: HeadlessRun.interaction(run), life: HeadlessRun.life(run),
            endReason: HeadlessResult.storedReason(run))
    }

    /// The permission mode the agent was started with: `run.agent.skipPermissions`
    /// of the configuration frozen at launch, which the run's row holds and which decided the
    /// launch arguments. Nil when the row holds no such key or a value that is not a Boolean.
    /// An agent whose definition has no `skipPermissionsArgs` still reads as
    /// skip when the key is true; the panel's shift+tab note covers the difference.
    static func startPermissionMode(of run: Run) -> AgentPermissionMode? {
        guard case .object(let root)? = run.effectiveConfig,
            case .object(let runBlock)? = root["run"],
            case .object(let agent)? = runBlock["agent"],
            case .bool(let skip)? = agent["skipPermissions"]
        else { return nil }
        return skip ? .skip : .ask
    }

    /// `security.terminalFilter` of the run's frozen configuration, which the run's row holds.
    /// The filter stays on when the row or the key cannot be read: that is the safe side.
    static func terminalFilter(of id: RunID, _ services: ServeServices) async -> Bool {
        guard let run = try? await services.reader.get(id),
            case .object(let root)? = run.effectiveConfig,
            case .object(let security)? = root["security"],
            case .bool(let value)? = security["terminalFilter"]
        else { return true }
        return value
    }

    /// The one check at the top of each method of a feature. A feature the policy
    /// turns off refuses the call, naming the policy, before anything of it starts. A call that
    /// names a run meets the policy the run started with, else the policy read now.
    // Clean-up calls: removing container images, removing browser sign-ins,
    // releasing a browser lock, listing, cancelling and deleting custom images stay open, so a
    // person can still clear what a feature left after the policy turned it off.
    static func checkFeature(_ feature: PolicyFeature, run: RunID?, _ services: ServeServices)
        async throws(AviaryError)
    {
        try await services.featureSwitches(run).check(feature)
    }

    static func runID(_ text: String) throws(AviaryError) -> RunID {
        guard text.utf8.count <= Limit.nameBytes, let id = RunID(rawValue: text) else {
            throw AviaryError(.notFound, message: "The run does not exist.")
        }
        return id
    }

    static func notFound(_ id: String) -> AviaryError {
        AviaryError(.notFound, message: "The run \(id) does not exist.")
    }

    static func tooLarge(_ what: String) -> AviaryError {
        AviaryError(.invalidState, message: "\(what) is too large.")
    }

    static func check(text: String, limit: Int, what: String) throws(AviaryError) {
        guard text.utf8.count <= limit else { throw tooLarge(what) }
    }

    /// Reads and checks a `startRun` request. Every field is bounded: the terminal size
    /// becomes 16-bit numbers on the wire, and the rest reaches the guest.
    static func parse(startRequest data: Data) throws(AviaryError) -> StartRunRequest {
        guard data.count <= Limit.requestBytes else { throw tooLarge("The request") }
        let request = try XPCEnvelope.decode(StartRunRequest.self, from: data)
        func refuse(_ what: String) -> AviaryError {
            AviaryError(.invalidState, message: "The request is not valid: \(what).")
        }
        guard !request.agentId.isEmpty, request.agentId.utf8.count <= Limit.nameBytes else {
            throw refuse("the agent id")
        }
        for (name, path) in [
            ("the project root", request.projectRoot),
            ("the working folder", request.workingFolder),
        ] {
            guard path.hasPrefix("/"), path.utf8.count <= Limit.pathBytes, !path.contains("\0")
            else { throw refuse(name) }
        }
        guard (1...Limit.terminalSide).contains(request.columns),
            (1...Limit.terminalSide).contains(request.rows)
        else { throw refuse("the terminal size") }
        guard request.term.utf8.count <= Limit.nameBytes,
            !request.term.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { throw refuse("the terminal type") }
        guard request.environment.count <= Limit.environmentEntries else {
            throw refuse("too many environment variables")
        }
        var environmentBytes = 0
        for (key, value) in request.environment {
            guard !key.isEmpty, !key.contains("="), !key.contains("\0"), !value.contains("\0")
            else { throw refuse("an environment variable") }
            environmentBytes += key.utf8.count + value.utf8.count
        }
        guard environmentBytes <= Limit.environmentBytes else {
            throw refuse("the environment is too large")
        }
        guard request.arguments.count <= GuestLimits.clientArguments else {
            throw refuse("too many agent arguments (the most is \(GuestLimits.clientArguments))")
        }
        // The guest refuses a longer argument or one with a control character, but only
        // after the VM has booted. Refused here instead.
        for argument in request.arguments where !GuestLimits.acceptsArgument(argument) {
            throw refuse(
                "an agent argument is over \(GuestLimits.argumentBytes) bytes or holds a "
                    + "control character")
        }
        // The prompt becomes one agent argument, or, when longer than one argument,
        // a file and a short argument. Its length is bounded by `RunPrompt`;
        // the guest's rule on control characters holds for both.
        if let prompt = request.prompt, !PromptSplit.acceptsCharacters(prompt.text) {
            throw refuse("the prompt holds a control character")
        }
        if let allow = request.allow, allow.count > Limit.allowRules {
            throw refuse("too many allow rules")
        }
        if let cpus = request.cpus, !(1...Limit.cpus).contains(cpus) {
            throw refuse("the number of CPUs")
        }
        if let memory = request.memory, memory.utf8.count > 32 { throw refuse("the memory") }
        for text in [request.profile, request.vmProfile] {
            if let text, text.utf8.count > Limit.nameBytes { throw refuse("a profile name") }
        }
        // The run-level folders, model and effort. Their form is checked here;
        // the schema and the meaning checks of the resolver check the rest.
        if let volumes = request.volumes {
            guard volumes.count <= ProjectSettingLimits.maxVolumes else {
                throw refuse(
                    "too many further folders (the most is \(ProjectSettingLimits.maxVolumes))")
            }
            guard volumes.allSatisfy(ProjectSettingLimits.isVolumeForm) else {
                throw refuse("a further folder is not an absolute path of the Mac")
            }
        }
        // The same form rule as a saved model or effort, so a bad
        // value refuses the start instead of falling back in silence. The message names the
        // field, never the value.
        for (name, text) in [("the model", request.model), ("the effort level", request.effort)] {
            if let text,
                text.utf8.count > ProjectSettingLimits.maxAgentValueBytes
                    || !AgentModelValue.isValid(text)
            {
                throw refuse(name)
            }
        }
        // The run-level ports, firewall and bypass lists, with
        // the same per-key checks as a saved setting. An empty list is valid (an empty
        // `blockCountries` lifts the default KP). The message names the entry.
        let lists: [(String, RunSettingKey, [String]?)] = [
            ("ports", .ports, request.ports), ("deny", .networkDeny, request.deny),
            ("blockAddresses", .networkBlockAddresses, request.blockAddresses),
            ("blockCountries", .networkBlockCountries, request.blockCountries),
            ("bypass", .networkTLSPassthrough, request.bypass),
        ]
        for (field, key, values) in lists {
            guard let values else { continue }
            if let problem = ProjectSettingInput.listProblem(
                key: key, values: values, quoting: true)
            {
                throw AviaryError(
                    .invalidState,
                    message: "The request is not valid: \(field) (\(key.rawValue)): \(problem)")
            }
        }
        // A chosen image is refused here, whoever asks.
        if request.imageVersion != nil {
            throw AviaryError(
                .invalidState, message: "A chosen image version: not in this version of Aviary.")
        }
        return request
    }
}

/// What a start knows about its client: the run id as soon as progress names it, and whether the
/// client has gone.
final class StartWatch: Sendable {
    private let state = Mutex<(runId: String?, gone: Bool)>((nil, false))

    func note(_ runId: String?) {
        guard let runId else { return }
        state.withLock { $0.runId = $0.runId ?? runId }
    }

    var isGone: Bool { state.withLock { $0.gone } }

    /// The client went. Returns the run to stop now, if its id is known.
    func markGone() -> String? {
        state.withLock {
            $0.gone = true
            return $0.runId
        }
    }

    /// The start returned `runId`. True when the client went before and the run must be stopped
    /// by the caller (an early stop may not have found the run yet).
    func finish(_ runId: String) -> Bool {
        state.withLock {
            $0.runId = runId
            return $0.gone
        }
    }
}

/// The client's progress sink, callable from any task.
final class ProgressRelay: @unchecked Sendable {
    private let sink: any RunProgressSink

    init(_ sink: any RunProgressSink) { self.sink = sink }

    func send(_ progress: RunProgress) {
        // A line that cannot be encoded is dropped: progress is advice, not a result.
        guard let data = try? XPCEnvelope.encode(progress) else { return }
        sink.runProgress(data)
    }
}
