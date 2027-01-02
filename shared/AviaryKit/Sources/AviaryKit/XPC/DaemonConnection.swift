import Foundation

/// A started run: the reply and the terminal end of the socket pair.
public struct StartedRun: Sendable {
    public let reply: StartRunReply
    public let terminal: FileHandle?
}

/// The async client both the CLI and the app use.
///
/// Concurrency choice: `NSXPCConnection` is not `Sendable`, so it lives inside this one class,
/// which is `@unchecked Sendable`. Its mutable state (`pending`, `closedError`, `sinks`) is
/// guarded by one `NSLock`. Each call is a `PendingCall` that resumes its continuation exactly
/// once, whichever of the reply, the proxy error handler, the interruption handler or the
/// invalidation handler comes first. A call in flight when the connection dies therefore throws
/// and never hangs.
public final class DaemonConnection: @unchecked Sendable {
    private let connection: NSXPCConnection
    private let lock = NSLock()
    private var pending: [UUID: @Sendable (AviaryError) -> Void] = [:]
    private var closedError: AviaryError?
    private var sinks: [ProgressSink] = []

    /// Connects to a Mach service by name.
    public init(machServiceName: String, policy: PeerPolicy) {
        connection = NSXPCConnection(machServiceName: machServiceName)
        configure(policy)
    }

    /// Connects through an endpoint (anonymous listeners, tests).
    public init(endpoint: NSXPCListenerEndpoint, policy: PeerPolicy) {
        connection = NSXPCConnection(listenerEndpoint: endpoint)
        configure(policy)
    }

    private func configure(_ policy: PeerPolicy) {
        connection.remoteObjectInterface = XPCInterface.daemon()
        policy.apply(to: connection)
        connection.interruptionHandler = { [weak self] in
            self?.failAll(
                AviaryError(
                    .internal,
                    message: "The Aviary daemon stopped while it was handling the request."))
        }
        connection.invalidationHandler = { [weak self] in
            self?.markClosed(
                AviaryError(
                    .internal,
                    message:
                        "The connection to the Aviary daemon is closed. The daemon is not running, or it refused this client."
                ))
        }
        connection.resume()
    }

    /// Closes the connection. Calls in flight throw.
    public func close() {
        markClosed(
            AviaryError(
                .internal,
                message: "The connection to the Aviary daemon was closed by the client."))
        connection.invalidate()
    }

    // MARK: Calls

    public func hello() async throws -> DaemonInfo {
        let info: DaemonInfo = try await call { proxy, call in
            proxy.hello(clientVersion: ProtocolVersion.current) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
        try ProtocolVersion.check(client: ProtocolVersion.current, daemon: info.protocolVersion)
        return info
    }

    public func startRun(
        _ request: StartRunRequest,
        progress: @escaping @Sendable (RunProgress) -> Void = { _ in }
    ) async throws -> StartedRun {
        let data = try XPCEnvelope.encode(request)
        let sink = ProgressSink(progress)
        lock.withLock { sinks.append(sink) }
        return try await call { proxy, call in
            proxy.startRun(request: data, progress: sink) { payload, terminal, error in
                do {
                    let reply = try XPCEnvelope.decodeReply(
                        StartRunReply.self, payload: payload, error: error)
                    call.succeed(StartedRun(reply: reply, terminal: terminal))
                } catch {
                    call.fail(error)
                }
            }
        }
    }

    /// One more terminal on a Running run: the client's end of its socket pair.
    public func attachRun(_ runId: String) async throws -> FileHandle {
        try await call { proxy, call in
            proxy.attachRun(runId: runId) { terminal, error in
                if let error {
                    do {
                        throw try XPCEnvelope.decode(AviaryError.self, from: error)
                    } catch {
                        call.fail(error)
                    }
                    return
                }
                guard let terminal else {
                    call.fail(AviaryError(.internal, message: "The daemon sent no terminal."))
                    return
                }
                call.succeed(terminal)
            }
        }
    }

    /// One shell terminal in the VM of a Running run: the client's end of its
    /// socket, carrying `TerminalFrame`s. Rows and columns outside `ShellLimits.dimension` are
    /// refused here, before any call.
    public func openShell(_ runId: String, rows: Int, columns: Int) async throws -> FileHandle {
        guard ShellLimits.dimension.contains(rows), ShellLimits.dimension.contains(columns) else {
            throw AviaryError(.invalidState, message: ShellLimits.sizeMessage)
        }
        return try await call { proxy, call in
            proxy.openShell(runId: runId, rows: rows, columns: columns) { shell, error in
                if let error {
                    do {
                        throw try XPCEnvelope.decode(AviaryError.self, from: error)
                    } catch {
                        call.fail(error)
                    }
                    return
                }
                guard let shell else {
                    call.fail(AviaryError(.internal, message: "The daemon sent no shell."))
                    return
                }
                call.succeed(shell)
            }
        }
    }

    /// One connection to the SSH gate of a Running run: the client's
    /// end of a socket that carries SSH bytes, which the daemon relays to the guest.
    public func openSSH(_ runId: String) async throws -> FileHandle {
        try await call { proxy, call in
            proxy.openSSH(runId: runId) { connection, error in
                if let error {
                    do {
                        throw try XPCEnvelope.decode(AviaryError.self, from: error)
                    } catch {
                        call.fail(error)
                    }
                    return
                }
                guard let connection else {
                    call.fail(AviaryError(.internal, message: "The daemon sent no connection."))
                    return
                }
                call.succeed(connection)
            }
        }
    }

    /// One connection to the SSH gate of the user's Desktop run. The
    /// daemon starts the run when none is Running.
    public func openDesktopSSH() async throws -> FileHandle {
        try await call { proxy, call in
            proxy.openDesktopSSH { connection, error in
                if let error {
                    do {
                        throw try XPCEnvelope.decode(AviaryError.self, from: error)
                    } catch {
                        call.fail(error)
                    }
                    return
                }
                guard let connection else {
                    call.fail(AviaryError(.internal, message: "The daemon sent no connection."))
                    return
                }
                call.succeed(connection)
            }
        }
    }

    /// The path of the person's private SSH key. The daemon makes the
    /// pair first when it is missing.
    public func sshKeyPath() async throws -> String {
        let reply: SSHKeyPathReply = try await call { proxy, call in
            proxy.sshKeyPath { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
        return reply.path
    }

    /// The folders the Desktop run shares.
    public func desktopRoots() async throws -> DesktopRootsReply {
        try await call { proxy, call in
            proxy.desktopRoots { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Saves the person's list of folders for the Desktop run; an empty list returns to the
    /// default. The daemon refuses a folder the share rules refuse.
    public func setDesktopRoots(_ roots: [String]) async throws -> DesktopRootsReply {
        let data = try XPCEnvelope.encode(roots)
        return try await call { proxy, call in
            proxy.setDesktopRoots(roots: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Takes one folder out of the list Claude Desktop can always change.
    public func removeDesktopWritable(_ path: String) async throws -> DesktopRootsReply {
        try await call { proxy, call in
            proxy.removeDesktopWritable(path: path) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func stopRun(_ runId: String) async throws -> RunSummary {
        try await call { proxy, call in
            proxy.stopRun(runId: runId) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func resumeLog() async throws -> ResumeLogReply {
        try await call { proxy, call in
            proxy.resumeLog { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Puts a Running run on standby (`pauseRun`).
    public func pauseRun(_ runId: String) async throws -> RunSummary {
        try await call { proxy, call in
            proxy.pauseRun(runId: runId) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func setRunLabel(_ request: SetRunLabelRequest) async throws -> RunSummary {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.setRunLabel(data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func setKeepRunning(runId: String, on: Bool, rule: RestartRule? = nil)
        async throws -> RunSummary
    {
        let data = try XPCEnvelope.encode(
            SetKeepRunningRequest(runId: runId, on: on, rule: rule?.rawValue))
        return try await call { proxy, call in
            proxy.setKeepRunning(data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func listRuns(_ filter: RunListRequest = RunListRequest()) async throws -> [RunSummary] {
        let data = try XPCEnvelope.encode(filter)
        return try await call { proxy, call in
            proxy.listRuns(filter: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func getRun(_ runId: String) async throws -> RunSummary {
        try await call { proxy, call in
            proxy.getRun(runId: runId) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// How an ended run ended and its program's last message.
    public func runResult(_ runId: String) async throws -> RunResultReply {
        try await call { proxy, call in
            proxy.runResult(runId: runId) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func listImages() async throws -> [ImageSummary] {
        try await imageList().images
    }

    /// The lines of images and `images.autoRebuild` of the Global configuration.
    public func imageList() async throws -> ImageListReply {
        try await call { proxy, call in
            proxy.listImages { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Golden images

    public func listCustomImages(
        _ request: ListCustomImagesRequest
    ) async throws -> [CustomImageSummary] {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.listCustomImages(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func startImageSession(
        _ request: StartImageSessionRequest
    ) async throws -> ImageSessionStarted {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.startImageSession(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func imageSessionStatus(_ sessionId: BuildID) async throws -> ImageSessionStatusReply {
        try await call { proxy, call in
            proxy.imageSessionStatus(sessionId: sessionId.rawValue) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func openImageSessionShell(
        _ sessionId: BuildID, rows: Int, columns: Int
    ) async throws -> FileHandle {
        try CustomImageLimits.checkShellSize(rows: rows, columns: columns)
        return try await call { proxy, call in
            proxy.openImageSessionShell(sessionId: sessionId.rawValue, rows: rows, columns: columns)
            { shell, error in
                if let error {
                    do {
                        throw try XPCEnvelope.decode(AviaryError.self, from: error)
                    } catch {
                        call.fail(error)
                    }
                    return
                }
                guard let shell else {
                    call.fail(AviaryError(.internal, message: "The daemon sent no shell."))
                    return
                }
                call.succeed(shell)
            }
        }
    }

    public func createCustomImage(
        _ request: CreateCustomImageRequest
    ) async throws -> CreateCustomImageReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.createCustomImage(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func cancelImageSession(_ sessionId: BuildID) async throws {
        let _: CustomImageDone = try await call { proxy, call in
            proxy.cancelImageSession(sessionId: sessionId.rawValue) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func renameCustomImageTag(_ request: RenameCustomImageTagRequest) async throws {
        let data = try XPCEnvelope.encode(request)
        let _: CustomImageDone = try await call { proxy, call in
            proxy.renameCustomImageTag(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func deleteCustomImage(_ imageId: CustomImageID) async throws {
        let _: CustomImageDone = try await call { proxy, call in
            proxy.deleteCustomImage(imageId: imageId.rawValue) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func setCustomImageChoice(_ request: SetCustomImageChoiceRequest) async throws {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        let _: CustomImageDone = try await call { proxy, call in
            proxy.setCustomImageChoice(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: MCP servers

    public func mcpServers(_ request: McpServersRequest) async throws -> McpServersReply {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.mcpServers(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func setMcpServerWay(_ request: SetMcpServerWayRequest) async throws {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        let _: McpServerWayDone = try await call { proxy, call in
            proxy.setMcpServerWay(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Memory

    public func memoryOverview(_ request: MemoryOverviewRequest) async throws -> MemoryOverviewReply
    {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.memoryOverview(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func readMemoryFile(_ request: ReadMemoryFileRequest) async throws -> MemoryFileReply {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.readMemoryFile(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func memoryLinks(_ request: MemoryLinksRequest) async throws -> MemoryLinksReply {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.memoryLinks(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func setMemoryLink(_ request: SetMemoryLinkRequest) async throws -> MemoryLinkDone {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.setMemoryLink(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func memoryProposals(_ request: MemoryProposalsRequest) async throws
        -> MemoryProposalsReply
    {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.memoryProposals(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func decideMemoryProposal(_ request: DecideMemoryProposalRequest) async throws
        -> MemoryProposalDone
    {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.decideMemoryProposal(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Image builds

    public func imageStatus(_ request: ImageRequest) async throws -> ImageStatusReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.imageStatus(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func buildImage(_ request: ImageRequest) async throws -> BuildStartReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.buildImage(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func buildBase(_ request: BuildBaseRequest) async throws -> BuildStartReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.buildBase(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func cancelBuild(_ buildId: String) async throws -> BuildSummary {
        try await call { proxy, call in
            proxy.cancelBuild(buildId: buildId) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func listBuilds(_ filter: BuildListRequest = BuildListRequest()) async throws
        -> [BuildSummary]
    {
        let data = try XPCEnvelope.encode(filter)
        return try await call { proxy, call in
            proxy.listBuilds(filter: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func readBuildLog(_ buildId: String, offset: Int) async throws -> BuildLogChunk {
        try await call { proxy, call in
            proxy.readBuildLog(buildId: buildId, offset: offset) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Credentials

    /// Sets a slot. `secret` is the secret's bytes; it goes to the daemon as data and is not
    /// kept by this connection.
    public func setCredential(_ request: SetCredentialRequest, secret: Data) async throws
        -> CredentialSummary
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.setCredential(request: data, secret: secret) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func removeCredential(_ slot: String) async throws -> CredentialRemoved {
        try await call { proxy, call in
            proxy.removeCredential(slot: slot) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func listCredentials() async throws -> [CredentialSummary] {
        try await call { proxy, call in
            proxy.listCredentials { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Allow

    public func allowRule(_ request: AllowRuleRequest) async throws -> AllowRuleReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.allowRule(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Changes

    public func changeSets(runId: String) async throws -> [ChangeSetSummary] {
        try await call { proxy, call in
            proxy.changeSets(runId: runId) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.changeSet(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.apply(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.discard(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func undo(_ request: ApplyRef) async throws -> ApplyResult {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.undo(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.fileDiff(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func fileHistory(_ request: FileHistoryRequest) async throws -> FileHistoryReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.fileHistory(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func deleteRun(_ request: DeleteRunRequest) async throws -> DeleteRunReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.deleteRun(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The sign-in ways of an agent with their state. Protocol 21.
    public func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.signInWays(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The context entries of a Running run with the guest's listings. Protocol 22.
    public func contextFiles(_ request: ContextFilesRequest) async throws -> ContextFilesReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.contextFiles(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The start of one file of a context entry. Protocol 22.
    public func readContextFile(_ request: ContextFileRequest) async throws -> ContextFileReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.readContextFile(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Measures an ended run's real size. Protocol 10.
    public func runDiskUse(_ runId: String) async throws -> RunDiskUseReply {
        try await call { proxy, call in
            proxy.runDiskUse(runId: runId) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The memory files of a run's saved agent state. Protocol 47.
    public func runMemory(_ runId: String) async throws -> RunMemoryReply {
        try await call { proxy, call in
            proxy.runMemory(runId: runId) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// A new seal over every run head and the installation head. Protocol 50.
    public func resealLog() async throws -> ResealLogReply {
        try await call { proxy, call in
            proxy.resealLog { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The public seal keys of the daemon's key store. Protocol 50.
    public func logKeys() async throws -> LogKeysReply {
        try await call { proxy, call in
            proxy.logKeys { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// How the log stands against the marks of the newest sealed heads. Protocol 58.
    public func logMarks() async throws -> LogMarksReply {
        try await call { proxy, call in
            proxy.logMarks { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// A person accepted an older log after a restore. Protocol 58.
    public func acceptRestore(_ request: AcceptRestoreRequest) async throws -> LogMarksReply {
        let payload = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.acceptRestore(request: payload) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Reads, chooses or removes the SSH key of the runs. Protocol 68.
    public func sshKey(_ request: SSHKeyRequest, passphrase: Data) async throws -> SSHKeyState {
        let payload = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.sshKey(request: payload, passphrase: passphrase) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Lists the clusters the person added, after it added or removed one. Protocol 70.
    public func places(_ request: PlacesRequest = PlacesRequest()) async throws -> PlacesReply {
        let payload = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.places(request: payload) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Decides what waits in the live copy of a run, or undoes it. Protocol 70.
    public func runFolder(_ request: RunFolderRequest) async throws -> RunFolderReply {
        let payload = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.runFolder(request: payload) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Reads, opens or closes the lock, or sets its minutes. Protocol 66.
    public func actionLock(_ request: ActionLockRequest) async throws -> ActionLockState {
        let payload = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.actionLock(request: payload) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Every policy or preference key with its folded value and source. Protocol 52.
    public func configKeys() async throws -> ConfigKeysReply {
        try await call { proxy, call in
            proxy.configKeys { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// ADR 0015: hands a server's document to the daemon. Protocol 63.
    public func takeServerPolicy(_ request: TakeServerPolicyRequest) async throws
        -> ServerPolicyReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.takeServerPolicy(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// ADR 0015: tells the daemon that a fetch failed. Protocol 64.
    public func reportFetchFailure(_ request: ReportFetchFailureRequest) async throws
        -> ServerPolicyReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.reportFetchFailure(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// ADR 0015: the sign-out. Protocol 63.
    public func forgetServerPolicy() async throws -> ServerPolicyReply {
        try await call { proxy, call in
            proxy.forgetServerPolicy { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// ADR 0015: the server's policy in force. Protocol 63.
    public func serverPolicy() async throws -> ServerPolicyReply {
        try await call { proxy, call in
            proxy.serverPolicy { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// `readConfigFile`. The reply's type is the caller's.
    public func readConfigFile<Reply: Decodable & Sendable>(path: String) async throws -> Reply {
        try await call { proxy, call in
            proxy.readConfigFile(path: path) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// `saveConfigFile`. The daemon refuses a stale `baseHash` and what a policy forbids.
    public func saveConfigFile<Reply: Decodable & Sendable>(
        path: String, text: String, baseHash: String
    ) async throws -> Reply {
        try await call { proxy, call in
            proxy.saveConfigFile(path: path, text: text, baseHash: baseHash) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The inputs of the log verifier for one run, or the run ids when `runId` is nil.
    /// Protocol 51.
    public func exportRun(_ request: ExportRunRequest) async throws -> ExportRunReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.exportRun(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Notes an export in the installation log. Protocol 51.
    public func noteExport(_ request: NoteExportRequest) async throws -> NoteExportReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.noteExport(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The run's choice of MCP servers to switch off. Protocol 48.
    public func runTools(_ request: RunToolsRequest) async throws -> RunToolsReply {
        try request.validate()
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.runTools(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func fileVersionDiff(_ request: FileVersionDiffRequest) async throws -> FileDiffReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.fileVersionDiff(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.resumeApply(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Session settings

    public func runPolicy(_ request: RunPolicyRequest) async throws -> RunPolicyReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.runPolicy(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func setNetworkMode(_ request: SetNetworkModeRequest) async throws
        -> SetNetworkModeReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.setNetworkMode(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func setAgentPermissions(_ request: SetAgentPermissionsRequest) async throws
        -> SetAgentPermissionsReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.setAgentPermissions(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The rows of a run's Settings tab.
    public func runSettings(_ request: RunSettingsRequest) async throws -> RunSettingsReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.runSettings(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Saves one key in the run's project file.
    public func setProjectSetting(_ request: SetProjectSettingRequest) async throws
        -> SetProjectSettingReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.setProjectSetting(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The open access requests of one run, or of all runs when `runId` is nil.
    public func accessRequests(_ request: AccessRequestsRequest = AccessRequestsRequest())
        async throws -> [AccessRequest]
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.accessRequests(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Answers one open access request and returns it.
    public func answerAccessRequest(_ request: AnswerAccessRequestRequest) async throws
        -> AccessRequest
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.answerAccessRequest(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Takes the Mac's version of one file changed on both sides.
    public func takeMacVersion(_ request: TakeMacVersionRequest) async throws
        -> TakeMacVersionReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.takeMacVersion(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The last container list of a run.
    public func containers(_ request: ContainersRequest) async throws -> ContainersReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.containers(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// A container's log after a sequence.
    public func containerLog(_ request: ContainerLogRequest) async throws -> ContainerLogReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.containerLog(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Start, stop, restart or remove a container of the last list.
    public func containerAction(_ request: ContainerActionRequest) async throws
        -> ContainerActionReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.containerAction(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: the run's tabs, focus, dialog, downloads and lock, and the number of the latest picture. A guest older than protocol 13 answers `supported: false`.
    public func browserState(_ request: BrowserStateRequest) async throws -> BrowserStateReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserState(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: show one tab in pictures of a size; the first watch starts the run's browser.
    public func browserWatch(_ request: BrowserWatchRequest) async throws -> BrowserDoneReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserWatch(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: the latest picture only, when it is newer than `afterSeq`. Never waits.
    public func browserFrames(_ request: BrowserFramesRequest) async throws -> BrowserFramesReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserFrames(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: one mouse, wheel, key or text event of the person.
    public func browserInput(_ request: BrowserInputRequest) async throws -> BrowserDoneReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserInput(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: a new, closed, activated or moved tab, a navigation, or a download moved to the project.
    public func browserAction(_ request: BrowserActionRequest) async throws -> BrowserDoneReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserAction(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: the person's answer to a JavaScript dialog.
    public func browserDialogAnswer(_ request: BrowserDialogAnswerRequest) async throws
        -> BrowserDoneReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserDialogAnswer(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: the person's answer to a file chooser.
    public func browserFileChooserAnswer(_ request: BrowserFileChooserAnswerRequest) async throws
        -> BrowserDoneReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserFileChooserAnswer(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: the answer to an HTTP sign-in request.
    public func browserAuthAnswer(_ request: BrowserAuthAnswerRequest) async throws
        -> BrowserDoneReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserAuthAnswer(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: a password the person typed, handed to the run's gateway for
    /// that run only and not kept. The request's bytes hold the secret only for the call.
    public func browserSecret(_ request: BrowserSecretRequest) async throws -> BrowserDoneReply {
        let data = try XPCEnvelope.encode(request)
        // Zero the one buffer every copy of `data` shares, in place, once the
        // call is over (`resetBytes` would copy it first and zero only the copy). The request's
        // `String` fields are not wiped: Swift strings cannot be.
        defer {
            data.withUnsafeBytes { buffer in
                if let base = buffer.baseAddress {
                    _ = memset_s(
                        UnsafeMutableRawPointer(mutating: base), buffer.count, 0, buffer.count)
                }
            }
        }
        return try await call { proxy, call in
            proxy.browserSecret(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: the kept sign-ins by scope and site, and how long they stay.
    /// A `keep` in the request is saved first.
    public func browserSignIns(_ request: BrowserSignInsRequest) async throws -> BrowserSignInsReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserSignIns(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: clears a scope's sign-ins, or one site of it.
    public func browserSignInsRemove(
        _ request: BrowserSignInsRemoveRequest
    ) async throws -> BrowserSignInsRemoveReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserSignInsRemove(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The agent browser: the person takes or gives back the browser.
    public func browserLock(_ request: BrowserLockRequest) async throws -> BrowserDoneReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.browserLock(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The Mac's container image cache.
    public func containerImages() async throws -> ContainerImagesReply {
        try await call { proxy, call in
            proxy.containerImages { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Removes one image of the cache and returns what is left.
    public func removeContainerImage(_ request: RemoveContainerImageRequest) async throws
        -> ContainerImagesReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.removeContainerImage(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Empties the cache.
    public func clearContainerImages() async throws -> ContainerImagesReply {
        try await call { proxy, call in
            proxy.clearContainerImages { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Copies the files behind `files` into the inbox of a Running run. `files[i]`
    /// goes with `request.names[i]`. The handles stay the caller's to close.
    public func importFiles(_ request: ImportFilesRequest, files: [FileHandle]) async throws
        -> ImportFilesReply
    {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.importFiles(request: data, files: files) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func removeRule(_ request: RemoveRuleRequest) async throws -> RemoveRuleReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.removeRule(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Events

    public func events(_ request: EventsRequest) async throws -> EventsPage {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.events(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func eventBlob(_ request: EventBlobRequest) async throws -> EventBlobReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.eventBlob(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func allEvents(_ request: AllEventsRequest) async throws -> AllEventsPage {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.allEvents(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func networkHosts(_ request: NetworkHostsRequest) async throws -> NetworkHostsPage {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.networkHosts(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    public func networkCoverage(runId: String) async throws -> NetworkCoverage {
        try await call { proxy, call in
            proxy.networkCoverage(runId: runId) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Plumbing

    private static let log = AviaryLog.logger("client")

    /// Every call writes one outcome line: its name, the time it took and, when
    /// it failed, the daemon's sentence.
    private func call<T: Sendable>(
        function: String = #function,
        _ start: (any AviaryDaemonProtocol, PendingCall<T>) -> Void
    ) async throws -> T {
        let name = AviaryLog.callName(function)
        let began = ContinuousClock.now
        do {
            let value = try await send(start)
            AviaryLog.outcome(
                Self.log, side: "app", call: name, ms: AviaryLog.milliseconds(since: began),
                error: nil)
            return value
        } catch {
            AviaryLog.outcome(
                Self.log, side: "app", call: name, ms: AviaryLog.milliseconds(since: began),
                error: Self.map(error))
            throw error
        }
    }

    private func send<T: Sendable>(
        _ start: (any AviaryDaemonProtocol, PendingCall<T>) -> Void
    ) async throws -> T {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<T, any Error>) in
            let call = PendingCall<T>(continuation)
            let id = UUID()
            let closed: AviaryError? = lock.withLock {
                if let closedError { return closedError }
                pending[id] = { call.fail($0) }
                return nil
            }
            if let closed {
                call.fail(closed)
                return
            }
            call.onFinish = { [weak self] in
                self?.lock.withLock { _ = self?.pending.removeValue(forKey: id) }
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                call.fail(Self.map(error))
            }
            guard let typed = proxy as? any AviaryDaemonProtocol else {
                call.fail(
                    AviaryError(
                        .internal, message: "The daemon's interface is not the expected one."))
                return
            }
            start(typed, call)
        }
    }

    private func failAll(_ error: AviaryError) {
        let all = lock.withLock { Array(pending.values) }
        for fail in all { fail(error) }
    }

    private func markClosed(_ error: AviaryError) {
        let all: [@Sendable (AviaryError) -> Void] = lock.withLock {
            if closedError == nil { closedError = error }
            return Array(pending.values)
        }
        for fail in all { fail(closedError ?? error) }
    }

    /// Maps a Foundation XPC error to an `AviaryError`. Codes 4097 (interrupted), 4099
    /// (invalid) and 4101 (invalid reply) are the `NSCocoaErrorDomain` codes of NSXPC.
    static func map(_ error: any Error) -> AviaryError {
        if let error = error as? AviaryError { return error }
        let ns = error as NSError
        let reason = ns.localizedDescription
        if ns.domain == NSCocoaErrorDomain && ns.code == 4097 {
            return AviaryError(
                .internal,
                message: "The Aviary daemon stopped while it was handling the request. (\(reason))")
        }
        return AviaryError(.internal, message: "Could not reach the Aviary daemon. (\(reason))")
    }
}

/// One call in flight. Resumes its continuation once; later results are dropped.
final class PendingCall<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    var onFinish: (@Sendable () -> Void)?

    init(_ continuation: CheckedContinuation<T, any Error>) {
        self.continuation = continuation
    }

    private func take() -> CheckedContinuation<T, any Error>? {
        lock.withLock {
            defer { continuation = nil }
            return continuation
        }
    }

    func succeed(_ value: T) {
        guard let continuation = take() else { return }
        onFinish?()
        continuation.resume(returning: value)
    }

    func fail(_ error: any Error) {
        guard let continuation = take() else { return }
        onFinish?()
        continuation.resume(throwing: error)
    }
}

extension PendingCall where T: Decodable {
    func finish(payload: Data?, error: Data?) {
        do {
            succeed(try XPCEnvelope.decodeReply(T.self, payload: payload, error: error))
        } catch {
            fail(error)
        }
    }
}

/// The client's `RunProgressSink`: decodes each line and hands it to a closure.
final class ProgressSink: NSObject, RunProgressSink, @unchecked Sendable {
    private let handler: @Sendable (RunProgress) -> Void

    init(_ handler: @escaping @Sendable (RunProgress) -> Void) {
        self.handler = handler
    }

    func runProgress(_ line: Data) {
        // A line that does not decode is dropped: progress is advice, not a result.
        guard let progress = try? XPCEnvelope.decode(RunProgress.self, from: line) else { return }
        handler(progress)
    }
}
