import AviaryChanges
import AviaryGateway
import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryTestSupport
import AviaryVM
import AviaryWorkspace
import Foundation
import Synchronization

@testable import AviaryRuns

// The fakes of the run coordinator's parts. The fake VM host and the fake workspaces work on a
// temporary folder, so a test can check that no VM folder and no share folder is left.

final class CallLog: Sendable {
    private let lines = Mutex<[String]>([])
    func add(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
    func has(_ line: String) -> Bool { all.contains(line) }
    func count(_ line: String) -> Int { all.filter { $0 == line }.count }
    func index(of line: String) -> Int? { all.firstIndex(of: line) }
}

// MARK: Records

final class FakeRecords: RunRecords, Sendable {
    struct State {
        var runs: [RunID: Run] = [:]
        var failure: [RunID: String] = [:]
        var history: [RunID: [RunState]] = [:]
        var images: [RunID: RunImage] = [:]
    }
    private let state = Mutex(State())
    private let log: CallLog
    /// Runs whose `move` fails.
    let failMove = Mutex<Set<RunID>>([])
    /// Every state a `move` asked for, whether or not it was allowed.
    let asked = Mutex<[RunState]>([])

    /// The host events recorded, by name, in order.
    let hostEvents = Mutex<[String]>([])
    /// The host events recorded, by summary, in order.
    let hostSummaries = Mutex<[String]>([])

    /// The daemon's notices recorded, in order (tier 2: the permission mode).
    let hostNotices = Mutex<[RunHostNotice]>([])

    init(log: CallLog) { self.log = log }

    /// Who was named for each move and host event, in order: `running person`, `wake system`,
    /// `completed nobody` (`docs/record-contract.md`, section 5).
    let actors = Mutex<[String]>([])
    private func note(_ what: String, _ actor: EventActor?) {
        actors.withLock { $0.append(what + " " + (actor?.kind.rawValue ?? "nobody")) }
    }
    func move(
        _ id: RunID, to state: RunState, startedAt: EpochMicroseconds?,
        endedAt: EpochMicroseconds?, actor: EventActor?
    ) async throws(AviaryError) {
        note(state.rawValue, actor)
        try await move(id, to: state, startedAt: startedAt, endedAt: endedAt)
    }
    func moveToEnd(
        _ id: RunID, _ state: RunState, endedAt: EpochMicroseconds, task: RunTaskEnd?,
        actor: EventActor?
    ) async throws(AviaryError) {
        note(state.rawValue, actor)
        try await moveToEnd(id, state, endedAt: endedAt, task: task)
    }
    func recordHostEvent(_ id: RunID, _ event: RunHostEvent, actor: EventActor?) async {
        note(event.name, actor)
        await recordHostEvent(id, event)
    }

    func recordHostNotice(_ id: RunID, _ notice: RunHostNotice) async {
        hostNotices.withLock { $0.append(notice) }
        if let mode = notice.liveMode { try? await setLiveMode(id, mode) }
    }

    func setLiveMode(_ id: RunID, _ mode: String) async throws(AviaryError) {
        state.withLock {
            var members: [String: RecordJSON] = [:]
            if case .object(let old)? = $0.runs[id]?.stats { members = old }
            members[KeptRunLimits.modeMember] = .string(mode)
            $0.runs[id]?.stats = .object(members)
        }
    }

    /// Sift's sums written, one entry per write. `failSift` makes every write fail.
    let siftWrites = Mutex<[[SiftRuleSum]]>([])
    let failSift = Mutex(false)
    /// While true, a write waits (a slow disk). `siftInFlight` counts the writes under way and
    /// `siftMostInFlight` the most at once.
    let siftBlock = Mutex(false)
    let siftInFlight = Mutex(0)
    let siftMostInFlight = Mutex(0)

    func addSiftSums(_ id: RunID, _ sums: [SiftRuleSum]) async throws(AviaryError) {
        let now = siftInFlight.withLock {
            $0 += 1
            return $0
        }
        siftMostInFlight.withLock { $0 = max($0, now) }
        defer { siftInFlight.withLock { $0 -= 1 } }
        while siftBlock.withLock({ $0 }) { await steadyPause(.milliseconds(5)) }
        if failSift.withLock({ $0 }) { throw AviaryError(.internal, message: "The disk is full.") }
        siftWrites.withLock { $0.append(sums) }
    }

    func siftSums(_ id: RunID) async throws(AviaryError) -> [SiftRuleSum] {
        var byRule: [String: SiftRuleSum] = [:]
        for sum in siftWrites.withLock({ $0 }).joined() {
            byRule[sum.rule] = byRule[sum.rule].map { $0.adding(sum) } ?? sum
        }
        return byRule.values.sorted { $0.rule < $1.rule }
    }

    /// The browser steps recorded, as the events the live store writes.
    let browserEvents = Mutex<[Event]>([])

    func recordBrowserStep(_ id: RunID, _ step: BrowserStep) async {
        guard let event = step.event(runId: id, at: 1) else { return }
        browserEvents.withLock { $0.append(event) }
    }

    /// The browser gaps recorded, by reason.
    let browserGaps = Mutex<[String]>([])

    func recordBrowserGap(_ id: RunID, reason: String) async {
        browserGaps.withLock { $0.append(reason) }
    }

    func recordHostEvent(_ id: RunID, _ event: RunHostEvent) async {
        hostEvents.withLock { $0.append(event.name) }
        hostSummaries.withLock { $0.append(event.summary) }
        log.add("records.host.\(event.name)")
    }

    /// The notices of a changed Mac copy, in order.
    let portStates = Mutex<[PortForwardState]>([])
    func recordPortForwardState(_ id: RunID, _ state: PortForwardState) async {
        portStates.withLock { $0.append(state) }
        log.add("records.port.\(state.state.rawValue)")
    }
    let macCopyChanges = Mutex<[MacCopyChange]>([])

    func recordMacCopyChange(_ id: RunID, _ change: MacCopyChange) async {
        macCopyChanges.withLock { $0.append(change) }
        log.add("records.macCopy")
    }

    func run(_ id: RunID) -> Run? { state.withLock { $0.runs[id] } }
    func failure(_ id: RunID) -> String? { state.withLock { $0.failure[id] } }
    func history(_ id: RunID) -> [RunState] { state.withLock { $0.history[id] ?? [] } }
    func image(_ id: RunID) -> RunImage? { state.withLock { $0.images[id] } }
    var runs: [Run] { state.withLock { Array($0.runs.values) } }

    func insert(_ run: Run) async throws(AviaryError) {
        log.add("records.insert")
        state.withLock {
            $0.runs[run.id] = run
            $0.history[run.id] = [run.state]
        }
    }

    func move(
        _ id: RunID, to next: RunState, startedAt: EpochMicroseconds?, endedAt: EpochMicroseconds?
    ) async throws(AviaryError) {
        if failMove.withLock({ $0.contains(id) }) {
            throw AviaryError(.internal, message: "The run records could not be written.")
        }
        asked.withLock { $0.append(next) }
        let allowed = state.withLock { state -> Bool in
            guard var run = state.runs[id],
                run.state.canMove(to: next)
            else { return false }
            run.state = next
            run.startedAt = startedAt ?? run.startedAt
            run.endedAt = endedAt ?? run.endedAt
            state.runs[id] = run
            state.history[id, default: []].append(next)
            return true
        }
        guard allowed else {
            throw AviaryError(.invalidState, message: "The run cannot move to \(next.rawValue).")
        }
        log.add("records.\(next.rawValue)")
    }

    func setVM(_ id: RunID, vm: VMID) async throws(AviaryError) {
        log.add("records.setVM")
        state.withLock { $0.runs[id]?.vmId = vm }
    }

    func setImage(_ id: RunID, image: RunImage) async throws(AviaryError) {
        log.add("records.setImage")
        state.withLock {
            $0.images[id] = image
            $0.runs[id]?.imageId = image.id
            $0.runs[id]?.imageVersion = image.version
            $0.runs[id]?.imageDigest = image.digest
        }
    }

    func setExit(_ id: RunID, code: Int, endedAt: EpochMicroseconds) async throws(AviaryError) {
        log.add("records.setExit")
        state.withLock { $0.runs[id]?.exitCode = code }
    }

    /// The results, with whether each asked for a row in the trace.
    let results = Mutex<[(id: RunID, result: RunResult, inTimeline: Bool)]>([])
    /// How many of the next writes of a run's end fail.
    let failEnds = Mutex(0)
    /// Each try to write a run's end: whether it had the task's result with it.
    let endTries = Mutex<[Bool]>([])
    /// Called at each of these tries, before it is made.
    let onEndTry = Mutex<(@Sendable (RunID) async -> Void)?>(nil)
    func moveToEnd(
        _ id: RunID, _ state: RunState, endedAt: EpochMicroseconds, task: RunTaskEnd?
    ) async throws(AviaryError) {
        endTries.withLock { $0.append(task != nil) }
        await onEndTry.withLock { $0 }?(id)
        let fails = failEnds.withLock { left in
            defer { left = max(0, left - 1) }
            return left > 0
        }
        if fails { throw AviaryError(.internal, message: "The disk is full.") }
        if let task, !failMove.withLock({ $0.contains(id) }) {
            log.add("records.result")
            results.withLock { $0.append((id, task.result, task.inTimeline)) }
        }
        try await move(id, to: state, startedAt: nil, endedAt: endedAt)
    }

    func recordTimeLimit(_ id: RunID, minutes: Int) async {
        log.add("records.timeLimit \(minutes)")
    }

    func recordModelCallLimit(_ id: RunID, calls: Int) async {
        log.add("records.modelCallLimit \(calls)")
    }

    func recordModelGatewayCeiling(_ id: RunID, of: String) async {
        log.add("records.modelGatewayCeiling \(of)")
    }

    func setFailure(_ id: RunID, reason: String) async throws(AviaryError) {
        state.withLock { $0.failure[id] = reason }
    }

    func touchProject(_ id: String, at time: EpochMicroseconds) async throws(AviaryError) {}

    func storedRun(_ id: RunID) async throws(AviaryError) -> Run? { run(id) }

    func setAgentSession(_ id: RunID, sessionId: String) async throws(AviaryError) {
        state.withLock { $0.runs[id]?.agentSessionId = sessionId }
    }

    func hasNewerRun(than run: Run) async throws(AviaryError) -> Bool {
        state.withLock { state in
            state.runs.values.contains {
                $0.projectId == run.projectId && $0.agentId == run.agentId
                    && $0.id.rawValue > run.id.rawValue
            }
        }
    }

    func resumes(of id: RunID) async throws(AviaryError) -> [Run] {
        state.withLock { state in
            state.runs.values.filter { $0.resumeOf == id.rawValue }.sorted {
                $0.id.rawValue < $1.id.rawValue
            }
        }
    }

    func keptRuns() async throws(AviaryError) -> [Run] {
        runs.filter(\.keepRunning).sorted { $0.id.rawValue < $1.id.rawValue }
    }

    func setRestarts(
        _ id: RunID, count: Int, windowStart: EpochMicroseconds
    ) async throws(AviaryError) {
        state.withLock {
            $0.runs[id]?.restartCount = count
            $0.runs[id]?.restartWindowStart = windowStart
        }
    }

    func setDiskKept(_ id: RunID, _ kept: Bool) async throws(AviaryError) {
        log.add("records.diskKept.\(kept)")
        state.withLock { $0.runs[id]?.vmDiskKept = kept }
    }

    func setKeepRunning(_ id: RunID, on: Bool, rule: RestartRule?) async throws(AviaryError) {
        state.withLock {
            $0.runs[id]?.keepRunning = on
            if let rule { $0.runs[id]?.restartRule = rule.rawValue }
        }
    }

    func clearKept(_ id: RunID) async throws(AviaryError) {
        state.withLock {
            $0.runs[id]?.keepRunning = false
            $0.runs[id]?.vmDiskKept = false
        }
    }

    /// Runs just before the mark moves, for what the person does at that moment.
    let beforeMove = Mutex<(@Sendable (RunID, RunID) async -> Void)?>(nil)

    func moveKept(from old: RunID, to new: RunID) async throws(AviaryError) {
        if let act = beforeMove.withLock({ $0 }) { await act(old, new) }
        log.add("records.moveKept")
        let moved = state.withLock { state -> Bool in
            guard let source = state.runs[old], source.keepRunning else { return false }
            state.runs[new]?.keepRunning = true
            state.runs[new]?.restartRule = source.restartRule
            state.runs[new]?.restartCount = source.restartCount
            state.runs[new]?.restartWindowStart = source.restartWindowStart
            state.runs[old]?.keepRunning = false
            return true
        }
        guard moved else {
            throw AviaryError(.invalidState, message: "The run is no longer kept running.")
        }
    }

    func stoppedVMs(of id: RunID) async throws(AviaryError) -> [VMID] {
        run(id)?.vmId.map { [$0] } ?? []
    }

    /// The restart events, each with its run.
    let restarts = Mutex<[String]>([])
    func recordRestart(_ id: RunID, _ text: String) async {
        restarts.withLock { $0.append("\(id.rawValue): \(text)") }
    }

    func forget(_ id: RunID) { state.withLock { $0.runs[id] = nil } }

    func activeRuns() async throws(AviaryError) -> [Run] {
        state.withLock {
            $0.runs.values.filter { [.queued, .starting, .running, .paused].contains($0.state) }
        }
    }

    /// Puts a run into the table as a dead daemon left it.
    func seed(_ run: Run) { state.withLock { $0.runs[run.id] = run } }
}

// MARK: Simple parts

struct FakeProjects: RunProjectResolving {
    let path: String
    var log: CallLog?
    var volumeID: @Sendable () -> UInt64 = { 1 }
    func project(forFolder startingFolder: String) async throws(AviaryError) -> ProjectRecord {
        log?.add("projects.create")
        // A folder under the standard test project is its own project, so a Desktop run (whose
        // roots are elsewhere) and a Direct run can both be started in one world.
        if startingFolder.hasPrefix("/Users/test/proj") && path != "/Users/test/proj" {
            return ProjectRecord(
                id: "proj-direct", path: "/Users/test/proj", name: "proj", volumeID: 2, fileID: 2)
        }
        return ProjectRecord(
            id: "proj-abc123", path: path, name: "proj", volumeID: volumeID(), fileID: 1)
    }
}

final class FakeConfig: RunConfigResolving, Sendable {
    private let state = Mutex((config: FrozenRunConfig(configHash: "hash-1"), calls: 0))
    var calls: Int { state.withLock { $0.calls } }
    func set(_ config: FrozenRunConfig) { state.withLock { $0.config = config } }
    func resolve(
        _ request: StartRunRequest, projectFolder: String
    ) async throws(AviaryError) -> FrozenRunConfig {
        state.withLock {
            $0.calls += 1
            var config = $0.config
            if let mode = request.networkMode { config.networkMode = mode }
            return config
        }
    }

    /// When true a policy forces Allow all, so the pin below does not hold.
    let forcesSkip = Mutex(false)

    /// Holds the one pin a restart sets by itself; the real resolver holds them all.
    func resolve(
        _ request: StartRunRequest, projectFolder: String, pins: [KeptRunPin]
    ) async throws(AviaryError) -> FrozenRunConfig {
        var config = try await resolve(request, projectFolder: projectFolder)
        for pin in pins {
            guard pin.path == ["run", "agent", "skipPermissions"], pin.isLimit else {
                throw AviaryError(.invalidState, message: "This fake cannot hold the value.")
            }
            if !forcesSkip.withLock({ $0 }) { config.skipPermissions = pin.value == .bool(true) }
        }
        return config
    }
}

struct FakeAgents: RunAgentCatalog {
    var persist: [String] = []
    var credentials: [RunAgentCredential] = []
    var resumeArgs: [String]?
    var continueArgs: [String]?
    var modelOptions: AgentModelOptions = .none
    var context: AgentDefinition.Context?
    /// Which shipped definition gives the files and hooks, and the name a note says.
    var definitionId = "claude-code"
    var displayName = "Claude Code"
    /// The definition's `launch.promptArgs`.
    var promptArgs: [String]?
    /// The definition's `launch.headless`.
    var headless: AgentDefinition.Launch.Headless?
    /// The definition's `guidePath`; Claude Code's by default.
    var guidePath: String? = "/etc/claude-code/CLAUDE.md"
    /// The hook sets' JSON objects by set name.
    var hookSets: [String: Data] = [:]
    /// The definition's own network rules.
    var rules: @Sendable () -> [GatewayRule] = { [] }
    func hookSet(agentId: String, set: String) throws(AviaryError) -> Data {
        guard let data = hookSets[set] else {
            throw AviaryError(.notFound, message: "no hook set \(set)")
        }
        return data
    }
    func launch(agentId: String) throws(AviaryError) -> RunAgentLaunch {
        var launch = RunAgentLaunch(
            displayName: displayName, argv: ["claude"], environment: ["AGENT_VAR": "1"],
            persist: persist, credentials: credentials,
            skipPermissionsArgs: ["--dangerously-skip-permissions"],
            resumeArgs: resumeArgs, continueArgs: continueArgs, modelOptions: modelOptions,
            context: context, sessions: .claudeProjects, promptArgs: promptArgs,
            guidePath: guidePath,
            headless: headless, files: ShippedAgents.files(definitionId),
            hooks: ShippedAgents.hooks(definitionId),
            defaultEnvironment: ShippedAgents.definition(definitionId)?.launch?.environment ?? [:])
        launch.rules = rules()
        return launch
    }
}

final class FakeImages: RunImageSource, Sendable {
    static let image = RunImage(
        id: .golden(ImageID(generator: ULIDGenerator())), version: 4, digest: "sha256:abcd",
        disk: URL(fileURLWithPath: "/nonexistent/disk.raw"))

    private let state = Mutex<RunImageDecision>(.boot(FakeImages.image, warning: nil))
    private let log: CallLog
    /// The settings each call got, in order.
    let chooseSettings = Mutex<[RunImageSettings]>([])
    let buildSettings = Mutex<[RunImageSettings]>([])
    /// When true, `buildAndWait` waits until it is cancelled.
    let blockBuild = Mutex(false)

    init(log: CallLog) { self.log = log }

    func decide(_ decision: RunImageDecision) { state.withLock { $0 = decision } }

    /// Decisions `choose` gives first, one per call, before `decide`'s.
    let firstDecisions = Mutex<[RunImageDecision]>([])
    /// A pause in `choose`, so a test can let another start run in between (an awaited step
    /// after a resume's check and before its run is stored).
    let chooseDelay = Mutex<Duration?>(nil)
    /// The images `isUsable` says are gone.
    let gone = Mutex<Set<String>>([])

    func isUsable(_ image: RunImage) async -> Bool {
        !gone.withLock { $0.contains(image.id.rawValue) }
    }

    /// The images that are still there, for a run that goes on from its disk.
    let kept = Mutex<[RunImage]>([FakeImages.image])
    func stored(_ id: AnyImageID) async -> RunImage? {
        kept.withLock { $0.first { $0.id == id } }
    }

    func choose(
        projectId: String, agentId: String, settings: RunImageSettings
    ) async throws(AviaryError) -> RunImageDecision {
        log.add("images.choose")
        chooseSettings.withLock { $0.append(settings) }
        if let delay = chooseDelay.withLock({ $0 }) { try? await Task.sleep(for: delay) }
        if let first = firstDecisions.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
            return first
        }
        return state.withLock { $0 }
    }

    func buildAndWait(
        projectId: String, agentId: String, settings: RunImageSettings, startBuild: Bool,
        progress: @escaping @Sendable (String) -> Void
    ) async throws(AviaryError) -> RunImage {
        log.add("images.build")
        buildSettings.withLock { $0.append(settings) }
        progress("building")
        if blockBuild.withLock({ $0 }) {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            throw AviaryError(.invalidState, message: "The wait for the image ended.")
        }
        return Self.image
    }
}

// MARK: Channels

/// What the fake guest does when the host talks to it.
struct GuestScript: Sendable {
    enum Answer: Sendable {
        case ready, silent
        case status(String)
        case exitedFirst, readyTwice
    }
    var helloAtOnce = true
    var answer = Answer.ready
    var exitOnTerm = true
    /// The answer to a restore, sent after its end frame or an abort frame. Nil: no answer.
    var restoreAnswer: String? = AgentStateStatus.restored
    /// The restore's write of this frame (0 is the first) fails, as a broken connection does.
    /// The guest's `restoreAnswer` comes a moment later.
    var restoreBreakAt: Int?
    /// The guest answers `restoreAnswer` when this frame comes; that write then waits until the
    /// daemon closes the channel and fails, as a writer still sending does.
    var restoreEarlyAt: Int?
    /// Sent when the daemon closes the bulk channel of a restore (a guest that answers what
    /// the close did).
    var restoreAnswerOnClose: String?
    /// Runs when the bulk channel opens toward the guest.
    var onOpenRestore: (@Sendable () -> Void)?
    /// The frames of a save, sent at `collectState`, then the channel closes.
    var collectFrames: [BulkFrame] = []
    /// The answer to a save. Nil: no answer, and the channel stays open.
    var collectAnswer: String? = AgentStateStatus.collected
    /// Makes `openBulk` throw.
    var failOpenBulk = false
    /// The guest's answers to a `contextList` or `contextRead`, posted at once. Nil: no answer.
    var context: (@Sendable (HostControlMessage) -> [GuestControlMessage])?
}

final class FakeChannels: RunGuestChannels, Sendable {
    struct State {
        var waiters: [UUID: CheckedContinuation<Result<GuestHello, AviaryError>, Never>] = [:]
        var cancelled: Set<UUID> = []
        var helloSaid = false
        var closed = false
        var sent: [HostControlMessage] = []
        var bulk: GuestBulkDirection?
        var bulkOpens: [GuestBulkDirection] = []
        var written: [BulkFrame] = []
        var restoreFrames = 0
        var toRead: [BulkFrame] = []
        var readEnded = false
        var reader: CheckedContinuation<Void, Never>?
    }
    let inbound: AsyncStream<GuestControlMessage>
    private let continuation: AsyncStream<GuestControlMessage>.Continuation
    private let state = Mutex(State())
    private let log: CallLog
    private let script: GuestScript
    /// Makes `send` of this message type throw.
    let failSend = Mutex<String?>(nil)
    /// The terminal frames sent to the guest.
    let terminalFrames = Mutex<[TerminalFrame]>([])
    /// The guest protocol `openShell` answers as; below 3 it refuses.
    let shellProtocol = Mutex(GuestProtocol.current)
    /// The guest's ends of the shells opened, in order. The test closes them.
    let shellGuests = Mutex<[Int32]>([])
    /// The guest's ends of the SSH connections opened, in order. The test closes them.
    let sshGuests = Mutex<[Int32]>([])
    /// The guest's ends of the browser connections opened, in order. The test closes them.
    let browserGuests = Mutex<[Int32]>([])
    /// Whether the guest listens on port 1016. Off by default, so other tests open nothing.
    let browserListening = Mutex(false)
    /// How long `openBrowser` takes, for a run that ends during the open.
    let browserOpenDelay = Mutex<Duration?>(nil)

    static let hello = GuestHello(
        protocolNumber: 1, guestVersion: "test", os: "Linux", bootTime: 0, imageId: "")
    /// The protocol number this guest's hello carries (checked for volumes).
    let helloProtocol = Mutex(1)
    private var helloNow: GuestHello {
        GuestHello(
            protocolNumber: helloProtocol.withLock { $0 }, guestVersion: "test", os: "Linux",
            bootTime: 0, imageId: "")
    }

    init(log: CallLog, script: GuestScript) {
        self.log = log
        self.script = script
        (inbound, continuation) = AsyncStream.makeStream(of: GuestControlMessage.self)
        if script.helloAtOnce { sayHello() }
    }

    var sent: [HostControlMessage] { state.withLock { $0.sent } }

    func post(_ message: GuestControlMessage) { continuation.yield(message) }

    func sayHello() {
        let waiting = state.withLock {
            state -> [CheckedContinuation<Result<GuestHello, AviaryError>, Never>] in
            state.helloSaid = true
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiting { waiter.resume(returning: .success(helloNow)) }
    }

    /// What `GuestChannels.close()` does: the waiters fail and the inbound stream ends.
    func close() {
        let waiting = state.withLock {
            state -> [CheckedContinuation<Result<GuestHello, AviaryError>, Never>] in
            state.closed = true
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiting {
            waiter.resume(
                returning: .failure(
                    AviaryError(.invalidState, message: "The guest channels are closed.")))
        }
        continuation.finish()
    }

    func waitForHello() async throws(AviaryError) -> GuestHello {
        log.add("channels.waitForHello")
        let id = UUID()
        let result: Result<GuestHello, AviaryError> = await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                let now: Result<GuestHello, AviaryError>? = state.withLock { state in
                    if state.helloSaid { return .success(self.helloNow) }
                    if state.closed || state.cancelled.contains(id) {
                        return .failure(
                            AviaryError(.invalidState, message: "The guest channels are closed."))
                    }
                    state.waiters[id] = waiter
                    return nil
                }
                if let now { waiter.resume(returning: now) }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.cancelled.insert(id)
                return state.waiters.removeValue(forKey: id)
            }
            waiter?.resume(
                returning: .failure(AviaryError(.invalidState, message: "The wait was cancelled.")))
        }
        return try result.get()
    }

    func send(_ message: HostControlMessage) async throws(AviaryError) {
        log.add("send.\(message.typeName)")
        if failSend.withLock({ $0 }) == message.typeName {
            throw AviaryError(.internal, message: "The channel refused \(message.typeName).")
        }
        state.withLock { $0.sent.append(message) }
        switch message {
        case .configureRun:
            switch script.answer {
            case .ready: post(.ready)
            case .silent: break
            case .status(let text): post(.status(GuestStatus(state: text)))
            case .exitedFirst: post(.agentExited(AgentExited(code: 0, signal: 0)))
            case .readyTwice:
                post(.ready)
                post(.ready)
            }
        case .signal(.term) where script.exitOnTerm:
            post(.agentExited(AgentExited(code: 0, signal: 15)))
        case .contextList, .contextRead:
            for answer in script.context?(message) ?? [] { post(answer) }
        default:
            break
        }
    }

    /// Who takes the guest's terminal frames.
    let receiver = Mutex<(any TerminalReceiver)?>(nil)
    func attachTerminal(_ receiver: any TerminalReceiver) async {
        log.add("channels.attachTerminal")
        self.receiver.withLock { $0 = receiver }
    }

    func sendTerminal(_ frame: TerminalFrame) async throws(AviaryError) {
        terminalFrames.withLock { $0.append(frame) }
    }

    // MARK: Bulk

    var bulkOpens: [GuestBulkDirection] { state.withLock { $0.bulkOpens } }
    var written: [BulkFrame] { state.withLock { $0.written } }

    func openBulk(
        _ direction: GuestBulkDirection, persist: [String]
    ) async throws(AviaryError) {
        log.add("bulk.open")
        if script.failOpenBulk {
            throw AviaryError(.invalidState, message: "The bulk channel could not be opened.")
        }
        state.withLock {
            $0.bulk = direction
            $0.bulkOpens.append(direction)
            $0.toRead = []
            $0.readEnded = false
            $0.restoreFrames = 0
        }
        if direction == .toGuest { script.onOpenRestore?() }
    }

    func sendStateRequest(_ request: AgentStateRequest) async throws(AviaryError) {
        log.add("send.\(request.rawValue)")
        let wanted: GuestBulkDirection = request == .restoreState ? .toGuest : .fromGuest
        guard state.withLock({ $0.bulk }) == wanted else {
            throw AviaryError(.invalidState, message: "The bulk channel is not open.")
        }
        guard request == .collectState else { return }
        let waiting = state.withLock { state in
            state.toRead = script.collectFrames
            state.readEnded = script.collectAnswer != nil
            defer { state.reader = nil }
            return state.reader
        }
        waiting?.resume()
        if let answer = script.collectAnswer { post(.status(GuestStatus(state: answer))) }
    }

    func writeBulk(_ frame: BulkFrame) async throws(AviaryError) {
        let index = state.withLock { state -> Int? in
            guard state.bulk == .toGuest else { return nil }
            state.written.append(frame)
            defer { state.restoreFrames += 1 }
            return state.restoreFrames
        }
        let closed = AviaryError(.invalidState, message: "The bulk channel closed.")
        guard let index else { throw closed }
        if index == script.restoreBreakAt {
            if let answer = script.restoreAnswer {
                Task {
                    try? await Task.sleep(for: .milliseconds(50))
                    self.post(.status(GuestStatus(state: answer)))
                }
            }
            throw AviaryError(.invalidState, message: "The connection broke.")
        }
        if index == script.restoreEarlyAt {
            if let answer = script.restoreAnswer { post(.status(GuestStatus(state: answer))) }
            while state.withLock({ $0.bulk == .toGuest }) {
                await steadyPause(.milliseconds(5))
            }
            throw closed
        }
        switch frame {
        case .end, .abort:
            if script.restoreEarlyAt == nil, script.restoreBreakAt == nil,
                let answer = script.restoreAnswer
            {
                post(.status(GuestStatus(state: answer)))
            }
        default: break
        }
    }

    func readBulk() async throws(AviaryError) -> BulkFrame? {
        while true {
            enum Next {
                case frame(BulkFrame)
                case end
                case closed
                case wait
            }
            let next = state.withLock { state -> Next in
                guard state.bulk == .fromGuest else { return .closed }
                if !state.toRead.isEmpty { return .frame(state.toRead.removeFirst()) }
                return state.readEnded ? .end : .wait
            }
            switch next {
            case .frame(let frame): return frame
            case .end: return nil
            case .closed: throw AviaryError(.invalidState, message: "The bulk channel closed.")
            case .wait:
                await withCheckedContinuation { waiter in
                    let now = state.withLock { state -> Bool in
                        guard state.bulk == .fromGuest, state.toRead.isEmpty, !state.readEnded
                        else { return true }
                        state.reader = waiter
                        return false
                    }
                    if now { waiter.resume() }
                }
            }
        }
    }

    func closeBulk() async {
        let (waiting, restoring) = state.withLock { state in
            if state.bulk != nil { log.add("bulk.close") }
            let restoring = state.bulk == .toGuest
            state.bulk = nil
            defer { state.reader = nil }
            return (state.reader, restoring)
        }
        waiting?.resume()
        if restoring, script.restoreEarlyAt != nil {
            // A real close fails a write that waits at once: let the waiting write see it
            // before the close returns.
            try? await Task.sleep(for: .milliseconds(50))
        }
        if restoring, let answer = script.restoreAnswerOnClose {
            post(.status(GuestStatus(state: answer)))
            // A quick guest: its answer reaches the run's inbox before the close returns.
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

// MARK: VM host

final class FakeVMHost: RunVMHost, Sendable {
    struct State {
        var count = 0
        var channels: [VMID: FakeChannels] = [:]
        /// The VMs in the order they started. A dictionary's order changes from one process
        /// to the next, so "first" must come from here.
        var started: [VMID] = []
        var stopped: Set<VMID> = []
        var waiters: [VMID: [CheckedContinuation<Void, Never>]] = [:]
        var recovered = false
    }
    private let state = Mutex(State())
    private let log: CallLog
    private let root: URL
    let script = Mutex(GuestScript())
    let failStart = Mutex<AviaryError?>(nil)
    /// `RunVMStart.failOpen` of each start (local log).
    let failOpenStarts = Mutex<[Bool]>([])
    /// `RunVMStart.rosetta` of each start (T.7).
    let rosettaStarts = Mutex<[Bool]>([])
    /// While set, this Mac has no Rosetta for Linux VMs.
    let noRosetta = Mutex<AviaryError?>(nil)
    func checkRosetta() throws(AviaryError) {
        if let error = noRosetta.withLock({ $0 }) { throw error }
    }
    let failStop = Mutex<AviaryError?>(nil)
    /// While true, `stop` waits, so a run stays Ending.
    let holdStop = Mutex(false)
    /// Called while the VM starts, after its folder exists (a guest that acts early).
    let onStart = Mutex<(@Sendable (FakeChannels) -> Void)?>(nil)
    /// Called once the VM has its id, as the network attacher is: a throw fails the start.
    let onAttach = Mutex<(@Sendable (RunID, VMID) throws(AviaryError) -> Void)?>(nil)

    init(log: CallLog, root: URL) {
        self.log = log
        self.root = root
    }

    var recovered: Bool { state.withLock { $0.recovered } }

    func channels(_ vm: VMID) -> FakeChannels? { state.withLock { $0.channels[vm] } }
    /// The channels of the first VM that started, whatever other VMs started after it.
    var firstChannels: FakeChannels? {
        state.withLock { state in state.started.first.flatMap { state.channels[$0] } }
    }
    var firstVM: VMID? { state.withLock { $0.started.first } }
    var allVMs: [VMID] { state.withLock { $0.channels.keys.sorted { $0.rawValue < $1.rawValue } } }

    /// The `directRoot` of every start, in order (Direct mount).
    let directRoots = Mutex<[URL?]>([])

    func start(_ request: RunVMStart) async throws(AviaryError) -> RunVMHandle {
        log.add("vms.start")
        directRoots.withLock { $0.append(request.directRoot) }
        failOpenStarts.withLock { $0.append(request.failOpen) }
        rosettaStarts.withLock { $0.append(request.rosetta) }
        takeOvers.withLock { $0.append(request.takeOver) }
        startImages.withLock { $0.append(request.image.id) }
        if request.takeOver != nil, let error = failTakeOver.withLock({ $0 }) { throw error }
        if let error = failStart.withLock({ $0 }) { throw error }
        // The start waits for memory until the test lets it go.
        if waitForMemory.withLock({ $0 }) {
            request.waitingForMemory?()
            while waitForMemory.withLock({ $0 }) { await steadyPause(.milliseconds(5)) }
        }
        let id = state.withLock { state -> VMID in
            state.count += 1
            return VMID(number: state.count) ?? VMID(rawValue: "vm-\(state.count)")
        }
        if let attach = onAttach.withLock({ $0 }) { try attach(request.runId, id) }
        let share = root.appendingPathComponent("vms/\(id.rawValue)/share", isDirectory: true)
        try? FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        let channels = FakeChannels(log: log, script: script.withLock { $0 })
        state.withLock { state in
            state.channels[id] = channels
            state.started.append(id)
        }
        if let taken = request.takeOver {
            // The disk moves: the old VM has none any more.
            disks.withLock {
                $0.remove(taken.vm)
                $0.insert(id)
            }
        }
        onStart.withLock { $0 }?(channels)
        return RunVMHandle(id: id, channels: channels)
    }

    func stop(_ id: VMID) async throws(AviaryError) -> VMStopReason {
        log.add("vms.stop")
        while holdStop.withLock({ $0 }) { await steadyPause(.milliseconds(5)) }
        if let error = failStop.withLock({ $0 }) { throw error }
        halt(id)
        return .poweredOff
    }

    /// The VM stops by itself, as when the guest or the framework fails.
    func halt(_ id: VMID) {
        let (waiting, channels) = state.withLock { state in
            state.stopped.insert(id)
            return (state.waiters.removeValue(forKey: id) ?? [], state.channels[id])
        }
        channels?.close()
        for waiter in waiting { waiter.resume() }
    }

    func waitUntilStopped(_ id: VMID) async {
        await withCheckedContinuation { waiter in
            let done = state.withLock { state -> Bool in
                if state.stopped.contains(id) { return true }
                state.waiters[id, default: []].append(waiter)
                return false
            }
            if done { waiter.resume() }
        }
    }

    /// The VMs on standby now.
    let standing = Mutex<Set<VMID>>([])
    /// While set, a standby resume fails with this error and the VM stays paused.
    let failResume = Mutex<AviaryError?>(nil)
    /// While true, a standby pause waits, so a wake comes while it is under way.
    let holdPause = Mutex(false)

    /// While true, a start waits for memory.
    let waitForMemory = Mutex(false)
    /// The number of the last standby change, as the VM manager's pause turns.
    let generation = Mutex<UInt64>(1)
    /// While set, a standby pause that fails throws this.
    let failPause = Mutex<AviaryError?>(nil)
    /// When set, a standby resume returns as if it timed out, then lands later: the VM runs,
    /// but the call threw.
    let lateResume = Mutex(false)
    /// When true, the next standby resume fails once, then this turns false.
    let failResumeOnce = Mutex(false)

    func pauseStandby(_ id: VMID) async throws(AviaryError) {
        log.add("vms.pauseStandby")
        while holdPause.withLock({ $0 }) { await steadyPause(.milliseconds(5)) }
        if let error = failPause.withLock({ $0 }) { throw error }
        standing.withLock { _ = $0.insert(id) }
        generation.withLock { $0 += 1 }
    }

    func pauseSnapshot() async -> VMPauseSnapshot? {
        let standing = standing.withLock { $0 }
        return VMPauseSnapshot(
            generation: generation.withLock { $0 },
            reasons: Dictionary(uniqueKeysWithValues: standing.map { ($0, [.standby]) }))
    }

    /// A late resume lands: the VM runs, and the manager's turn ends.
    func landLateResume(_ id: VMID) {
        standing.withLock { _ = $0.remove(id) }
        generation.withLock { $0 += 1 }
    }

    func resumeStandby(_ id: VMID) async throws(AviaryError) -> Bool {
        if let error = failResume.withLock({ $0 }) {
            log.add("vms.resumeStandby.failed")
            throw error
        }
        if failResumeOnce.withLock({
            let once = $0
            $0 = false
            return once
        }) {
            log.add("vms.resumeStandby.failed")
            throw AviaryError(.internal, message: "The resume failed once.")
        }
        if lateResume.withLock({ $0 }) {
            log.add("vms.resumeStandby.late")
            throw AviaryError(.internal, message: "The resume passed its time limit.")
        }
        log.add("vms.resumeStandby")
        standing.withLock { _ = $0.remove(id) }
        generation.withLock { $0 += 1 }
        return true
    }

    /// The runs each recovery was asked to keep.
    let keptCalls = Mutex<[Set<RunID>]>([])
    /// The stopped VMs that still have a disk, and the disk each start asked for.
    let disks = Mutex<Set<VMID>>([])
    let takeOvers = Mutex<[KeptDisk?]>([])
    /// The image of each start.
    let startImages = Mutex<[AnyImageID]>([])
    /// While set, a start that takes a disk over fails with it.
    let failTakeOver = Mutex<AviaryError?>(nil)

    /// A disk whose folder was deleted is gone.
    func hasStoppedDisk(_ id: VMID) async -> Bool {
        let folder = root.appendingPathComponent("vms/\(id.rawValue)").path
        return FileManager.default.fileExists(atPath: folder)
            && disks.withLock { $0.contains(id) }
    }

    func recoverAfterRestart(keeping: Set<RunID>) async throws(AviaryError) -> [VMID] {
        keptCalls.withLock { $0.append(keeping) }
        log.add("vms.recover")
        state.withLock { $0.recovered = true }
        return []
    }
}

// MARK: Workspaces

struct FakeShare: RunProjectShare {
    let log: CallLog
    let failVerify: Bool
    var sensitive: String?
    var sensitiveHomeFolder: String? { sensitive }
    func verify() throws(AviaryError) {
        log.add("share.verify")
        if failVerify {
            throw AviaryError(.shareRefused, message: "The project root is a link now.")
        }
    }
    func close() { log.add("share.close") }
    /// Direct mount: the root the VM would share.
    var rootURL: URL? { URL(fileURLWithPath: "/Users/test/proj", isDirectory: true) }
}

final class FakeWorkspaces: RunWorkspaces, Sendable {
    private let log: CallLog
    let root: URL
    let failOpen = Mutex<AviaryError?>(nil)
    /// `failOpen` applies from this call on. The first call is the early check of the start.
    let failOpenFromCall = Mutex(1)
    private let openCalls = Mutex(0)
    let failVerify = Mutex(false)
    /// A sensitive home folder the project share reports.
    let sensitiveFolder = Mutex<String?>(nil)
    let failBuild = Mutex<AviaryError?>(nil)
    let failFinish = Mutex<AviaryError?>(nil)
    let outcome = Mutex(RunWorkspaceOutcome())
    /// The store of saved agent state; nil keeps none.
    let states = Mutex<AgentStateStore?>(nil)
    var agentStates: AgentStateStore? { states.withLock { $0 } }

    init(log: CallLog, root: URL) {
        self.log = log
        self.root = root
    }

    /// The folders `openDirectRoots` refuses, and the lists it was asked
    /// to open, one per call.
    let refusedRoots = Mutex<Set<String>>([])
    let openedRootLists = Mutex<[[String]]>([])

    /// Run at each folder check, on the thread that checks: a test makes it wait, as the scan
    /// of a large folder does.
    let openHook = Mutex<(@Sendable () -> Void)?>(nil)

    func openDirectRoots(paths: [String]) throws(AviaryError) -> any RunDirectRootsShare {
        openHook.withLock { $0 }?()
        openedRootLists.withLock { $0.append(paths) }
        for path in paths where refusedRoots.withLock({ $0.contains(path) }) {
            throw AviaryError(.shareRefused, message: "\(path) is refused.")
        }
        return FakeRootsShare(urls: paths.map { URL(fileURLWithPath: $0) })
    }

    func openProject(path: String) throws(AviaryError) -> any RunProjectShare {
        log.add("workspaces.open")
        openHook.withLock { $0 }?()
        let call = openCalls.withLock { value -> Int in
            value += 1
            return value
        }
        if let error = failOpen.withLock({ $0 }), call >= failOpenFromCall.withLock({ $0 }) {
            throw error
        }
        return FakeShare(
            log: log, failVerify: failVerify.withLock { $0 },
            sensitive: sensitiveFolder.withLock { $0 })
    }

    func buildWorkspace(
        project: any RunProjectShare, run: RunID, vm: VMID, config: FrozenRunConfig
    ) async throws(AviaryError) -> RunWorkspaceOutcome {
        log.add("workspaces.build")
        if let error = failBuild.withLock({ $0 }) { throw error }
        let fm = FileManager.default
        let workspace = root.appendingPathComponent("vms/\(vm.rawValue)/share/workspace")
        try? fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        fm.createFile(atPath: workspace.appendingPathComponent("edited.txt").path, contents: Data())
        try? fm.createDirectory(
            at: root.appendingPathComponent("runs/\(run.rawValue)/baseline"),
            withIntermediateDirectories: true)
        return outcome.withLock { $0 }
    }

    /// Migration 11: the carried builds, the refusal of the next one, and the problem a
    /// source has; nil means none.
    let carriedBuilds = Mutex<[WorkspaceCarry]>([])
    let failCarriedBuild = Mutex<AviaryError?>(nil)
    let carryProblemText = Mutex<String?>(nil)

    func buildCarriedWorkspace(
        _ carry: WorkspaceCarry, project: any RunProjectShare, run: RunID, vm: VMID,
        config: FrozenRunConfig
    ) async throws(AviaryError) -> RunWorkspaceOutcome {
        log.add("workspaces.buildCarried")
        if let error = failCarriedBuild.withLock({ $0 }) { throw error }
        carriedBuilds.withLock { $0.append(carry) }
        return try await buildWorkspace(project: project, run: run, vm: vm, config: config)
    }

    func carryProblem(source: RunID) -> String? { carryProblemText.withLock { $0 } }

    /// The folders the Mac copy watcher gets; empty starts no watcher.
    let macCopy = Mutex<[MacCopyFolder]>([])
    let macCopyAsked = Mutex(0)

    func macCopyFolders(run: RunID, vm: VMID, projectPath: String, volumes: [RunVolume])
        -> [MacCopyFolder]
    {
        // Not in the call log: the order tests of other suites list every call.
        macCopyAsked.withLock { $0 += 1 }
        return macCopy.withLock { $0 }
    }

    /// The refusal the next volume check gives, and the one of the volume build.
    let failCheckVolumes = Mutex<AviaryError?>(nil)
    let failBuildVolumes = Mutex<AviaryError?>(nil)
    /// The `copiedBytes` of the last volume build.
    let volumesCopiedBytes = Mutex<Int64?>(nil)

    func checkVolumes(
        _ paths: [String], project: any RunProjectShare, mountPath: String
    ) throws(AviaryError) {
        log.add("workspaces.checkVolumes")
        if let error = failCheckVolumes.withLock({ $0 }) { throw error }
    }

    func buildVolumes(
        _ paths: [String], project: any RunProjectShare, mountPath: String, run: RunID, vm: VMID,
        config: FrozenRunConfig, copiedBytes: Int64
    ) async throws(AviaryError) -> [RunVolume] {
        log.add("workspaces.buildVolumes")
        volumesCopiedBytes.withLock { $0 = copiedBytes }
        if let error = failBuildVolumes.withLock({ $0 }) { throw error }
        let share = root.appendingPathComponent("vms/\(vm.rawValue)/share/volumes")
        for index in paths.indices {
            try? FileManager.default.createDirectory(
                at: share.appendingPathComponent(String(index + 1)),
                withIntermediateDirectories: true)
        }
        return paths.indices.map {
            RunVolume(subpath: ConfigureRun.volumeSubpath($0), mountPath: paths[$0])
        }
    }

    func finishWorkspace(run: RunID, vm: VMID) async throws(AviaryError) -> URL {
        log.add("workspaces.finish")
        if let error = failFinish.withLock({ $0 }) { throw error }
        let source = root.appendingPathComponent("vms/\(vm.rawValue)/share/workspace")
        let target = root.appendingPathComponent("runs/\(run.rawValue)/workspace")
        // Safe to repeat, as the live one is.
        if movedWorkspace(run: run) != nil, !FileManager.default.fileExists(atPath: source.path) {
            return target
        }
        do {
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: source, to: target)
        } catch {
            throw AviaryError(.internal, message: "No workspace to move: \(error)")
        }
        return target
    }

    func movedWorkspace(run: RunID) -> URL? {
        let target = root.appendingPathComponent("runs/\(run.rawValue)/workspace")
        return FileManager.default.fileExists(atPath: target.path) ? target : nil
    }

    func discardVolumes(vm: VMID) async throws(AviaryError) {
        log.add("workspaces.discardVolumes")
        try? FileManager.default.removeItem(
            at: root.appendingPathComponent("vms/\(vm.rawValue)/share/volumes"))
    }

    func discardVMFolder(_ vm: VMID) async throws(AviaryError) {
        log.add("workspaces.discardVM")
        try? FileManager.default.removeItem(at: root.appendingPathComponent("vms/\(vm.rawValue)"))
    }

    /// Called with the run folder just before `discardRunFolder` deletes it.
    let beforeDiscardRun = Mutex<(@Sendable (URL) -> Void)?>(nil)

    func discardRunFolder(_ run: RunID) async throws(AviaryError) {
        log.add("workspaces.discardRun")
        let folder = root.appendingPathComponent("runs/\(run.rawValue)")
        beforeDiscardRun.withLock { $0 }?(folder)
        try? FileManager.default.removeItem(at: folder)
    }
}

// MARK: Relay

final class FakeRelay: RunRelay, Sendable {
    private let log: CallLog
    /// How many terminals are attached (capacity hint).
    let terminals = Mutex(1)
    var terminalCount: Int { terminals.withLock { $0 } }
    init(log: CallLog) { self.log = log }
    func receive(_ frame: TerminalFrame) {}
    func start() { log.add("relay.start") }
    func close() { log.add("relay.close") }
    func fail(_ reason: String) { log.add("relay.fail") }
    func attach() throws(AviaryError) -> FileHandle {
        log.add("relay.attach")
        return FileHandle.nullDevice
    }
}

final class FakeRelays: RunRelayFactory, Sendable {
    private let log: CallLog
    let handlers = Mutex<TerminalRelayHandlers?>(nil)
    /// What the last relay was made for.
    let context = Mutex<RunRelayContext?>(nil)
    /// The last relay made.
    let made = Mutex<(any RunRelay)?>(nil)
    /// When set, the relays are made by this factory (the real socket pair).
    let real = Mutex<(any RunRelayFactory)?>(nil)
    init(log: CallLog) { self.log = log }

    func makeRelay(
        guest: any TerminalGuestLink, handlers: TerminalRelayHandlers, run: RunRelayContext
    ) throws(AviaryError) -> RunTerminal {
        log.add("relay.make")
        self.handlers.withLock { $0 = handlers }
        context.withLock { $0 = run }
        if let real = real.withLock({ $0 }) {
            let terminal = try real.makeRelay(guest: guest, handlers: handlers, run: run)
            made.withLock { $0 = terminal.relay }
            return terminal
        }
        let relay = FakeRelay(log: log)
        made.withLock { $0 = relay }
        return RunTerminal(relay: relay, client: FileHandle.nullDevice)
    }
}

// MARK: Shells

extension FakeChannels: ShellOpening {
    /// A socket pair per shell; the guest's end is kept for the test. The protocol and size
    /// checks of `GuestChannels.openShell` are tested in the telemetry tests.
    func openShell(rows: Int, columns: Int) async throws(AviaryError) -> any GuestConnection {
        log.add("channels.openShell")
        guard shellProtocol.withLock({ $0 }) >= GuestProtocol.firstShellProtocol else {
            throw AviaryError(.invalidState, message: GuestProtocol.noShellsMessage)
        }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        var on: Int32 = 1
        _ = setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        shellGuests.withLock { $0.append(pair[1]) }
        return FileDescriptorConnection(adopting: pair[0])
    }
}

// MARK: The SSH gate

extension FakeChannels: SSHOpening {
    /// A socket pair per connection; the guest's end is kept for the test.
    func openSSH() async throws(AviaryError) -> any GuestConnection {
        log.add("channels.openSSH")
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        sshGuests.withLock { $0.append(pair[1]) }
        return FileDescriptorConnection(adopting: pair[0])
    }
}

// MARK: The agent browser

extension FakeChannels: BrowserOpening {
    /// A socket pair per connection; the guest's end is kept for the test.
    func openBrowser() async throws(AviaryError) -> any GuestConnection {
        guard browserListening.withLock({ $0 }) else {
            throw AviaryError(.invalidState, message: "The guest does not listen on 1016.")
        }
        log.add("channels.openBrowser")
        if let delay = browserOpenDelay.withLock({ $0 }) { try? await Task.sleep(for: delay) }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        // The daemon ignores SIGPIPE (main.swift); the test process does not. A profile
        // message at a run's stop may meet a guest end the test closed.
        var on: Int32 = 1
        _ = setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        browserGuests.withLock { $0.append(pair[1]) }
        return FileDescriptorConnection(adopting: pair[0])
    }
}

// MARK: The Mac copy watcher

final class FakeMacCopy: RunMacCopyWatching, Sendable {
    struct Start: Sendable {
        var run: RunID
        var folders: [MacCopyFolder]
        var exclude: [String]
        var send: @Sendable (MacCopyChange) -> Void
    }
    private let log: CallLog
    let starts = Mutex<[Start]>([])
    let stops = Mutex<[RunID]>([])
    /// The note `startWatching` returns; nil starts.
    let failStart = Mutex<String?>(nil)

    init(log: CallLog) { self.log = log }

    func startWatching(
        run: RunID, folders: [MacCopyFolder], exclude: [String], vmLocalNames: [String],
        send: @escaping @Sendable (MacCopyChange) -> Void
    ) -> String? {
        log.add("macCopy.start")
        if let note = failStart.withLock({ $0 }) { return note }
        starts.withLock {
            $0.append(Start(run: run, folders: folders, exclude: exclude, send: send))
        }
        return nil
    }

    func stopWatching(run: RunID) {
        log.add("macCopy.stop")
        stops.withLock { $0.append(run) }
    }
}

/// The roots of a Direct mount run of several folders, for the coordinator's tests.
struct FakeRootsShare: RunDirectRootsShare {
    let urls: [URL]
    func verify() throws(AviaryError) {}
    func close() {}
}
