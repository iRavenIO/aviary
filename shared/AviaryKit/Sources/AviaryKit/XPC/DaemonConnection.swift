import Foundation

/// A started run: the reply and the terminal end of the socket pair (R5).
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

    /// One more terminal on a Running run (ruling T3): the client's end of its socket pair.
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

    /// One shell terminal in the VM of a Running run (rulings J1, J2): the client's end of its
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

    /// One connection to the SSH gate of a Running run (desktop SSH plan, D3b): the client's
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

    /// One connection to the SSH gate of the user's Desktop run (desktop SSH plan, D3c). The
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

    /// The path of the person's private SSH key (desktop SSH plan, D4). The daemon makes the
    /// pair first when it is missing.
    public func sshKeyPath() async throws -> String {
        let reply: SSHKeyPathReply = try await call { proxy, call in
            proxy.sshKeyPath { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
        return reply.path
    }

    /// The folders the Desktop run shares (desktop SSH plan, D8).
    public func desktopRoots() async throws -> DesktopRootsReply {
        try await call { proxy, call in
            proxy.desktopRoots { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Saves the person's list of folders for the Desktop run; an empty list returns to the
    /// default. The daemon refuses a folder the share rules refuse (desktop SSH plan, D8).
    public func setDesktopRoots(_ roots: [String]) async throws -> DesktopRootsReply {
        let data = try XPCEnvelope.encode(roots)
        return try await call { proxy, call in
            proxy.setDesktopRoots(roots: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Takes one folder out of the list Claude Desktop can always change (desktop SSH plan, 9.4).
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

    /// E83: puts a Running run on standby (`pauseRun`).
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

    public func listImages() async throws -> [ImageSummary] {
        try await imageList().images
    }

    /// The lines of images and `images.autoRebuild` of the Global configuration (ruling L8).
    public func imageList() async throws -> ImageListReply {
        try await call { proxy, call in
            proxy.listImages { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Golden images (premium plan E, section 1.14)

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

    // MARK: MCP servers (amendment C71)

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

    // MARK: Memory (design C72)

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

    // MARK: Image builds (ruling T14)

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

    // MARK: Credentials (ruling G14)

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

    // MARK: Allow (ruling G1)

    public func allowRule(_ request: AllowRuleRequest) async throws -> AllowRuleReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.allowRule(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    // MARK: Changes (M4 task 11)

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

    /// The sign-in ways of an agent with their state (wave 14). Protocol 21.
    public func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.signInWays(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The context entries of a Running run with the guest's listings (ruling S6). Protocol 22.
    public func contextFiles(_ request: ContextFilesRequest) async throws -> ContextFilesReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.contextFiles(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// The start of one file of a context entry (ruling S7). Protocol 22.
    public func readContextFile(_ request: ContextFileRequest) async throws -> ContextFileReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.readContextFile(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Measures an ended run's real size (ruling E93). Protocol 10.
    public func runDiskUse(_ runId: String) async throws -> RunDiskUseReply {
        try await call { proxy, call in
            proxy.runDiskUse(runId: runId) { payload, error in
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

    // MARK: Session settings (M5 wave 2)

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

    /// The rows of a run's Settings tab (rulings L1, L2).
    public func runSettings(_ request: RunSettingsRequest) async throws -> RunSettingsReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.runSettings(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Saves one key in the run's project file (ruling L2).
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

    /// Takes the Mac's version of one file changed on both sides (next version plan, E6).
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

    /// The last container list of a run (K5).
    public func containers(_ request: ContainersRequest) async throws -> ContainersReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.containers(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// A container's log after a sequence (K5).
    public func containerLog(_ request: ContainerLogRequest) async throws -> ContainerLogReply {
        let data = try XPCEnvelope.encode(request)
        return try await call { proxy, call in
            proxy.containerLog(request: data) { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Start, stop, restart or remove a container of the last list (K5).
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

    /// The Mac's container image cache (K5).
    public func containerImages() async throws -> ContainerImagesReply {
        try await call { proxy, call in
            proxy.containerImages { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Removes one image of the cache and returns what is left (K5).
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

    /// Empties the cache (K5).
    public func clearContainerImages() async throws -> ContainerImagesReply {
        try await call { proxy, call in
            proxy.clearContainerImages { payload, error in
                call.finish(payload: payload, error: error)
            }
        }
    }

    /// Copies the files behind `files` into the inbox of a Running run (ruling I2). `files[i]`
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

    // MARK: Events (M5)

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

    /// Every call writes one outcome line (logging plan): its name, the time it took and, when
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
