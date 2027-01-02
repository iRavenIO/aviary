import AviaryKit
import Darwin
import Foundation
import Synchronization

@testable import aviary

/// An in-process daemon behind an anonymous listener. It answers what the run commands call.
final class FakeDaemon: NSObject, AviaryDaemonProtocol, @unchecked Sendable {
    struct State {
        var banner = "Aviary \u{25B8} Claude Code · test banner"
        var warnings: [String] = []
        /// What `listImages` answers.
        var images: [ImageSummary] = []
        var progress: [String] = []
        var startError: AviaryError?
        var stopError: AviaryError?
        var runs: [RunSummary] = []
        var requests: [StartRunRequest] = []
        var stopped: [String] = []
        var kept: [SetKeepRunningRequest] = []
        /// The runs `attachRun` was asked for, and the error it answers with.
        var attached: [String] = []
        var attachError: AviaryError?
        var noTerminal = false
        /// The state `getRun` reports. Nil: `getRun` fails, as for a daemon that cannot say.
        var finalState: RunState?
        /// `hello` and `getRun` that never answer.
        var silentHello = false
        /// How many more hellos say the daemon is starting. Negative: always.
        var startingHellos = 0
        var silentGetRun = false
        /// How many more `getRun` calls fail, as when the connection broke.
        var failingGetRuns = 0
        /// The states `getRun` gives before the rest holds, oldest first.
        var states: [RunState] = []
        var pauseReason: RunPauseReason?
        var interaction: RunInteraction?
        /// Run ids `getRun` answers with `notFound`.
        var unknownRuns: Set<String> = []
        /// What `getRun` says about the output folder, and what `startRun` says about the filter.
        var outputFolder: String?
        var notes: [String] = []
        /// What `getRun` says in `ending` (a Stop began or the end work is in progress).
        var ending: Bool?
        /// What `getRun` says Sift left out.
        var sift: RunSiftSummary?
        var terminalFilter: Bool?
        /// The run id the progress lines name; nil names none.
        var progressRunId: String?
        var getRunCalls = 0
        /// What `runResult` answers.
        var taskResult: RunResultReply?
        /// How many more `getRun` calls say Running before `finalState` holds.
        var runningAnswers = 0
        /// The image methods: what they answer, and what they were asked.
        var imageStatus: ImageStatusReply?
        var buildStart: BuildStartReply?
        /// What `buildImage` answers from the second request on, in order.
        var laterBuildStarts: [BuildStartReply] = []
        var builds: [BuildSummary] = []
        /// The whole log of each build; `readBuildLog` hands it out in pieces.
        var buildLogs: [String: Data] = [:]
        /// Builds that have ended. A log of an ended build reports `ended` at its end.
        var endedBuilds: Set<String> = []
        /// The most bytes one `readBuildLog` hands out, as a daemon that cuts at line ends.
        var logChunkBytes = BuildLogChunk.maxBytes
        /// Whether `cancelBuild` answers that a run waits for the build.
        var cancelKeptForRun = false
        var imageError: AviaryError?
        var imageRequests: [ImageRequest] = []
        var baseRequests: [BuildBaseRequest] = []
        var cancelled: [String] = []
        var logReads: [(id: String, offset: Int)] = []
        /// What the daemon's end of the terminal does. It gets the descriptor and closes it.
        var script: @Sendable (Int32) -> Void = { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 0)))
            close(fd)
        }
    }

    let state = Mutex(State())
    /// The credential methods' record and answers (`FakeDaemonCredentialStubs.swift`).
    let credentials = Mutex(CredentialFake())
    /// The Changes methods' answers and record (`FakeDaemonChangeStubs.swift`).
    let changes = Mutex(ChangeFake())
    /// The settings methods' answers and record (`FakeDaemonSettingsStubs.swift`).
    let settings = Mutex(SettingsFake())
    let access = Mutex(AccessFake())
    /// The `takeMacVersion` record (`FakeDaemonMacSyncStubs.swift`).
    let macSync = Mutex(MacSyncFake())
    /// The `events` answers and record (`FakeDaemonContextStubs.swift`).
    let eventsFake = Mutex(EventsFake())
    /// The `allEvents` answers and record (`FakeDaemonAllEventsStubs.swift`).
    let allEventsFake = Mutex(AllEventsFake())
    let logFake = Mutex(LogFake())
    /// The golden image methods' answers and record (`FakeDaemonGoldenStubs.swift`).
    let golden = Mutex(GoldenFake())
    /// The MCP methods' answers and record (`FakeDaemonMcpStubs.swift`).
    let mcp = Mutex(McpFake())
    /// The memory methods' answers and record (`FakeDaemonMemoryStubs.swift`).
    let memory = Mutex(MemoryFake())
    private let listener: DaemonListener

    override init() {
        // The exporter needs `self`; a box breaks the cycle.
        let box = Box()
        listener = try! DaemonListener(
            target: .anonymous, policy: .debug(), exporter: { box.daemon! })
        super.init()
        box.daemon = self
        listener.resume()
    }

    final class Box: @unchecked Sendable { var daemon: FakeDaemon? }

    var endpoint: NSXPCListenerEndpoint { listener.endpoint }

    func connection() -> DaemonConnection {
        DaemonConnection(endpoint: endpoint, policy: .debug())
    }

    func shutDown() { listener.invalidate() }

    // MARK: The protocol

    func hello(clientVersion: Int, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        if state.withLock({ $0.silentHello }) { return }
        let starting = state.withLock { value -> Bool in
            if value.startingHellos < 0 { return true }
            guard value.startingHellos > 0 else { return false }
            value.startingHellos -= 1
            return true
        }
        let info = DaemonInfo(
            protocolVersion: ProtocolVersion.current, daemonVersion: "test",
            starting: starting ? true : nil)
        reply(try! XPCEnvelope.encode(info), nil)
    }

    func effectiveConfig(
        projectId: String, agentId: String, overrides: Data,
        reply: @escaping @Sendable (Data?, Data?) -> Void
    ) { reply(nil, unsupported()) }

    func readConfigFile(path: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, unsupported())
    }

    func validateConfig(
        path: String, text: String, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) { reply(nil, unsupported()) }

    func saveConfigFile(
        path: String, text: String, baseHash: String,
        reply: @escaping @Sendable (Data?, Data?) -> Void
    ) { reply(nil, unsupported()) }

    func events(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerEvents(request: request, reply: reply)
    }

    func networkCoverage(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, unsupported())
    }

    func runPolicy(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, unsupported())
    }

    func signInWays(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerSignInWays(request: request, reply: reply)
    }

    func contextFiles(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerContextFiles(request: request, reply: reply)
    }

    func readContextFile(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerReadContextFile(request: request, reply: reply)
    }

    // Golden images (protocol 26): answered from `golden` (`FakeDaemonGoldenStubs.swift`).

    func listCustomImages(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerListCustomImages(request: request, reply: reply)
    }

    func startImageSession(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerStartImageSession(request: request, reply: reply)
    }

    func imageSessionStatus(sessionId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerImageSessionStatus(reply: reply)
    }

    func openImageSessionShell(
        sessionId: String, rows: Int, columns: Int,
        reply: @escaping @Sendable (FileHandle?, Data?) -> Void
    ) {
        answerOpenImageSessionShell(rows: rows, columns: columns, reply: reply)
    }

    func createCustomImage(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerCreateCustomImage(request: request, reply: reply)
    }

    func cancelImageSession(sessionId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerCancelImageSession(sessionId: sessionId, reply: reply)
    }

    func renameCustomImageTag(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerRenameCustomImageTag(request: request, reply: reply)
    }

    func deleteCustomImage(imageId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerDeleteCustomImage(imageId: imageId, reply: reply)
    }

    func setCustomImageChoice(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerSetCustomImageChoice(request: request, reply: reply)
    }

    func mcpServers(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerMcpServers(request: request, reply: reply)
    }

    func setMcpServerWay(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerSetMcpServerWay(request: request, reply: reply)
    }

    func memoryOverview(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerMemoryOverview(request: request, reply: reply)
    }

    func readMemoryFile(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerReadMemoryFile(request: request, reply: reply)
    }

    func memoryLinks(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerMemoryLinks(request: request, reply: reply)
    }

    func setMemoryLink(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerSetMemoryLink(request: request, reply: reply)
    }

    func memoryProposals(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerMemoryProposals(request: request, reply: reply)
    }

    func decideMemoryProposal(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerDecideMemoryProposal(request: request, reply: reply)
    }

    func setNetworkMode(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, unsupported())
    }

    func setAgentPermissions(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, unsupported())
    }

    func runSettings(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerRunSettings(request: request, reply: reply)
    }

    func setProjectSetting(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerSetProjectSetting(request: request, reply: reply)
    }

    func accessRequests(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerAccessRequests(request: request, reply: reply)
    }

    func answerAccessRequest(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerAnswerAccessRequest(request: request, reply: reply)
    }

    func takeMacVersion(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerTakeMacVersion(request: request, reply: reply)
    }

    func importFiles(
        request: Data, files: [FileHandle], reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        reply(nil, unsupported())
    }

    func removeRule(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, unsupported())
    }

    func eventBlob(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, unsupported())
    }

    func allEvents(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answerAllEvents(request: request, reply: reply)
    }

    func networkHosts(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, unsupported())
    }

    func startRun(
        request: Data, progress: RunProgressSink,
        reply: @escaping @Sendable (Data?, FileHandle?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(StartRunRequest.self, from: request)
        let snapshot = state.withLock { state -> State in
            state.requests.append(decoded)
            return state
        }
        for text in snapshot.progress {
            let line = RunProgress(runId: snapshot.progressRunId, text: text)
            progress.runProgress(try! XPCEnvelope.encode(line))
        }
        if let error = snapshot.startError {
            reply(nil, nil, try! XPCEnvelope.encode(error))
            return
        }
        let started = StartRunReply(
            runId: "run_01", banner: snapshot.banner, warnings: snapshot.warnings,
            terminalFilter: snapshot.terminalFilter)
        // As the daemon does for a detached start: no terminal, not a null device.
        if snapshot.noTerminal || decoded.detached == true {
            reply(try! XPCEnvelope.encode(started), nil, nil)
            return
        }
        quietPipe
        var fds: [Int32] = [0, 0]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        let daemonEnd = fds[1]
        let script = snapshot.script
        DispatchQueue.global().async { script(daemonEnd) }
        reply(
            try! XPCEnvelope.encode(started),
            FileHandle(fileDescriptor: fds[0], closeOnDealloc: true), nil)
    }

    func openShell(
        runId: String, rows: Int, columns: Int,
        reply: @escaping @Sendable (FileHandle?, Data?) -> Void
    ) {
        let r = XPCEnvelope.reply(
            Result<RunSummary, AviaryError>.failure(
                AviaryError(.invalidState, message: "no shells in the fake")))
        reply(nil, r.error)
    }

    func attachRun(runId: String, reply: @escaping @Sendable (FileHandle?, Data?) -> Void) {
        let snapshot = state.withLock { state -> State in
            state.attached.append(runId)
            return state
        }
        if let error = snapshot.attachError {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        quietPipe
        var fds: [Int32] = [0, 0]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        let daemonEnd = fds[1]
        let script = snapshot.script
        DispatchQueue.global().async { script(daemonEnd) }
        reply(FileHandle(fileDescriptor: fds[0], closeOnDealloc: true), nil)
    }

    func pauseRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, try! XPCEnvelope.encode(AviaryError(.invalidState, message: "No pause here.")))
    }

    func resumeLog(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(try? XPCEnvelope.encode(ResumeLogReply()), nil)
    }

    func stopRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let error = state.withLock { state -> AviaryError? in
            state.stopped.append(runId)
            return state.stopError
        }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
            return
        }
        let run = RunSummary(
            id: runId, projectId: "p", agentId: "claude-code", state: .interrupted, cwd: "/x",
            profile: "default")
        reply(try! XPCEnvelope.encode(run), nil)
    }

    func listRuns(filter: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let states =
            filter.isEmpty
            ? nil : (try! XPCEnvelope.decode(RunListRequest.self, from: filter)).states
        let runs = state.withLock { $0.runs }.filter { states?.contains($0.state) ?? true }
        reply(try! XPCEnvelope.encode(runs), nil)
    }

    func setKeepRunning(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let wanted = try! XPCEnvelope.decode(SetKeepRunningRequest.self, from: request)
        state.withLock { $0.kept.append(wanted) }
        let run = RunSummary(
            id: wanted.runId, projectId: "p", agentId: "claude-code", state: .running,
            cwd: "/p", profile: "default", keepRunning: wanted.on)
        reply(try! XPCEnvelope.encode(run), nil)
    }

    func setRunLabel(_ request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, try! XPCEnvelope.encode(AviaryError(.internal, message: "not used")))
    }

    func runResult(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        answer(state.withLock { $0.taskResult }, nil, reply)
    }

    func getRun(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let (known, silent, folder, notes, ending) = state.withLock {
            state -> (RunState?, Bool, String?, [String], Bool?) in
            state.getRunCalls += 1
            let waits = state.runningAnswers > 0
            if waits { state.runningAnswers -= 1 }
            return (
                waits ? .running : state.finalState, state.silentGetRun, state.outputFolder,
                state.notes,
                state.ending
            )
        }
        if silent { return }
        let fails = state.withLock { state in
            defer { state.failingGetRuns = max(0, state.failingGetRuns - 1) }
            return state.failingGetRuns > 0
        }
        if fails {
            reply(nil, unsupported())
            return
        }
        if state.withLock({ $0.unknownRuns.contains(runId) }) {
            reply(nil, try! XPCEnvelope.encode(AviaryError(.notFound, message: "No such run.")))
            return
        }
        let next = state.withLock { $0.states.isEmpty ? nil : $0.states.removeFirst() }
        guard let known = next ?? known else {
            reply(nil, unsupported())
            return
        }
        var run = RunSummary(
            id: runId, projectId: "p", agentId: "claude-code", state: known, cwd: "/x",
            profile: "default", outputFolder: folder, notes: notes, ending: ending)
        run.sift = state.withLock { $0.sift }
        run.interaction = state.withLock { $0.interaction }
        if known == .paused { run.pauseReason = state.withLock { $0.pauseReason } }
        reply(try! XPCEnvelope.encode(run), nil)
    }

    func listImages(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let images = state.withLock { $0.images }
        reply(try! XPCEnvelope.encode(ImageListReply(images: images, autoRebuild: true)), nil)
    }

    func imageStatus(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ImageRequest.self, from: request)
        let (status, error) = state.withLock { state -> (ImageStatusReply?, AviaryError?) in
            state.imageRequests.append(decoded)
            return (state.imageStatus, state.imageError)
        }
        answer(status, error, reply)
    }

    func buildImage(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(ImageRequest.self, from: request)
        let (started, error) = state.withLock { state -> (BuildStartReply?, AviaryError?) in
            state.imageRequests.append(decoded)
            let answer = state.buildStart
            if !state.laterBuildStarts.isEmpty {
                state.buildStart = state.laterBuildStarts.removeFirst()
            }
            return (answer, state.imageError)
        }
        answer(started, error, reply)
    }

    func buildBase(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let decoded = try! XPCEnvelope.decode(BuildBaseRequest.self, from: request)
        let (started, error) = state.withLock { state -> (BuildStartReply?, AviaryError?) in
            state.baseRequests.append(decoded)
            return (state.buildStart, state.imageError)
        }
        answer(started, error, reply)
    }

    func cancelBuild(buildId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let (build, error) = state.withLock { state -> (BuildSummary?, AviaryError?) in
            state.cancelled.append(buildId)
            var build = state.builds.first { $0.id == buildId }
            if state.cancelKeptForRun { build?.keptForRun = true }
            return (build, state.imageError)
        }
        answer(build, error, reply)
    }

    func listBuilds(filter: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let (builds, error) = state.withLock { ($0.builds, $0.imageError) }
        answer(builds, error, reply)
    }

    func readBuildLog(
        buildId: String, offset: Int, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let (log, ended, limit, error) = state.withLock {
            state -> (Data?, Bool, Int, AviaryError?) in
            state.logReads.append((buildId, offset))
            return (
                state.buildLogs[buildId], state.endedBuilds.contains(buildId),
                state.logChunkBytes, state.imageError
            )
        }
        guard let log else {
            reply(nil, try! XPCEnvelope.encode(AviaryError(.notFound, message: "no build")))
            return
        }
        let start = min(max(offset, 0), log.count)
        let end = min(start + limit, log.count)
        let chunk = BuildLogChunk(
            buildId: buildId, bytes: Data(log[start..<end]), nextOffset: end,
            ended: ended && end == log.count)
        answer(chunk, error, reply)
    }

    /// Replies with the error when there is one, else with the value, else "not used".
    private func answer<T: Encodable>(
        _ value: T?, _ error: AviaryError?, _ reply: @Sendable (Data?, Data?) -> Void
    ) {
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
        } else if let value {
            reply(try! XPCEnvelope.encode(value), nil)
        } else {
            reply(nil, unsupported())
        }
    }

    private func unsupported() -> Data {
        try! XPCEnvelope.encode(AviaryError(.internal, message: "not used"))
    }
}
