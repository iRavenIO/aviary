import AviaryConfig
import AviaryKit
import AviaryRuns
import Foundation

/// The daemon's XPC API (spec 14.1): `AviaryDaemonProtocol` over the run coordinator and the
/// configuration services. One object serves one connection; all share the same services.
///
/// Every argument comes from a client the daemon does not trust. Each one is bounded and
/// checked before use, and every failure goes back as an `AviaryError` in the reply. Nothing
/// here traps on client input.
final class DaemonAPI: NSObject, AviaryDaemonProtocol, @unchecked Sendable {
    /// Spec is silent: the limits. They are far above any real request.
    enum Limit {
        static let requestBytes = 1 << 20
        static let textBytes = 4 << 20
        static let pathBytes = 4096
        static let nameBytes = 128
        static let environmentEntries = 1024
        static let environmentBytes = 64 << 10
        static let arguments = 4096
        static let allowRules = 4096
        static let terminalSide = 10_000
        static let cpus = 256
        static let page = 500
    }

    private let services: ServeServices
    private let state: ServeState

    init(services: ServeServices, state: ServeState) {
        self.services = services
        self.state = state
    }

    // MARK: Session

    func hello(clientVersion: Int, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        // The client compares the versions (`ProtocolVersion.check`), so every client gets the
        // daemon's own and can show the mismatch message.
        respond(reply) {
            DaemonInfo(
                protocolVersion: ProtocolVersion.current, daemonVersion: DaemonVersion.app)
        }
    }

    // MARK: Configuration

    func effectiveConfig(
        projectId: String, agentId: String, overrides: Data,
        reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let services = services
        Task {
            do throws(AviaryError) {
                try Self.check(text: projectId, limit: Limit.nameBytes, what: "The project id")
                try Self.check(text: agentId, limit: Limit.nameBytes, what: "The agent id")
                guard overrides.count <= Limit.requestBytes else {
                    throw Self.tooLarge("The overrides")
                }
                // Spec is silent on the shape of `overrides`. M2a has no caller that passes
                // any, so only none (empty data or an empty object) is accepted.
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
            return try await services.config.save(path: path, text: text, baseHash: baseHash)
        }
    }

    // MARK: Runs

    func startRun(
        request: Data, progress: RunProgressSink,
        reply: @escaping @Sendable (Data?, FileHandle?, Data?) -> Void
    ) {
        let services = services
        let state = state
        let sink = ProgressRelay(progress)
        Task {
            let launch: RunLaunch
            let payload: Data
            do throws(AviaryError) {
                // Counted, so a stop that begins now waits for this start (M3).
                guard state.beginStart() else {
                    throw AviaryError.daemonStopping
                }
                defer { state.endStart() }
                let parsed = try Self.parse(startRequest: request)
                launch = try await services.runs.start(parsed, progress: { sink.send($0) })
                let filter = await Self.terminalFilter(of: launch.runId, services)
                do throws(AviaryError) {
                    payload = try XPCEnvelope.encode(
                        StartRunReply(
                            runId: launch.runId.rawValue, banner: launch.banner,
                            warnings: launch.warnings, terminalFilter: filter))
                } catch {
                    Self.closeDaemonCopy(of: launch.terminal)
                    throw error
                }
            } catch {
                let failed = XPCEnvelope.reply(Result<StartRunReply, AviaryError>.failure(error))
                reply(nil, nil, failed.error)
                return
            }
            reply(payload, launch.terminal, nil)
            // The reply is encoded by now and the system holds its own copy of the descriptor.
            // The daemon's copy must go, or the relay never sees the client close (R5).
            Self.closeDaemonCopy(of: launch.terminal)
        }
    }

    func attachRun(runId: String, reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        let services = services
        let state = state
        Task {
            let terminal: FileHandle
            do throws(AviaryError) {
                guard !state.isStopping else { throw AviaryError.daemonStopping }
                let id = try Self.runID(runId)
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
            // the relay sees the client close (R5).
            Self.closeDaemonCopy(of: terminal)
        }
    }

    func stopRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunSummary in
            let id = try Self.runID(runId)
            try await services.runs.stop(id)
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
            return try await services.reader.list(request).map { Self.summary($0, services) }
        }
    }

    func getRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> RunSummary in
            try await Self.summary(of: try Self.runID(runId), services)
        }
    }

    func listImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let services = services
        respond(reply) { () async throws(AviaryError) -> [ImageSummary] in
            try await services.listImages()
        }
    }

    // MARK: Helpers

    /// Runs `work` in a task and sends its result, or its error, as the reply.
    private func respond<T: Encodable & Sendable>(
        _ reply: @escaping @Sendable (Data?, Data?) -> Void,
        _ work: @escaping @Sendable () async throws(AviaryError) -> T
    ) {
        Task {
            let result: Result<T, AviaryError>
            do throws(AviaryError) {
                result = .success(try await work())
            } catch {
                result = .failure(error)
            }
            let made = XPCEnvelope.reply(result)
            reply(made.payload, made.error)
        }
    }

    /// Closes the daemon's end of the terminal socket. A closed or null handle is left alone.
    static func closeDaemonCopy(of terminal: FileHandle) {
        guard terminal !== FileHandle.nullDevice else { return }
        try? terminal.close()
    }

    static func summary(of id: RunID, _ services: ServeServices) async throws(AviaryError)
        -> RunSummary
    {
        guard let run = try await services.reader.get(id) else {
            throw notFound(id.rawValue)
        }
        return summary(run, services)
    }

    static func summary(_ run: Run, _ services: ServeServices) -> RunSummary {
        RunSummary(
            id: run.id.rawValue, projectId: run.projectId, agentId: run.agentId, state: run.state,
            exitCode: run.exitCode, startedAt: run.startedAt, endedAt: run.endedAt, cwd: run.cwd,
            profile: run.profile, outputFolder: services.outputFolder(run.id))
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

    static func runID(_ text: String) throws(AviaryError) -> RunID {
        guard text.utf8.count <= Limit.nameBytes, let id = RunID(rawValue: text) else {
            throw notFound(String(text.prefix(40)))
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
        guard request.arguments.count <= Limit.arguments,
            !request.arguments.contains(where: { $0.contains("\0") })
        else { throw refuse("the arguments") }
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
        // R2: a chosen image is not in M2a, whoever asks.
        if request.imageVersion != nil {
            throw AviaryError(
                .invalidState, message: "A chosen image version: not in this version of Aviary.")
        }
        return request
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
