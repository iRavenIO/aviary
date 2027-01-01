import AviaryKit
import Foundation

/// The four daemon calls the app makes. Tests use a fake.
public protocol DaemonClient: Sendable {
    /// Asks the daemon for its versions.
    func hello() async throws -> DaemonInfo
    /// Lists runs, newest first as the daemon returns them.
    func listRuns() async throws -> [RunSummary]
    /// Lists the base image and the project images.
    func listImages() async throws -> [ImageSummary]
    /// The image list with the global `images.autoRebuild`. The app
    /// starts a base build by itself only when `autoRebuild` is true.
    func imageList() async throws -> ImageListReply
    /// Stops one run and returns its new summary.
    /// The person's Resume of a failed log.
    func resumeLog() async throws -> ResumeLogReply
    func stopRun(_ runId: String) async throws -> RunSummary
    /// Puts a Running run on standby. Any typing, resize or attach wakes it
    /// in the daemon.
    func pauseRun(runId: String) async throws
    /// Sets or clears the title and sets the pin of one run. A nil `title` leaves
    /// it; an empty one clears it. A nil `pinned` leaves the pin. Returns the new summary.
    @discardableResult
    func setRunLabel(runId: String, title: String?, pinned: Bool?) async throws -> RunSummary
    /// Deletes an ended run and all of its data. The daemon refuses a live run, a
    /// run whose apply was interrupted, and a request whose `authorization` (the external form
    /// of an administrator's authorisation) does not hold the right.
    @discardableResult
    func deleteRun(_ runId: String, authorization: Data?) async throws -> DeleteRunReply
    /// Starts a new run that resumes the ended run `run` and returns the new run's
    /// id. The daemon refuses a live run, a run with undecided changes and a run with no saved
    /// agent state.
    func resumeRun(_ run: RunSummary) async throws -> String
    /// Starts a new run from the New Run sheet (remaining tasks, group N) and returns its id.
    func startRun(_ choice: NewRunChoice) async throws -> String
    /// Measures an ended run's real size, stores it and returns it.
    func runDiskUse(_ runId: String) async throws -> RunDiskUseReply
    /// The sign-in ways of an agent with their state. Never a secret.
    func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply
    /// The context entries of a Running run with the guest's listings.
    func contextFiles(_ request: ContextFilesRequest) async throws -> ContextFilesReply
    /// The start of one file of a context entry as plain text.
    func readContextFile(_ request: ContextFileRequest) async throws -> ContextFileReply
    /// Asks the daemon to build the base image of `agentId`. It works beside
    /// active runs. A build that is queued or running is joined (`joined` is true). A refusal by
    /// the disk rule or the memory budget is thrown as an `AviaryError` whose message is the
    /// sentence to show.
    func buildBase(agentId: String) async throws -> BuildStartReply
    /// The next piece of a build's log from `offset`. `ended` is true once the
    /// build has ended and nothing more will come.
    func readBuildLog(buildId: String, offset: Int) async throws -> BuildLogChunk
    /// The base image builds of `agentId`, newest first: the state of a build the app follows.
    func baseBuilds(agentId: String, activeOnly: Bool) async throws -> [BuildSummary]
}

extension DaemonClient {
    /// A client without the protocol 16 list: the images, and no automatic build.
    public func imageList() async throws -> ImageListReply {
        ImageListReply(images: try await listImages(), autoRebuild: false)
    }

    /// A client that does not support labels refuses the call.
    public func setRunLabel(runId: String, title: String?, pinned: Bool?) async throws
        -> RunSummary
    {
        throw AviaryError(.internal, message: "This client cannot label runs.")
    }

    /// A client that does not support pause refuses the call.
    public func pauseRun(runId: String) async throws {
        throw AviaryError(.internal, message: "This client cannot pause runs.")
    }

    /// A client that does not support delete refuses the call.
    @discardableResult
    public func deleteRun(_ runId: String, authorization: Data?) async throws -> DeleteRunReply {
        throw AviaryError(.internal, message: "This client cannot delete runs.")
    }

    /// A client that does not support resume refuses the call.
    public func resumeRun(_ run: RunSummary) async throws -> String {
        throw AviaryError(.internal, message: "This client cannot resume runs.")
    }

    /// A client that does not support new runs refuses the call.
    public func startRun(_ choice: NewRunChoice) async throws -> String {
        throw AviaryError(.internal, message: "This client cannot start runs.")
    }

    /// A client that does not list sign-in ways refuses the call.
    public func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply {
        throw AviaryError(.internal, message: "This client cannot list sign-in ways.")
    }

    /// A client that does not read context files refuses the call.
    public func contextFiles(_ request: ContextFilesRequest) async throws -> ContextFilesReply {
        throw AviaryError(.internal, message: "This client cannot list context files.")
    }

    /// A client that does not read context files refuses the call.
    public func readContextFile(_ request: ContextFileRequest) async throws -> ContextFileReply {
        throw AviaryError(.internal, message: "This client cannot read context files.")
    }

    /// A client that does not support sizes refuses the call.
    public func runDiskUse(_ runId: String) async throws -> RunDiskUseReply {
        throw AviaryError(.internal, message: "This client cannot measure runs.")
    }

    /// A client that does not support base builds refuses the call.
    public func buildBase(agentId: String) async throws -> BuildStartReply {
        throw AviaryError(.internal, message: "This client cannot build the base image.")
    }

    /// A client that does not support build logs refuses the call.
    public func readBuildLog(buildId: String, offset: Int) async throws -> BuildLogChunk {
        throw AviaryError(.internal, message: "This client cannot read build logs.")
    }

    /// A client that does not support builds lists none.
    public func baseBuilds(agentId: String, activeOnly: Bool) async throws -> [BuildSummary] {
        []
    }
}

extension DaemonClient {
    /// A client without the call, as most fakes of tests are.
    public func resumeLog() async throws -> ResumeLogReply {
        throw AviaryError(.invalidState, message: "This build cannot resume the log.")
    }
}

/// The live client over `DaemonConnection`. It keeps one connection, drops it after any failure,
/// and gives each call 10 seconds. A read that is still open is shared, not sent again. A dropped connection is closed once no other call uses it
/// (`ConnectionLeases`). A call on a kept connection that fails for another reason than
/// the time limit is tried once more on a new connection, because the daemon may have been
/// restarted since the last call.
public final class LiveDaemonClient: DaemonClient, @unchecked Sendable {
    private let serviceName: String
    private let timeout: TimeInterval
    private let leases = ConnectionLeases<DaemonConnection>(close: { $0.close() })
    private let reads = OpenReads()

    /// The message of a call that ran out of time: the service is busy, not gone.
    public static let timedOutText = "Aviary did not answer in time."

    /// Makes a client.
    /// - Parameters:
    ///   - serviceName: the Mach service, `ServiceName.debug(root:)` of the configuration root.
    ///   - timeout: the limit of one call, in seconds.
    public init(serviceName: String, timeout: TimeInterval = 10) {
        self.serviceName = serviceName
        self.timeout = timeout
    }

    /// Closes the kept connection, if any.
    public func close() {
        leases.retireKept()
    }

    public func hello() async throws -> DaemonInfo {
        try await reads.shared("hello") { try await self.perform { try await $0.hello() } }
    }

    public func listRuns() async throws -> [RunSummary] {
        try await reads.shared("listRuns") { try await self.perform { try await $0.listRuns() } }
    }

    public func listImages() async throws -> [ImageSummary] {
        try await reads.shared("listImages") {
            try await self.perform { try await $0.listImages() }
        }
    }

    public func imageList() async throws -> ImageListReply {
        try await reads.shared("imageList") {
            try await self.perform { try await $0.imageList() }
        }
    }

    public func resumeLog() async throws -> ResumeLogReply {
        try await perform(limit: 30, write: true) { try await $0.resumeLog() }
    }

    public func stopRun(_ runId: String) async throws -> RunSummary {
        try await perform(limit: 30, write: true) { try await $0.stopRun(runId) }
    }

    /// The time limit of a pause. The daemon pauses the VM, which can take
    /// longer than a read; 30 seconds. Not sent again after a failure.
    public func pauseRun(runId: String) async throws {
        _ = try await perform(limit: 30, retry: false) { try await $0.pauseRun(runId) }
    }

    @discardableResult
    public func setRunLabel(runId: String, title: String?, pinned: Bool?) async throws
        -> RunSummary
    {
        let request = SetRunLabelRequest(runId: runId, title: title, pinned: pinned)
        return try await perform(write: true) { try await $0.setRunLabel(request) }
    }

    /// The time limit of a delete. It removes rows, blobs and the run folder,
    /// which takes longer than a read. Not sent again after a failure.
    @discardableResult
    public func deleteRun(_ runId: String, authorization: Data?) async throws -> DeleteRunReply {
        let request = DeleteRunRequest(runId: runId, authorization: authorization)
        return try await perform(limit: 60, retry: false) { try await $0.deleteRun(request) }
    }

    /// The limit of a start. A run waits while its image is built, which can take over an hour, and
    /// the daemon ends a waiting run whose caller is gone.
    static let startLimit: TimeInterval = 6 * 3600

    /// The new run starts detached: the Terminal tab attaches to it. The run's
    /// working folder is sent as the project root too; the daemon finds the project's root
    /// from it, as for `aviary run` in that folder. Not sent again after a failure: a second
    /// send could start a second run.
    public func resumeRun(_ run: RunSummary) async throws -> String {
        let request = StartRunRequest(
            agentId: run.agentId, projectRoot: run.cwd, workingFolder: run.cwd, detached: true,
            resumeOf: run.id)
        return try await perform(limit: Self.startLimit, retry: false) { connection in
            let started = try await connection.startRun(request)
            try? started.terminal?.close()
            return started.reply.runId
        }
    }

    /// A new run from the New Run sheet (group N), detached as `resumeRun`. Not
    /// sent again after a failure: a second send could start a second run. A choice whose Start
    /// is off is refused here and never sent.
    public func startRun(_ choice: NewRunChoice) async throws -> String {
        guard let request = choice.request() else {
            throw AviaryError(
                .configInvalid, message: choice.startBlocker ?? "The run cannot start.")
        }
        return try await perform(limit: Self.startLimit, retry: false) { connection in
            let started = try await connection.startRun(request)
            try? started.terminal?.close()
            return started.reply.runId
        }
    }

    /// The time limit of a measure. A walk of a large run takes longer than the
    /// limit of a read; the Delete confirmation never waits for it.
    public func runDiskUse(_ runId: String) async throws -> RunDiskUseReply {
        try await perform(limit: Self.measureLimit, retry: false) { try await $0.runDiskUse(runId) }
    }

    static let measureLimit: TimeInterval = 20

    /// A read, so it is tried again like the other reads.
    public func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply {
        try await perform { try await $0.signInWays(request) }
    }

    /// Protocol 22. The daemon waits up to 10 seconds for each answer of the guest and lists
    /// the entries one after the other, so a call may take longer than a plain read. A read, so
    /// a failed call does no harm, but it is not sent again: the wait would double.
    public func contextFiles(_ request: ContextFilesRequest) async throws -> ContextFilesReply {
        try await perform(limit: Self.contextLimit, retry: false) {
            try await $0.contextFiles(request)
        }
    }

    public func readContextFile(_ request: ContextFileRequest) async throws -> ContextFileReply {
        try await perform(limit: Self.contextLimit, retry: false) {
            try await $0.readContextFile(request)
        }
    }

    /// The time limit of a context call. 30 seconds.
    static let contextLimit: TimeInterval = 30
    /// The stop returns when the run has ended: TERM, up to 10 seconds, then the VM stop.
    static let stopWaitLimit: TimeInterval = 60

    // MARK: Base image

    /// The time limit of a build request. The daemon answers once the build
    /// has its row, after its checks and a sweep of old staging folders; 30 seconds. Not sent
    /// again after a failure: the build may have started.
    public func buildBase(agentId: String) async throws -> BuildStartReply {
        let request = BuildBaseRequest(agentId: agentId)
        return try await perform(limit: Self.buildRequestLimit, retry: false) {
            try await $0.buildBase(request)
        }
    }

    public func readBuildLog(buildId: String, offset: Int) async throws -> BuildLogChunk {
        try await perform { try await $0.readBuildLog(buildId, offset: offset) }
    }

    public func baseBuilds(agentId: String, activeOnly: Bool) async throws -> [BuildSummary] {
        let filter = BuildListRequest(agentId: agentId, kind: .base, activeOnly: activeOnly)
        return try await perform { try await $0.listBuilds(filter) }
    }

    static let buildRequestLimit: TimeInterval = 30

    // MARK: Plumbing

    /// - Parameters:
    ///   - limit: the time limit of this call; the client's own limit when nil.
    ///   - retry: whether a failed call on a kept connection may be sent again. It must be false
    ///     for a call that changes the project: a second send could apply twice.
    func perform<T: Sendable>(
        limit customLimit: TimeInterval? = nil, retry: Bool = true, write: Bool = false,
        _ call: @escaping @Sendable (DaemonConnection) async throws -> T
    ) async throws -> T {
        // A call that is not sent again changes something, or is marked as one that does.
        let writes = write || !retry
        if writes { reads.forget() }
        defer { if writes { reads.forget() } }
        do {
            return try await Self.askAgainWhenLate(!writes) {
                try await self.send(limit: customLimit ?? timeout, retry: retry, call)
            }
        } catch is CallTimedOut {
            throw AviaryError(.internal, message: Self.timedOutText)
        }
    }

    /// A busy service can be late once, and the next answer comes: only the second late answer in
    /// a row is an error. A call that changes something is asked once, because the first one may
    /// have done its work.
    static func askAgainWhenLate<T: Sendable>(
        _ again: Bool, _ ask: @Sendable () async throws -> T
    ) async throws -> T {
        do {
            return try await ask()
        } catch is CallTimedOut where again {
            try Task.checkCancellation()
            return try await ask()
        }
    }

    private func send<T: Sendable>(
        limit: TimeInterval, retry: Bool,
        _ call: @escaping @Sendable (DaemonConnection) async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            attempt += 1
            let (conn, reused) = try leases.acquire {
                let policy = try PeerPolicy.forThisProgram()
                return DaemonConnection(machServiceName: serviceName, policy: policy)
            }
            do {
                let value = try await firstOf(limit: limit) {
                    try await call(conn)
                }
                leases.release(conn)
                return value
            } catch {
                // Retired first, so the release closes it when this call was its last user.
                leases.retire(conn)
                leases.release(conn)
                if error is CallTimedOut { throw error }
                if retry && reused && attempt == 1 { continue }
                throw error
            }
        }
    }
}

// MARK: Terminal

extension LiveDaemonClient {
    /// The client's end of one more terminal on a running run (`TerminalClient.attachTerminal`).
    /// It is not sent again after a failure: a second attach would add a second terminal.
    func attachHandle(runId: String) async throws -> FileHandle {
        try await perform(retry: false) { try await $0.attachRun(runId) }
    }
}

// MARK: Changes

/// The seven change calls of the Review window. Tests use a fake.
public protocol ChangesClient: Sendable {
    func changeSets(runId: String) async throws -> [ChangeSetSummary]
    func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage
    func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult
    func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary
    func undo(_ request: ApplyRef) async throws -> ApplyResult
    func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply
    func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult
}

extension LiveDaemonClient: ChangesClient {
    /// The limit of a call that writes into the project. A large apply takes
    /// longer than a read.
    static let writeLimit: TimeInterval = 300

    public func changeSets(runId: String) async throws -> [ChangeSetSummary] {
        try await perform { try await $0.changeSets(runId: runId) }
    }

    public func changeSet(_ request: ChangeSetRequest) async throws -> ChangeSetPage {
        try await perform { try await $0.changeSet(request) }
    }

    public func apply(_ request: ApplyChangesRequest) async throws -> ApplyResult {
        try await perform(limit: Self.writeLimit, retry: false) { try await $0.apply(request) }
    }

    public func discard(_ request: ChangeSetRef) async throws -> ChangeSetSummary {
        try await perform(retry: false) { try await $0.discard(request) }
    }

    public func undo(_ request: ApplyRef) async throws -> ApplyResult {
        try await perform(limit: Self.writeLimit, retry: false) { try await $0.undo(request) }
    }

    public func fileDiff(_ request: FileDiffRequest) async throws -> FileDiffReply {
        // A diff is made on request and can take longer than a plain read.
        try await perform(limit: 30) { try await $0.fileDiff(request) }
    }

    public func resumeApply(_ request: ResumeApplyRequest) async throws -> ApplyResult {
        try await perform(limit: Self.writeLimit, retry: false) {
            try await $0.resumeApply(request)
        }
    }
}

// MARK: Credentials

/// The three credential calls of Settings. Tests use a fake. The secret goes
/// to the daemon as bytes, apart from the request, and is never sent back.
public protocol CredentialsClient: Sendable {
    func listCredentials() async throws -> [CredentialSummary]
    func setCredential(_ request: SetCredentialRequest, secret: Data) async throws
        -> CredentialSummary
    func removeCredential(_ slot: String) async throws -> CredentialRemoved
}

extension LiveDaemonClient: CredentialsClient {
    public func listCredentials() async throws -> [CredentialSummary] {
        try await perform { try await $0.listCredentials() }
    }

    /// Not sent again after a failure: the first send may have stored the secret already.
    public func setCredential(_ request: SetCredentialRequest, secret: Data) async throws
        -> CredentialSummary
    {
        try await perform(retry: false) { try await $0.setCredential(request, secret: secret) }
    }

    public func removeCredential(_ slot: String) async throws -> CredentialRemoved {
        try await perform(retry: false) { try await $0.removeCredential(slot) }
    }
}

// MARK: Events

/// The two event calls of the Timeline and Network tabs. Tests use a fake.
public protocol EventsClient: Sendable {
    func events(_ request: EventsRequest) async throws -> EventsPage
    func networkCoverage(runId: String) async throws -> NetworkCoverage
}

extension LiveDaemonClient: EventsClient {
    public func events(_ request: EventsRequest) async throws -> EventsPage {
        try await perform { try await $0.events(request) }
    }

    public func networkCoverage(runId: String) async throws -> NetworkCoverage {
        try await perform { try await $0.networkCoverage(runId: runId) }
    }
}

/// The query over the events of all runs, for the Activity and Network pages. Tests use a fake.
public protocol AllEventsClient: Sendable {
    func allEvents(_ request: AllEventsRequest) async throws -> AllEventsPage
}

extension LiveDaemonClient: AllEventsClient {
    public func allEvents(_ request: AllEventsRequest) async throws -> AllEventsPage {
        try await perform { try await $0.allEvents(request) }
    }
}

/// The host rows of the Network page; the protocol is in
/// `AllNetworkModel.swift`.
extension LiveDaemonClient: NetworkHostsClient {
    public func networkHosts(_ request: NetworkHostsRequest) async throws -> NetworkHostsPage {
        try await perform { try await $0.networkHosts(request) }
    }
}

/// The MCP servers of the Context page; the protocol is in
/// `ContextPageModel.swift`. The list is a read and is tried again; a way change is not.
extension LiveDaemonClient: McpServersClient {
    public func mcpServers(_ request: McpServersRequest) async throws -> McpServersReply {
        try await perform { try await $0.mcpServers(request) }
    }

    public func setMcpServerWay(_ request: SetMcpServerWayRequest) async throws {
        try await perform(retry: false) { try await $0.setMcpServerWay(request) }
    }
}

/// The memory calls of the Memory page (protocol 35); the protocol is in
/// `MemoryPageModel.swift`. Reads are tried again; a change of a link or a decision is not.
extension LiveDaemonClient: MemoryClient {
    public func memoryOverview(_ request: MemoryOverviewRequest) async throws
        -> MemoryOverviewReply
    {
        try await perform { try await $0.memoryOverview(request) }
    }

    public func readMemoryFile(_ request: ReadMemoryFileRequest) async throws -> MemoryFileReply {
        try await perform { try await $0.readMemoryFile(request) }
    }

    public func memoryLinks(_ request: MemoryLinksRequest) async throws -> MemoryLinksReply {
        try await perform { try await $0.memoryLinks(request) }
    }

    public func setMemoryLink(_ request: SetMemoryLinkRequest) async throws -> MemoryLinkDone {
        try await perform(retry: false) { try await $0.setMemoryLink(request) }
    }

    public func memoryProposals(_ request: MemoryProposalsRequest) async throws
        -> MemoryProposalsReply
    {
        try await perform { try await $0.memoryProposals(request) }
    }

    public func decideMemoryProposal(_ request: DecideMemoryProposalRequest) async throws
        -> MemoryProposalDone
    {
        try await perform(retry: false) { try await $0.decideMemoryProposal(request) }
    }
}

/// The run's Settings tab. Tests use a fake.
public protocol RunSettingsClient: Sendable {
    /// The rows of one run, in the order of `RunSettingKey.allCases`.
    func runSettings(runId: String) async throws -> RunSettingsReply
    /// Saves one key in the run's project file; it holds from the next start or Resume. A
    /// scalar key takes `value`, a list key (`RunSettingKey.isList`) takes `values`; nil or
    /// empty removes the key, except that `values: []` for a key with `keepsEmptyList`
    /// (`run.network.blockCountries`) is saved as an empty list (protocol 17). A refusal is an `AviaryError` whose message is the sentence to show.
    @discardableResult
    func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
}

extension LiveDaemonClient: RunSettingsClient {
    public func runSettings(runId: String) async throws -> RunSettingsReply {
        try await perform { try await $0.runSettings(RunSettingsRequest(runId: runId)) }
    }

    @discardableResult
    public func setProjectSetting(runId: String, key: String, value: String?, values: [String]?)
        async throws -> SetProjectSettingReply
    {
        let request = SetProjectSettingRequest(runId: runId, key: key, value: value, values: values)
        return try await perform(retry: false) { try await $0.setProjectSetting(request) }
    }
}

/// The open access requests and their answers (protocol 39). A
/// protocol of its own, so a client that does not show requests needs no stub.
public protocol AccessRequestsClient: Sendable {
    /// The open requests of one run, or of all runs when `runId` is nil.
    func accessRequests(runId: String?) async throws -> [AccessRequest]
    /// Answers one open request and returns it. An id that is not open is `notFound`.
    @discardableResult
    func answerAccessRequest(runId: String, id: String, answer: AccessAnswer) async throws
        -> AccessRequest
}

extension LiveDaemonClient: AccessRequestsClient {
    public func accessRequests(runId: String?) async throws -> [AccessRequest] {
        try await perform { try await $0.accessRequests(AccessRequestsRequest(runId: runId)) }
    }

    @discardableResult
    public func answerAccessRequest(runId: String, id: String, answer: AccessAnswer) async throws
        -> AccessRequest
    {
        let request = AnswerAccessRequestRequest(runId: runId, id: id, answer: answer)
        return try await perform(retry: false) { try await $0.answerAccessRequest(request) }
    }
}

/// Takes the Mac's version of a file changed on both sides. A protocol of its own, so a client that does not show conflicts needs no stub.
public protocol MacSyncClient: Sendable {
    func takeMacVersion(runId: String, path: String) async throws
}

extension LiveDaemonClient: MacSyncClient {
    public func takeMacVersion(runId: String, path: String) async throws {
        let request = TakeMacVersionRequest(runId: runId, path: path)
        _ = try await perform(retry: false) { try await $0.takeMacVersion(request) }
    }
}

extension EventsPage {
    /// The notices of a changed Mac copy in this page, oldest first. An event that
    /// breaks the type's limits is left out.
    public var macCopyChanges: [MacCopyChange] { MacCopyChange.notices(in: events) }
}

/// The blob call of the detail window.
extension LiveDaemonClient: EventBlobLoading {
    public func blob(runId: String, eventId: Int, name: String) async throws -> (
        data: Data, cut: Bool
    ) {
        let request = EventBlobRequest(runId: runId, eventId: eventId, name: name)
        let reply = try await perform { try await $0.eventBlob(request) }
        return (reply.data, reply.cut)
    }
}

// MARK: File history

extension LiveDaemonClient: FileHistoryClient {
    public func fileHistory(_ request: FileHistoryRequest) async throws -> FileHistoryReply {
        try await perform { try await $0.fileHistory(request) }
    }

    public func fileVersionDiff(_ request: FileVersionDiffRequest) async throws -> FileDiffReply {
        // A diff is made on request and can take longer than a plain read.
        try await perform(limit: 30) { try await $0.fileVersionDiff(request) }
    }
}

// MARK: Session settings

extension LiveDaemonClient: RunPolicyClient {
    public func runPolicy(runId: String) async throws -> RunPolicyReply {
        try await perform { try await $0.runPolicy(RunPolicyRequest(runId: runId)) }
    }

    public func addHost(runId: String, ruleId: String, host: String) async throws
        -> AllowRuleReply
    {
        let request = AllowRuleRequest(runId: runId, rule: ConfigRule(host: host, id: ruleId))
        return try await perform(retry: false) { try await $0.allowRule(request) }
    }

    public func removeRule(runId: String, ruleId: String) async throws -> RemoveRuleReply {
        let request = RemoveRuleRequest(runId: runId, ruleId: ruleId)
        return try await perform(retry: false) { try await $0.removeRule(request) }
    }

    public func setNetworkMode(runId: String, mode: NetworkMode) async throws
        -> SetNetworkModeReply
    {
        let request = SetNetworkModeRequest(runId: runId, mode: mode)
        return try await perform(retry: false) { try await $0.setNetworkMode(request) }
    }

    public func setAgentPermissions(runId: String, mode: AgentPermissionMode) async throws
        -> SetAgentPermissionsReply
    {
        let request = SetAgentPermissionsRequest(runId: runId, mode: mode)
        return try await perform(retry: false) { try await $0.setAgentPermissions(request) }
    }
}

// MARK: Shell terminals

/// Opens shell terminals in a Running run's VM. Tests use a
/// fake.
public protocol ShellClient: Sendable {
    /// One new shell in the VM of the Running run `runId`, at `rows` by `columns` (each 1 to
    /// 1000). The link carries `TerminalFrame`s as the agent's terminal does; closing it ends
    /// the shell. At most 8 shells a run.
    func openShell(runId: String, rows: Int, columns: Int) async throws -> TerminalLink
}

extension LiveDaemonClient: ShellClient {
    public func openShell(runId: String, rows: Int, columns: Int) async throws -> TerminalLink {
        // Not sent again after a failure: a second try would open a second shell.
        let handle = try await perform(retry: false) {
            try await $0.openShell(runId, rows: rows, columns: columns)
        }
        return TerminalLink(handle: handle)
    }
}

// MARK: Golden images

/// The golden image calls of the Images page, the session sheet and the run's Settings tab. Code name: custom image. Tests use a fake.
public protocol GoldenImagesClient: Sendable {
    func listCustomImages(_ request: ListCustomImagesRequest) async throws -> [CustomImageSummary]
    func startImageSession(_ request: StartImageSessionRequest) async throws
        -> ImageSessionStarted
    func imageSessionStatus(_ sessionId: BuildID) async throws -> ImageSessionStatusReply
    /// A root shell in the session VM. Closing the link ends the shell.
    func openImageSessionShell(_ sessionId: BuildID, rows: Int, columns: Int) async throws
        -> TerminalLink
    func createCustomImage(_ request: CreateCustomImageRequest) async throws
        -> CreateCustomImageReply
    func cancelImageSession(_ sessionId: BuildID) async throws
    func renameCustomImageTag(_ request: RenameCustomImageTagRequest) async throws
    func deleteCustomImage(_ imageId: CustomImageID) async throws
    func setCustomImageChoice(_ request: SetCustomImageChoiceRequest) async throws
}

extension LiveDaemonClient: GoldenImagesClient {
    /// The time limit of a session start. The daemon answers once the session
    /// has its id, after its checks of space and the project; 30 seconds. Not sent again: a
    /// second send could start a second session.
    static let sessionStartLimit: TimeInterval = 30
    /// The time limit of a Create. The daemon closes the shells, checks the
    /// image, stops the VM and hashes its disk before it answers; 30 minutes.
    static let sealLimit: TimeInterval = 1800

    public func listCustomImages(_ request: ListCustomImagesRequest) async throws
        -> [CustomImageSummary]
    {
        try await reads.shared("listCustomImages \(request)") {
            try await self.perform { try await $0.listCustomImages(request) }
        }
    }

    public func startImageSession(_ request: StartImageSessionRequest) async throws
        -> ImageSessionStarted
    {
        try await perform(limit: Self.sessionStartLimit, retry: false) {
            try await $0.startImageSession(request)
        }
    }

    public func imageSessionStatus(_ sessionId: BuildID) async throws -> ImageSessionStatusReply {
        try await perform { try await $0.imageSessionStatus(sessionId) }
    }

    public func openImageSessionShell(_ sessionId: BuildID, rows: Int, columns: Int) async throws
        -> TerminalLink
    {
        // Not sent again after a failure: a second try would open a second shell.
        let handle = try await perform(retry: false) {
            try await $0.openImageSessionShell(sessionId, rows: rows, columns: columns)
        }
        return TerminalLink(handle: handle)
    }

    public func createCustomImage(_ request: CreateCustomImageRequest) async throws
        -> CreateCustomImageReply
    {
        try await perform(limit: Self.sealLimit, retry: false) {
            try await $0.createCustomImage(request)
        }
    }

    public func cancelImageSession(_ sessionId: BuildID) async throws {
        try await perform(limit: Self.sessionStartLimit, retry: false) {
            try await $0.cancelImageSession(sessionId)
        }
    }

    public func renameCustomImageTag(_ request: RenameCustomImageTagRequest) async throws {
        try await perform(retry: false) { try await $0.renameCustomImageTag(request) }
    }

    /// The time limit of a delete. It removes a disk folder; 60 seconds, as a
    /// run's delete.
    public func deleteCustomImage(_ imageId: CustomImageID) async throws {
        try await perform(limit: 60, retry: false) { try await $0.deleteCustomImage(imageId) }
    }

    public func setCustomImageChoice(_ request: SetCustomImageChoiceRequest) async throws {
        try await perform(retry: false) { try await $0.setCustomImageChoice(request) }
    }
}

// MARK: Files into a run

/// Hands files on the Mac to a Running run. Tests use a fake.
public protocol FileImportClient: Sendable {
    /// Copies the regular files at `files` into the inbox of the Running run `runId` and returns
    /// their paths in the guest, in the order of `files`. A folder, a link, a device, more than
    /// 20 files or a file over 100 MB is refused before anything is sent.
    func importFiles(runId: String, files: [URL]) async throws -> [String]
}

extension LiveDaemonClient: FileImportClient {
    public func importFiles(runId: String, files: [URL]) async throws -> [String] {
        let handles = try FileImportSource.open(files)
        defer { for handle in handles { try? handle.close() } }
        let request = ImportFilesRequest(runId: runId, names: files.map(\.lastPathComponent))
        // Not sent again after a failure: a second try would copy the files twice.
        let reply = try await perform(retry: false) {
            try await $0.importFiles(request, files: handles)
        }
        return reply.paths
    }
}

// MARK: Containers of a run (protocol 43)

/// The container calls of the Containers tab. Tests use a fake.
public protocol RunContainersClient: Sendable {
    /// The last list of a run. Each call keeps the daemon watching for about ten seconds.
    func containers(_ request: ContainersRequest) async throws -> ContainersReply
    func containerLog(_ request: ContainerLogRequest) async throws -> ContainerLogReply
    func containerAction(_ request: ContainerActionRequest) async throws -> ContainerActionReply
}

/// The list and the log are reads and are tried again; an action is not, so a stop or a remove
/// is never sent twice.
extension LiveDaemonClient: RunContainersClient {
    public func containers(_ request: ContainersRequest) async throws -> ContainersReply {
        try await perform { try await $0.containers(request) }
    }

    public func containerLog(_ request: ContainerLogRequest) async throws -> ContainerLogReply {
        try await perform { try await $0.containerLog(request) }
    }

    public func containerAction(_ request: ContainerActionRequest) async throws
        -> ContainerActionReply
    {
        try await perform(retry: false) { try await $0.containerAction(request) }
    }
}

// MARK: The agent browser of a run (protocol 46)

/// The browser calls of the Browser tab. Tests use a fake. Every text and
/// picture in a reply comes from the run's VM: show text as plain text, and decode a picture
/// only with a size limit.
public protocol RunBrowserClient: Sendable {
    func browserState(_ request: BrowserStateRequest) async throws -> BrowserStateReply
    /// The latest picture only, when newer than `afterSeq`. Never waits.
    func browserFrames(_ request: BrowserFramesRequest) async throws -> BrowserFramesReply
    func browserWatch(_ request: BrowserWatchRequest) async throws -> BrowserDoneReply
    func browserInput(_ request: BrowserInputRequest) async throws -> BrowserDoneReply
    func browserAction(_ request: BrowserActionRequest) async throws -> BrowserDoneReply
    func browserDialogAnswer(_ request: BrowserDialogAnswerRequest) async throws
        -> BrowserDoneReply
    func browserFileChooserAnswer(_ request: BrowserFileChooserAnswerRequest) async throws
        -> BrowserDoneReply
    func browserAuthAnswer(_ request: BrowserAuthAnswerRequest) async throws -> BrowserDoneReply
    func browserLock(_ request: BrowserLockRequest) async throws -> BrowserDoneReply
    func browserSecret(_ request: BrowserSecretRequest) async throws -> BrowserDoneReply
}

/// The kept browser sign-ins of Settings > Browser. A list is a
/// read and is tried again; a removal or a new time is not.
public protocol BrowserSignInsClient: Sendable {
    func browserSignIns(_ request: BrowserSignInsRequest) async throws -> BrowserSignInsReply
    func browserSignInsRemove(_ request: BrowserSignInsRemoveRequest) async throws
        -> BrowserSignInsRemoveReply
}

extension LiveDaemonClient: BrowserSignInsClient {
    public func browserSignIns(_ request: BrowserSignInsRequest) async throws
        -> BrowserSignInsReply
    {
        try await perform(retry: request.keep == nil && request.startPage == nil) {
            try await $0.browserSignIns(request)
        }
    }

    public func browserSignInsRemove(_ request: BrowserSignInsRemoveRequest) async throws
        -> BrowserSignInsRemoveReply
    {
        try await perform(retry: false) { try await $0.browserSignInsRemove(request) }
    }
}

/// The state and the pictures are reads and are tried again; every other call is not, so an
/// input or a navigation is never sent twice.
extension LiveDaemonClient: RunBrowserClient {
    public func browserState(_ request: BrowserStateRequest) async throws -> BrowserStateReply {
        try await reads.shared("browserState \(request)") {
            try await self.perform { try await $0.browserState(request) }
        }
    }

    public func browserFrames(_ request: BrowserFramesRequest) async throws -> BrowserFramesReply {
        try await perform { try await $0.browserFrames(request) }
    }

    public func browserWatch(_ request: BrowserWatchRequest) async throws -> BrowserDoneReply {
        try await perform(retry: false) { try await $0.browserWatch(request) }
    }

    public func browserInput(_ request: BrowserInputRequest) async throws -> BrowserDoneReply {
        try await perform(retry: false) { try await $0.browserInput(request) }
    }

    public func browserAction(_ request: BrowserActionRequest) async throws -> BrowserDoneReply {
        try await perform(retry: false) { try await $0.browserAction(request) }
    }

    public func browserDialogAnswer(_ request: BrowserDialogAnswerRequest) async throws
        -> BrowserDoneReply
    {
        try await perform(retry: false) { try await $0.browserDialogAnswer(request) }
    }

    public func browserFileChooserAnswer(_ request: BrowserFileChooserAnswerRequest) async throws
        -> BrowserDoneReply
    {
        try await perform(retry: false) { try await $0.browserFileChooserAnswer(request) }
    }

    public func browserAuthAnswer(_ request: BrowserAuthAnswerRequest) async throws
        -> BrowserDoneReply
    {
        try await perform(retry: false) { try await $0.browserAuthAnswer(request) }
    }

    public func browserSecret(_ request: BrowserSecretRequest) async throws -> BrowserDoneReply {
        try await perform(retry: false) { try await $0.browserSecret(request) }
    }

    public func browserLock(_ request: BrowserLockRequest) async throws -> BrowserDoneReply {
        try await perform(retry: false) { try await $0.browserLock(request) }
    }
}

/// Opens the files of an import on the Mac: read only, without following a link,
/// and only a regular file. The daemon checks the same again on the handle it gets.
public enum FileImportSource {
    public static func open(_ urls: [URL]) throws -> [FileHandle] {
        guard !urls.isEmpty else {
            throw AviaryError(.invalidState, message: "No file was given.")
        }
        guard urls.count <= FileImportLimits.maxFiles else {
            throw AviaryError(
                .capacity,
                message: "At most \(FileImportLimits.maxFiles) files can be given at once.")
        }
        var handles: [FileHandle] = []
        do {
            for url in urls {
                handles.append(try openOne(url))
            }
        } catch {
            for handle in handles { try? handle.close() }
            throw error
        }
        return handles
    }

    private static func openOne(_ url: URL) throws -> FileHandle {
        let name = url.lastPathComponent
        // O_NONBLOCK: a pipe in place of a file must not hold the app.
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw AviaryError(
                    .invalidState, message: "\(name) is a link. Only a regular file can be given.")
            }
            throw AviaryError(
                .invalidState,
                message: "\(name) could not be opened: \(String(cString: strerror(errno))).")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw AviaryError(
                .invalidState,
                message: "\(name) is not a regular file. A folder, a link or a device cannot "
                    + "be given to a run.")
        }
        guard Int64(info.st_size) <= FileImportLimits.maxFileBytes else {
            Darwin.close(fd)
            throw AviaryError(
                .capacity,
                message: "\(name) is larger than \(FileImportLimits.maxFileBytes / 1_000_000) MB.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}
