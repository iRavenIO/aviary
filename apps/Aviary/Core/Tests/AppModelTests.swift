import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryAppCore

// MARK: Fakes

final class FakeClient: DaemonClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _runs: [RunSummary] = []
    private var _images: [ImageSummary] = []
    private var _autoRebuild = true
    private var _fail: String?
    private var _helloCalls = 0
    private var _listRunsCalls = 0
    private var _stopped: [String] = []
    private var _onStop: (@Sendable () -> Void)?
    private var _labels: [String] = []
    private var _deleted: [String] = []
    private var _deleteForms: [Data?] = []
    private var _resumed: [String] = []
    private var _refusal: AviaryError?
    private var _refuseDelete: [String: AviaryError] = [:]
    private var _diskUse: [String: RunDiskUseReply] = [:]
    private var _diskUseCalls: [String] = []
    private var _baseBuildCalls: [String] = []
    private var _baseBuildReply: Result<BuildStartReply, AviaryError>?
    private var _buildLog: [String: BuildLogChunk] = [:]
    private var _baseBuilds: [BuildSummary] = []
    private var _onBuildBase: (@Sendable () async -> Void)?
    private var _onReadLog: (@Sendable (String, Int) -> Void)?
    private var _buildLogByOffset: [String: [Int: BuildLogChunk]] = [:]
    private var _helloError: AviaryError?
    private var _listError: AviaryError?
    private var _starting = false

    /// When set, `hello` throws it (a refused protocol version, for example).
    var helloError: AviaryError? {
        get { lock.withLock { _helloError } }
        set { lock.withLock { _helloError = newValue } }
    }
    /// When true, `hello` says the daemon is starting.
    var starting: Bool {
        get { lock.withLock { _starting } }
        set { lock.withLock { _starting = newValue } }
    }
    /// When set, `listRuns` alone throws it: a daemon that answers `hello` but fails after it.
    var listError: AviaryError? {
        get { lock.withLock { _listError } }
        set { lock.withLock { _listError = newValue } }
    }

    /// Runs inside `buildBase` before it answers: a test can hold the request there.
    var onBuildBase: (@Sendable () async -> Void)? {
        get { lock.withLock { _onBuildBase } }
        set { lock.withLock { _onBuildBase = newValue } }
    }
    /// Runs inside `readBuildLog` with the build id and offset.
    var onReadLog: (@Sendable (String, Int) -> Void)? {
        get { lock.withLock { _onReadLog } }
        set { lock.withLock { _onReadLog = newValue } }
    }
    /// The replies of `readBuildLog` by build id and offset, asked before `buildLog`.
    var buildLogByOffset: [String: [Int: BuildLogChunk]] {
        get { lock.withLock { _buildLogByOffset } }
        set { lock.withLock { _buildLogByOffset = newValue } }
    }

    /// The reply of `buildBase`: a build, a refusal, or nil for a refusal of this fake.
    var baseBuildReply: Result<BuildStartReply, AviaryError>? {
        get { lock.withLock { _baseBuildReply } }
        set { lock.withLock { _baseBuildReply = newValue } }
    }
    /// The agent ids `buildBase` was called with.
    var baseBuildCalls: [String] { lock.withLock { _baseBuildCalls } }
    /// The replies of `readBuildLog` by build id.
    var buildLog: [String: BuildLogChunk] {
        get { lock.withLock { _buildLog } }
        set { lock.withLock { _buildLog = newValue } }
    }
    /// The reply of `baseBuilds`, before its `activeOnly` filter.
    var baseBuilds: [BuildSummary] {
        get { lock.withLock { _baseBuilds } }
        set { lock.withLock { _baseBuilds = newValue } }
    }

    /// The replies of `runDiskUse` by run id; a run not in it is refused.
    var diskUse: [String: RunDiskUseReply] {
        get { lock.withLock { _diskUse } }
        set { lock.withLock { _diskUse = newValue } }
    }
    var diskUseCalls: [String] { lock.withLock { _diskUseCalls } }

    var runs: [RunSummary] {
        get { lock.withLock { _runs } }
        set { lock.withLock { _runs = newValue } }
    }
    var images: [ImageSummary] {
        get { lock.withLock { _images } }
        set { lock.withLock { _images = newValue } }
    }
    var fail: String? {
        get { lock.withLock { _fail } }
        set { lock.withLock { _fail = newValue } }
    }
    var helloCalls: Int { lock.withLock { _helloCalls } }
    var listRunsCalls: Int { lock.withLock { _listRunsCalls } }
    var stopped: [String] { lock.withLock { _stopped } }
    var labels: [String] { lock.withLock { _labels } }
    var deleted: [String] { lock.withLock { _deleted } }
    /// The authorisation forms the deletes carried, in order.
    var deleteForms: [Data?] { lock.withLock { _deleteForms } }
    var resumed: [String] { lock.withLock { _resumed } }
    /// When set, `deleteRun` and `resumeRun` throw it, as a daemon that refuses.
    var refusal: AviaryError? {
        get { lock.withLock { _refusal } }
        set { lock.withLock { _refusal = newValue } }
    }
    /// Run ids whose `deleteRun` throws the given error, the others succeed.
    var refuseDelete: [String: AviaryError] {
        get { lock.withLock { _refuseDelete } }
        set { lock.withLock { _refuseDelete = newValue } }
    }
    var onStop: (@Sendable () -> Void)? {
        get { lock.withLock { _onStop } }
        set { lock.withLock { _onStop = newValue } }
    }

    private func check() throws {
        if let text = fail { throw AviaryError(.internal, message: text) }
    }

    func hello() async throws -> DaemonInfo {
        lock.withLock { _helloCalls += 1 }
        try check()
        if let helloError { throw helloError }
        return DaemonInfo(
            protocolVersion: 1, daemonVersion: "0.6", starting: starting ? true : nil)
    }
    func listRuns() async throws -> [RunSummary] {
        lock.withLock { _listRunsCalls += 1 }
        try check()
        if let listError { throw listError }
        return runs
    }
    func listImages() async throws -> [ImageSummary] {
        try check()
        return images
    }
    /// The global `images.autoRebuild` the image list answers; true by default.
    var autoRebuild: Bool {
        get { lock.withLock { _autoRebuild } }
        set { lock.withLock { _autoRebuild = newValue } }
    }
    func imageList() async throws -> ImageListReply {
        try check()
        return ImageListReply(images: images, autoRebuild: autoRebuild)
    }
    func stopRun(_ runId: String) async throws -> RunSummary {
        try check()
        lock.withLock { _stopped.append(runId) }
        onStop?()
        return runs.first { $0.id == runId }!
    }
    func setRunLabel(runId: String, title: String?, pinned: Bool?) async throws -> RunSummary {
        try check()
        lock.withLock {
            _labels.append("\(runId)|\(title ?? "nil")|\(pinned.map(String.init) ?? "nil")")
        }
        var list = runs
        guard let i = list.firstIndex(where: { $0.id == runId }) else {
            throw AviaryError(.notFound, message: "no run")
        }
        if let title { list[i].title = title.isEmpty ? nil : title }
        if let pinned { list[i].pinned = pinned }
        runs = list
        return list[i]
    }
    func deleteRun(_ runId: String, authorization: Data?) async throws -> DeleteRunReply {
        lock.withLock { _deleteForms.append(authorization) }
        try check()
        if let refusal { throw refusal }
        if let only = refuseDelete[runId] { throw only }
        lock.withLock {
            _deleted.append(runId)
            _runs.removeAll { $0.id == runId }
        }
        return DeleteRunReply(runId: runId)
    }
    func runDiskUse(_ runId: String) async throws -> RunDiskUseReply {
        lock.withLock { _diskUseCalls.append(runId) }
        try check()
        guard let reply = diskUse[runId] else {
            throw AviaryError(.notFound, message: "No size for the run \(runId).")
        }
        return reply
    }
    /// What `signInWays` answers, by agent id; an agent not here is unknown.
    private var _signInWays: [String: SignInWaysReply] = [:]
    var signInWaysReplies: [String: SignInWaysReply] {
        get { lock.withLock { _signInWays } }
        set { lock.withLock { _signInWays = newValue } }
    }
    func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply {
        try check()
        guard let reply = signInWaysReplies[request.agentId] else {
            throw AviaryError(.notFound, message: "No such agent.")
        }
        return reply
    }
    func buildBase(agentId: String) async throws -> BuildStartReply {
        lock.withLock { _baseBuildCalls.append(agentId) }
        try check()
        await onBuildBase?()
        guard let reply = baseBuildReply else {
            throw AviaryError(.internal, message: "No base build in this fake.")
        }
        return try reply.get()
    }
    func readBuildLog(buildId: String, offset: Int) async throws -> BuildLogChunk {
        try check()
        onReadLog?(buildId, offset)
        if let chunk = buildLogByOffset[buildId]?[offset] { return chunk }
        guard let chunk = buildLog[buildId] else {
            throw AviaryError(.notFound, message: "No build with this id exists.")
        }
        return chunk
    }
    func baseBuilds(agentId: String, activeOnly: Bool) async throws -> [BuildSummary] {
        try check()
        return baseBuilds.filter { $0.agentId == agentId && (!activeOnly || !$0.hasEnded) }
    }
    func resumeRun(_ run: RunSummary) async throws -> String {
        try check()
        if let refusal { throw refusal }
        let id = run.id + "-resumed"
        lock.withLock {
            _resumed.append(run.id)
            var next = run
            next.id = id
            next.state = .running
            next.startedAt = (run.startedAt ?? 0) + 1000
            _runs.insert(next, at: 0)
        }
        return id
    }
}

actor FakeSupervisor: DaemonSupervising {
    var startError: Error?
    var startCalls = 0
    var shutdownCalls = 0
    var order: [String] = []

    func setStartError(_ e: Error?) { startError = e }
    /// What launchd says; `.notLoaded` makes the model give up at once, as before the retry.
    var job: DaemonJobStatus = .notLoaded
    func setJob(_ j: DaemonJobStatus) { job = j }
    /// How often the model asked launchd.
    var jobStatusCalls = 0
    func jobStatus() async -> DaemonJobStatus {
        jobStatusCalls += 1
        return job
    }

    func start() async throws {
        startCalls += 1
        order.append("start")
        if let startError { throw startError }
    }
    func shutdown() async throws {
        shutdownCalls += 1
        order.append("shutdown")
    }
}

func run(
    _ id: String, _ state: RunState, started: Int64? = nil, cwd: String = "/p/one",
    output: String? = nil
) -> RunSummary {
    RunSummary(
        id: id, projectId: "p", agentId: "claude-code", state: state, startedAt: started,
        cwd: cwd, profile: "default", outputFolder: output)
}

@MainActor
func makeModel(
    _ supervisor: FakeSupervisor = FakeSupervisor(), _ client: FakeClient = FakeClient(),
    sleep: @escaping @Sendable (TimeInterval) async -> Void = { _ in
        try? await Task.sleep(nanoseconds: 3_600_000_000_000)
    },
    exists: @escaping @Sendable (String) -> Bool = { _ in false },
    authorizer: any DeleteAuthorizing = FakeDeleteAuthorizer(),
    now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1000) }
) -> AppModel {
    let home = URL(fileURLWithPath: "/h", isDirectory: true)
    let roots = try! PreviewRoots(
        configRoot: URL(fileURLWithPath: "/h/.aviary-preview"),
        dataRoot: URL(fileURLWithPath: "/h/Library/Application Support/Aviary Preview"),
        home: home)
    return AppModel(
        supervisor: supervisor, client: client, roots: roots, home: home, appVersion: "1.2",
        diskFree: { 42 }, fileExists: exists, sleep: sleep,
        now: now, deleteAuthorizer: authorizer)
}

// MARK: A busy service

@MainActor
@Suite struct BusyServiceTests {
    static let timeout = AviaryError(.internal, message: LiveDaemonClient.timedOutText)

    @Test func aListThatTimesOutSaysBusyAndKeepsTheRuns() async {
        let client = FakeClient()
        client.runs = [run("r1", .running, started: 1)]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        client.listError = Self.timeout
        await model.refresh()
        #expect(model.busy)
        #expect(model.service.isRunning)
        #expect(model.runs.map(\.id) == ["r1"])
        client.listError = nil
        await model.refresh()
        #expect(!model.busy)
        await model.shutdown()
    }

    /// The client asks a read once more when it was late, and a write never.
    @Test func onlyTheSecondLateAnswerInARowIsAnError() async throws {
        func asked(late: Int, again: Bool) async -> (calls: Int, answer: String?) {
            let calls = Mutex(0)
            let answer = try? await LiveDaemonClient.askAgainWhenLate(again) {
                let call = calls.withLock { n -> Int in
                    n += 1
                    return n
                }
                if call <= late { throw CallTimedOut() }
                return "the runs"
            }
            return (calls.withLock { $0 }, answer)
        }
        for (late, again, calls, answered) in [
            (0, true, 1, true), (1, true, 2, true), (2, true, 2, false),
            (0, false, 1, true), (1, false, 1, false),
        ] {
            let got = await asked(late: late, again: again)
            #expect(got.calls == calls && (got.answer != nil) == answered)
        }
        await #expect(throws: AviaryError.self) {
            _ = try await LiveDaemonClient.askAgainWhenLate(true) { () -> String in
                throw AviaryError(.internal, message: "The database is locked.")
            }
        }
    }

    /// `hello` answered, so a list that times out on the first try is busy, not gone.
    @Test func aFirstListThatTimesOutIsNotGone() async {
        let client = FakeClient()
        client.listError = Self.timeout
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.busy)
        if case .unreachable = model.service { Issue.record("said not running") }
        await model.shutdown()
    }

    /// A broken connection is still "not running", whatever answered before.
    @Test func aRefusedCallIsNotCalledBusy() async {
        let client = FakeClient()
        client.listError = AviaryError(.internal, message: "The database is locked.")
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(!model.busy)
        #expect(!model.service.isRunning)
        await model.shutdown()
    }

    /// The list hangs for five minutes while `hello` answers: busy all along, never gone.
    @Test func aListThatHangsForMinutesStaysBusy() async {
        let client = FakeClient()
        client.runs = [run("r1", .running, started: 1)]
        let minutes = Mutex(0.0)
        let model = makeModel(
            FakeSupervisor(), client,
            now: { Date(timeIntervalSince1970: 1000 + minutes.withLock { $0 } * 60) })
        await model.start()
        client.listError = Self.timeout
        for _ in 0..<5 {
            minutes.withLock { $0 += 1 }
            await model.refresh()
            #expect(model.busy)
            #expect(model.service.isRunning)
        }
        #expect(model.runs.map(\.id) == ["r1"])
        await model.shutdown()
    }

    /// A read that starts after a write does not join one opened before it.
    @Test func aReadAfterAWriteAsksAgain() async throws {
        let reads = OpenReads()
        let calls = Counter()
        let call: @Sendable () async throws -> Int = {
            let number = await calls.next()
            if number == 0 { try await Task.sleep(for: .milliseconds(500)) }
            return number
        }
        let before = Task { try await reads.shared("listRuns", call) }
        while calls.peek == 0 { await Task.yield() }
        reads.forget()
        #expect(try await reads.shared("listRuns", call) == 1)
        #expect(try await before.value == 0)
    }

    @Test func aSecondReadOfOneKindWaitsForTheFirst() async throws {
        let reads = OpenReads()
        let calls = Counter()
        let call: @Sendable () async throws -> Int = {
            await calls.bump()
            try await Task.sleep(for: .milliseconds(200))
            return 1
        }
        async let first = reads.shared("a", call)
        async let second = reads.shared("a", call)
        #expect(try await first + second == 2)
        #expect(calls.peek == 1)
    }
}

// MARK: Tests

@MainActor
@Suite struct AppModelTests {
    @Test func newestRunIdAndLabels() async {
        let client = FakeClient()
        client.runs = [run("r1", .completed, started: 5), run("r2", .running, started: 9)]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.newestRunId == "r2")
        await model.rename("r1", to: "  Docs  ")
        await model.setPinned("r1", true)
        await model.rename("r1", to: "   ")
        #expect(client.labels == ["r1|Docs|nil", "r1|nil|true", "r1||nil"])
        #expect(model.runs.first { $0.id == "r1" }?.title == nil)
        #expect(model.runs.first { $0.id == "r1" }?.pinned == true)
        #expect(model.actionError == nil)
        await model.shutdown()
    }

    @Test func labelFailureShowsError() async {
        let client = FakeClient()
        client.runs = [run("r1", .running, started: 5)]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        await model.rename("nope", to: "x")
        #expect(model.actionError != nil)
        await model.shutdown()
    }

    @Test func startReachesRunningAndLoadsData() async {
        let client = FakeClient()
        client.runs = [run("r1", .running, started: 5)]
        client.images = [
            ImageSummary(kind: .base, agentId: "claude-code", version: 1, status: .ready)
        ]
        let model = makeModel(FakeSupervisor(), client)
        #expect(model.service == .starting)
        await model.start()
        #expect(model.service == .running(daemonVersion: "0.6", protocolVersion: 1))
        #expect(model.daemonInfo?.daemonVersion == "0.6")
        #expect(model.activeRunCount == 1)
        #expect(model.baseImage?.status == .ready)
        #expect(model.freeDiskBytes == 42)
        await model.shutdown()
    }

    @Test func startFailureIsUnreachableWithMessage() async {
        let supervisor = FakeSupervisor()
        await supervisor.setStartError(SupervisorError.daemonDidNotAnswer)
        let model = makeModel(supervisor)
        await model.start()
        #expect(model.service == .unreachable("The background service did not answer in time."))
        await model.shutdown()
    }

    @Test func aStartingDaemonShowsTheStartingLineAndMakesNoOtherCall() async {
        let client = FakeClient()
        client.starting = true
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.service == .starting)
        #expect(model.daemonRecovering)
        #expect(model.serviceAwayReason == DaemonInfo.startingText)
        #expect(client.listRunsCalls == 0)
        client.starting = false
        await model.refresh()
        #expect(model.service.isRunning)
        #expect(!model.daemonRecovering)
        await model.shutdown()
    }

    @Test func failedPollGivesUnreachableAndNextGoodPollRecovers() async {
        let client = FakeClient()
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.service.isRunning)
        client.fail = "no daemon"
        await model.refresh()
        #expect(model.service == .unreachable("no daemon"))
        client.fail = nil
        await model.refresh()
        #expect(model.service.isRunning)
        await model.shutdown()
    }

    @Test func refusedRootsStartUnreachableAndRegisterNothing() async {
        let client = FakeClient()
        let model = AppModel(
            supervisor: nil, client: client, roots: nil, home: URL(fileURLWithPath: "/h"),
            appVersion: "1", startupFailure: "refused")
        await model.start()
        await model.refresh()
        #expect(model.service == .unreachable("refused"))
        #expect(client.helloCalls == 0)
    }

    @Test func activeCountCountsLiveStatesOnly() async {
        let client = FakeClient()
        client.runs = [
            run("a", .queued), run("b", .starting), run("c", .running), run("d", .paused),
            run("e", .completed), run("f", .failed), run("g", .interrupted),
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.activeRunCount == 4)
        #expect(model.activeRuns.first?.id == "d")
        await model.shutdown()
    }

    @Test func filterAndSearch() async {
        let client = FakeClient()
        client.runs = [
            run("r-aaa", .running, started: 3, cwd: "/Users/x/Alpha"),
            run("r-bbb", .completed, started: 2, cwd: "/Users/x/beta"),
            run("r-ccc", .failed, started: 1, cwd: "/Users/x/alpha2"),
            run("r-ddd", .interrupted, started: 4, cwd: "/Users/x/gamma"),
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(model.visibleRuns.map(\.id) == ["r-ddd", "r-aaa", "r-bbb", "r-ccc"])
        model.filter = .active
        #expect(model.visibleRuns.map(\.id) == ["r-aaa"])
        model.filter = .completed
        #expect(model.visibleRuns.map(\.id) == ["r-bbb"])
        model.filter = .failed
        #expect(model.visibleRuns.map(\.id) == ["r-ddd", "r-ccc"])
        model.filter = .all
        model.searchText = "ALPHA"
        #expect(model.visibleRuns.map(\.id) == ["r-aaa", "r-ccc"])
        model.searchText = "r-bb"
        #expect(model.visibleRuns.map(\.id) == ["r-bbb"])
        model.searchText = "  "
        #expect(model.visibleRuns.count == 4)
        model.filter = .failed
        model.searchText = "alpha"
        #expect(model.visibleRuns.map(\.id) == ["r-ccc"])
        await model.shutdown()
    }

    @Test func stopCallsDaemonThenRefreshes() async {
        let client = FakeClient()
        client.runs = [run("r1", .running, started: 1)]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        let before = client.listRunsCalls
        client.onStop = { [client] in client.runs = [run("r1", .failed, started: 1)] }
        await model.stop(run: "r1")
        #expect(client.stopped == ["r1"])
        #expect(client.listRunsCalls == before + 1)
        #expect(model.activeRunCount == 0)
        #expect(model.actionError == nil)
        await model.shutdown()
    }

    @Test func pollingRunsOnTheClockAndStopsOnShutdown() async {
        let client = FakeClient()
        let supervisor = FakeSupervisor()
        let ticks = Counter()
        let model = makeModel(
            supervisor, client,
            sleep: { _ in
                if await ticks.next() < 4 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(nanoseconds: 3_600_000_000_000)
                }
            })
        await model.start()
        for _ in 0..<200 where client.listRunsCalls < 4 { await Task.yield() }
        #expect(client.listRunsCalls >= 4)
        await model.shutdown()
        let after = client.listRunsCalls
        for _ in 0..<20 { await Task.yield() }
        #expect(client.listRunsCalls == after)
        #expect(await supervisor.shutdownCalls == 1)
    }

    @Test func shutdownBootsOutWhileAPollIsStuck() async {
        let client = StuckClient()
        let supervisor = FakeSupervisor()
        let home = URL(fileURLWithPath: "/h")
        let model = AppModel(
            supervisor: supervisor, client: client, roots: nil, home: home, appVersion: "1")
        let poll = Task { await model.start() }
        for _ in 0..<50 { await Task.yield() }
        await model.shutdown()
        #expect(await supervisor.shutdownCalls == 1)
        client.release()
        await poll.value
    }

    @Test func configFileFlagFollowsTheFileSystem() async {
        let flag = Counter()
        let model = makeModel(exists: { _ in flag.peek > 0 })
        #expect(model.configFilePath == "/h/.aviary-preview/config.yaml")
        #expect(!model.configFileExists)
        await flag.bump()
        await model.refresh()
        // The supervisor never started, so refresh is allowed; the flag is read again.
        #expect(model.configFileExists)
        #expect(model.displayCommand == "~/.aviary-preview/bin/aviary run")
        #expect(model.dataFolderPath == "/h/Library/Application Support/Aviary Preview")
    }

    @Test func serviceStatesCompare() {
        #expect(ServiceState.starting != .building)
        #expect(!ServiceState.unreachable("x").isRunning)
    }

    @Test func theChosenAgentsBaseLineIsTheOneFollowed() async {
        let client = FakeClient()
        client.images = [
            ImageSummary(kind: .base, agentId: "claude-code", version: 2, status: .ready)
        ]
        let model = makeModel(FakeSupervisor(), client)
        await model.start()
        #expect(AppModel.baseFallbackAgent == SetupModel.agentId)
        #expect(model.agentId == SetupModel.agentId)
        #expect(model.baseImage?.agentId == "claude-code")
        #expect(model.baseAgentId == "claude-code")
        // Codex chosen with no Codex row: no base image yet, and a build is for Codex.
        model.agentId = "codex"
        #expect(model.baseImage == nil)
        #expect(model.baseAgentId == "codex")
        await model.shutdown()
        client.images.append(
            ImageSummary(kind: .base, agentId: "codex", version: 1, status: .building))
        let again = makeModel(FakeSupervisor(), client)
        again.agentId = "codex"
        await again.start()
        #expect(again.baseImage?.agentId == "codex")
        #expect(again.baseImage?.status == .building)
        await again.shutdown()
    }
}

actor Seen {
    var value: ServiceState?
    func set(_ s: ServiceState) { value = s }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var peek: Int { lock.withLock { n } }
    func next() async -> Int {
        lock.withLock {
            defer { n += 1 }
            return n
        }
    }
    func bump() async { lock.withLock { n += 1 } }
}

/// A client whose `hello` never answers until released.
final class StuckClient: DaemonClient, @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    func release() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { waiter = nil }
            return waiter
        }
        w?.resume()
    }
    func hello() async throws -> DaemonInfo {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                waiter = c
                return false
            }
            if resumeNow { c.resume() }
        }
        throw AviaryError(.internal, message: "late")
    }
    func listRuns() async throws -> [RunSummary] { [] }
    func listImages() async throws -> [ImageSummary] { [] }
    func stopRun(_ runId: String) async throws -> RunSummary {
        throw AviaryError(.notFound, message: "x")
    }
}
