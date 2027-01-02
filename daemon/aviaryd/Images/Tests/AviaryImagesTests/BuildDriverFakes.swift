import AviaryConfig
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import Darwin
import Foundation
import GRDB
import Synchronization

@testable import AviaryImages

// Fakes for the build driver tests: a clock that moves only when the test says so, a build VM
// host whose guest follows a script, and a harness over a temporary data folder with a real
// database and a base image version.

let gib: UInt64 = 1 << 30

// MARK: Clocks

/// A monotonic clock that moves only when the test says so.
final class TestClock: TelemetryClock {
    private struct Sleeper {
        var deadline: Duration
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now: Duration = .seconds(1_000)
        var sleepers: [Int: Sleeper] = [:]
        var cancelled: Set<Int> = []
        var nextID = 0
    }

    private let state = Mutex(State())

    func now() -> Duration { state.withLock { $0.now } }

    /// The number of sleepers that wait at least `offset` from now.
    func sleepers(atLeast offset: Duration) -> Int {
        state.withLock { state in
            state.sleepers.values.filter { $0.deadline >= state.now + offset }.count
        }
    }

    func sleep(for duration: Duration) async throws {
        let id = state.withLock { state -> Int in
            defer { state.nextID += 1 }
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                let outcome = state.withLock { state -> Bool? in
                    if state.cancelled.contains(id) { return false }
                    if duration <= .zero { return true }
                    state.sleepers[id] = Sleeper(
                        deadline: state.now + duration, continuation: continuation)
                    return nil
                }
                switch outcome {
                case true?: continuation.resume()
                case false?: continuation.resume(throwing: CancellationError())
                case nil: break
                }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                if let sleeper = state.sleepers.removeValue(forKey: id) { return sleeper }
                state.cancelled.insert(id)
                return nil
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state -> [Sleeper] in
            state.now += duration
            let now = state.now
            let ids = state.sleepers.filter { $0.value.deadline <= now }.map(\.key)
            return ids.compactMap { state.sleepers.removeValue(forKey: $0) }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }
}

/// The wall clock of the rows and the log.
final class TestWallClock: Sendable {
    private let value = Mutex<EpochMicroseconds>(1_800_000_000_000_000)

    var now: EpochMicroseconds { value.withLock { $0 } }

    func advance(byMicroseconds micros: EpochMicroseconds) {
        value.withLock { $0 += micros }
    }

    /// Each reading moves the clock on by one microsecond, so times are distinct and ordered.
    var function: @Sendable () -> EpochMicroseconds {
        {
            self.value.withLock { value in
                value += 1
                return value
            }
        }
    }
}

/// The free space the driver sees.
final class TestFreeSpace: Sendable {
    private let value: Mutex<UInt64>

    init(_ bytes: UInt64) { value = Mutex(bytes) }

    func set(_ bytes: UInt64) { value.withLock { $0 = bytes } }

    var function: @Sendable () throws(AviaryError) -> UInt64 { { self.value.withLock { $0 } } }
}

/// What the driver could not write to a build log.
final class NoteLog: Sendable {
    private let lines = Mutex<[String]>([])

    func add(_ text: String) { lines.withLock { $0.append(text) } }

    var all: [String] { lines.withLock { $0 } }
}

// MARK: Scripted guest

/// What the fake guest does.
struct GuestScript: Sendable {
    /// The guest says hello only after the test clock has moved this far.
    var helloDelay: Duration?
    var configureAnswer: GuestControlMessage = .ready
    /// Exit codes by step name; every other step exits 0.
    var exitCodes: [String: Int] = [:]
    /// Steps the guest never answers.
    var stalledSteps: Set<String> = []
    var manifest = GuestManifest(
        packages: [
            ManifestPackage(name: "zlib1g", version: "1:1.3", architecture: "arm64"),
            ManifestPackage(name: "bash", version: "5.2.21-2ubuntu4", architecture: "arm64"),
        ],
        runtimeVersions: [ManifestEntry(name: "node", version: "22.11.0")],
        setuidFiles: [
            ManifestSetuidFile(path: "/usr/bin/sudo", mode: "4755"),
            ManifestSetuidFile(path: "/usr/bin/passwd", mode: "4755"),
            ManifestSetuidFile(path: "/usr/bin/crontab", mode: "2755"),
        ])
    var manifestAnswer: GuestControlMessage?
    var cleanAnswer = "cleaned"
    var poweroff: BuildVMStop = .clean
    /// Steps whose output reaches the host only after their `stepResult`: the events channel
    /// is detached when the result goes out and comes back 150 ms later with the output.
    var lateOutput: Set<String> = []
    /// Steps whose last line comes 700 ms after their `stepResult` while the events channel
    /// stays connected and quiet until then.
    var slowOutput: Set<String> = []
    /// Steps whose last line comes only once the host connects the events channel again.
    var heldOutput: Set<String> = []
    /// Steps whose last line never comes, also not after a reconnect.
    var lostOutput: Set<String> = []
    /// Steps whose earlier events the guest's outbox dropped: 100 ms after the `stepResult`
    /// the host sees a gap and then the step's last event.
    var droppedOutput: Set<String> = []
    /// Steps during which the guest's answers 3 to 4 are lost (`GuestChannelNotice`); the step's
    /// own `stepResult` never comes.
    var answersLost: Set<String> = []
}

/// One fake build VM.
final class FakeBuildSession: BuildVMSession {
    private struct State {
        var sent: [HostControlMessage] = []
        var stopCalls = 0
        var powerOffCalls = 0
        var finished = false
        var pausedSince: Duration?
        var pauseReasons: Set<VMPauseReason> = []
        var pausedTotal: Duration = .zero
        var events = BuildEventProgress(connected: true, lastSequence: 0, connections: 1)
        var reconnectCalls = 0
        /// The output that comes when the host connects the events channel again.
        var held: StepOutput?
        /// The `lastEventSequence` each step's `stepResult` named, by step name.
        var named: [String: Int] = [:]
    }

    let vmID: VMID
    let disk: URL
    let inbound: AsyncStream<GuestControlMessage>
    let request: VMStartRequest
    private let continuation: AsyncStream<GuestControlMessage>.Continuation
    private let script: GuestScript
    private let sinks: VMSinks
    private let clock: TestClock
    private let state = Mutex(State())

    init(
        vmID: VMID, disk: URL, request: VMStartRequest, script: GuestScript, sinks: VMSinks,
        clock: TestClock
    ) {
        self.vmID = vmID
        self.disk = disk
        self.request = request
        self.script = script
        self.sinks = sinks
        self.clock = clock
        (inbound, continuation) = AsyncStream.makeStream(of: GuestControlMessage.self)
    }

    var sent: [HostControlMessage] { state.withLock { $0.sent } }
    var stopCalls: Int { state.withLock { $0.stopCalls } }
    var reconnectCalls: Int { state.withLock { $0.reconnectCalls } }
    func namedEvent(of step: String) -> Int? { state.withLock { $0.named[step] } }
    var powerOffCalls: Int { state.withLock { $0.powerOffCalls } }

    /// Pauses the fake VM, on the test clock.
    func pause(for reason: VMPauseReason = .disk) {
        let now = clock.now()
        state.withLock {
            $0.pausedSince = now
            $0.pauseReasons = [reason]
        }
    }

    func resume() {
        let now = clock.now()
        state.withLock { state in
            if let since = state.pausedSince { state.pausedTotal += now - since }
            state.pausedSince = nil
            state.pauseReasons = []
        }
    }

    func pausedTime() async -> Duration {
        let now = clock.now()
        return state.withLock { state in
            state.pausedTotal + (state.pausedSince.map { now - $0 } ?? .zero)
        }
    }

    func pauseReasons() async -> Set<VMPauseReason> {
        state.withLock { $0.pauseReasons }
    }

    func eventProgress() async -> BuildEventProgress? {
        state.withLock { $0.events }
    }

    func reconnectEvents() async {
        let held = state.withLock { state -> StepOutput? in
            state.reconnectCalls += 1
            state.events.connections += 1
            defer { state.held = nil }
            return state.held
        }
        if let held { deliver(held) }
    }

    /// Passes one event to the host's handlers and counts it, as the channels do. Returns its
    /// sequence number.
    @discardableResult
    private func deliver(_ output: StepOutput) -> Int {
        sinks.guest.stepOutput(output)
        return state.withLock { state in
            state.events.lastSequence += 1
            return state.events.lastSequence
        }
    }

    /// The sequence number the next event gets.
    private var nextSequence: Int { state.withLock { $0.events.lastSequence + 1 } }

    /// The names of the steps sent so far.
    var stepNames: [String] {
        sent.compactMap { message in
            if case .provisionStep(let step) = message { return step.name }
            return nil
        }
    }

    func waitForHello() async throws(AviaryError) -> GuestHello {
        if let delay = script.helloDelay {
            sinks.guest.record(.noResponse(.noHello))
            do {
                try await clock.sleep(for: delay)
            } catch {
                throw AviaryError(.invalidState, message: "The wait for hello was cancelled.")
            }
            sinks.guest.record(.responding)
        }
        return GuestHello(
            protocolNumber: GuestProtocol.current, guestVersion: "0.1.0", os: "Ubuntu 24.04 LTS",
            bootTime: 1, imageId: "")
    }

    func send(_ message: HostControlMessage) async throws(AviaryError) {
        let finished = state.withLock { state -> Bool in
            state.sent.append(message)
            return state.finished
        }
        guard !finished else {
            throw AviaryError(.invalidState, message: "The fake VM has stopped.")
        }
        switch message {
        case .configureBuild:
            continuation.yield(script.configureAnswer)
        case .provisionStep(let step):
            if script.stalledSteps.contains(step.name) {
                sinks.guest.record(.noResponse(.heartbeatSilent))
                return
            }
            if script.answersLost.contains(step.name) {
                sinks.guest.notice(.answersLost(3...4))
                return
            }
            let ran = Array("ran \(step.name)\n".utf8)
            let last = StepOutput(
                index: step.index, stream: .stderr,
                data: Array("the last line of \(step.name)\n".utf8))
            let named: Int
            let sinks = self.sinks
            if script.lateOutput.contains(step.name) {
                named = nextSequence
                state.withLock { $0.events.connected = false }
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(150)) {
                    [weak self] in
                    self?.deliver(last)
                    self?.state.withLock { $0.events.connected = true }
                }
            } else if script.slowOutput.contains(step.name) {
                named = nextSequence
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(700)) {
                    [weak self] in
                    self?.deliver(last)
                }
            } else if script.heldOutput.contains(step.name) {
                named = nextSequence
                state.withLock { $0.held = last }
            } else if script.lostOutput.contains(step.name) {
                named = nextSequence
            } else if script.droppedOutput.contains(step.name) {
                // The outbox kept only the newest of four events.
                named = nextSequence + 3
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) {
                    [weak self] in
                    guard let self else { return }
                    let gap = self.nextSequence...(named - 1)
                    sinks.guest.record(.eventGap(gap))
                    sinks.guest.eventGap(gap)
                    self.state.withLock { $0.events.lastSequence = named - 1 }
                    self.deliver(last)
                }
            } else {
                deliver(StepOutput(index: step.index, stream: .stdout, data: ran))
                named = deliver(
                    StepOutput(index: step.index, stream: .stderr, data: Array("no newline".utf8)))
            }
            state.withLock { $0.named[step.name] = named }
            continuation.yield(
                .stepResult(
                    StepResult(
                        index: step.index, exitCode: script.exitCodes[step.name] ?? 0,
                        durationMs: 12, lastEventSequence: named)))
        case .collectManifest:
            continuation.yield(script.manifestAnswer ?? .manifest(script.manifest))
        case .cleanImage:
            continuation.yield(.status(GuestStatus(state: script.cleanAnswer)))
        case .poweroff, .configureRun, .startAgent, .signal, .flush, .contextList, .contextRead,
            .configureSession, .accessAnswer, .containerWatch, .containerLogWatch,
            .containerAction, .sshAgentReply:
            break
        }
    }

    func powerOff() async -> BuildVMStop {
        state.withLock {
            $0.powerOffCalls += 1
            $0.sent.append(.poweroff)
        }
        end()
        return script.poweroff
    }

    func stop() async -> String? {
        state.withLock { $0.stopCalls += 1 }
        end()
        return nil
    }

    private func end() {
        let first = state.withLock { state -> Bool in
            defer { state.finished = true }
            return !state.finished
        }
        if first { continuation.finish() }
    }
}

/// Starts fake build VMs: the disk is copied into the build folder as the VM manager would.
final class FakeBuildHost: BuildVMHost {
    private struct State {
        var script = GuestScript()
        var sessions: [FakeBuildSession] = []
        var failStart = false
        var nextVM = 1
    }

    let folder: DataFolder
    let clock: TestClock
    private let state = Mutex(State())

    init(folder: DataFolder, clock: TestClock) {
        self.folder = folder
        self.clock = clock
    }

    func set(_ script: GuestScript) { state.withLock { $0.script = script } }
    func set(failStart: Bool) { state.withLock { $0.failStart = failStart } }

    var sessions: [FakeBuildSession] { state.withLock { $0.sessions } }
    var last: FakeBuildSession? { sessions.last }

    func startBuildVM(_ request: VMStartRequest, sinks: VMSinks) async throws(AviaryError)
        -> any BuildVMSession
    {
        let (script, failStart, number) = state.withLock { state in
            defer { state.nextVM += 1 }
            return (state.script, state.failStart, state.nextVM)
        }
        if failStart { throw AviaryError(.internal, message: "The fake VM did not start.") }
        guard let buildId = request.buildId else {
            throw AviaryError(.internal, message: "A build VM needs its build id.")
        }
        let disk = folder.buildFolder(buildId).appendingPathComponent(VMManager.diskFileName)
        do {
            try FileManager.default.copyItem(at: request.sourceDisk, to: disk)
        } catch {
            throw AviaryError(.internal, message: "The fake clone failed: \(error)")
        }
        sinks.console(ConsoleLine(time: 1_800_000_000_000_000, text: "Booting the fake guest"))
        let session = FakeBuildSession(
            vmID: VMID(number: number)!, disk: disk, request: request, script: script,
            sinks: sinks, clock: clock)
        state.withLock { $0.sessions.append(session) }
        return session
    }
}

// MARK: Harness

/// One driver over a temporary data folder, a real database and a current base image.
final class BuildHarness: Sendable {
    static let projectPath = "/Users/someone/code/demo"
    static let agent = AgentDefinition(
        id: "claude-code", name: "Claude Code", command: "claude",
        install: .init(
            script: "install ${version}", version: "2.1.3", verify: "claude --version"))

    let home: URL
    let folder: DataFolder
    let database: AviaryDatabase
    let clock = TestClock()
    let wall = TestWallClock()
    let free = TestFreeSpace(50 * gib)
    let host: FakeBuildHost
    let driver: BuildDriver
    let builder: GoldenImageBuilder
    let guest: GuestBinary
    let base: Image
    let notes = NoteLog()

    init(stepOutputWait: Duration = BuildDriver.defaultStepOutputWait) async throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-build-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        folder = try DataFolder.open(home: home)
        database = try AviaryDatabase(folder: folder)
        host = FakeBuildHost(folder: folder, clock: clock)
        guest = try GuestBinary(appVersion: "0.1.0", sha256: String(repeating: "c", count: 64))
        driver = Self.makeDriver(
            folder: folder, database: database, host: host, clock: clock, wall: wall, free: free,
            notes: notes, stepOutputWait: stepOutputWait)
        builder = GoldenImageBuilder(driver: driver, guest: guest)
        base = try await Self.installBase(in: folder, database: database)
    }

    static func makeDriver(
        folder: DataFolder, database: AviaryDatabase, host: any BuildVMHost, clock: TestClock,
        wall: TestWallClock, free: TestFreeSpace, notes: NoteLog,
        stepOutputWait: Duration = BuildDriver.defaultStepOutputWait
    ) -> BuildDriver {
        BuildDriver(
            folder: folder, database: database, host: host, freeBytes: free.function,
            clock: clock, wallClock: wall.function,
            notes: { text in notes.add(text) }, stepOutputWait: stepOutputWait)
    }

    /// A Ready, current base image with a small disk and a manifest that records the agent.
    static func installBase(in folder: DataFolder, database: AviaryDatabase) async throws
        -> Image
    {
        let id = BaseImageID(generator: ULIDGenerator())
        let versionFolder = folder.baseImageFolder(id)
        try FileManager.default.createDirectory(
            at: versionFolder, withIntermediateDirectories: true)
        let disk = versionFolder.appendingPathComponent(VMManager.diskFileName)
        try Data(repeating: 0x5A, count: 64 * 1024).write(to: disk)
        let digest = try DiskOps.sha256Hex(of: disk)
        let manifest = ImageManifest(
            id: id.rawValue, version: 1, digest: digest,
            imageKey: String(repeating: "b", count: 64),
            base: nil, configSchema: nil, configHash: nil, builtAt: 1_700_000_000_000_000,
            buildId: BuildID(generator: ULIDGenerator()).rawValue, durationMs: 1,
            guestVersion: "0.1.0+cccccccccccc", agentVersion: "2.1.0",
            packages: .init(installed: []), setuid: [], log: String(repeating: "f", count: 64))
        let record = try JSONDecoder().decode(RecordJSON.self, from: manifest.canonicalJSON())
        let image = Image(
            id: id.rawValue, kind: .base, baseDefinition: "ubuntu-24.04", agentId: "claude-code",
            guest: .linux, version: 1, imageKey: String(repeating: "b", count: 64),
            digest: digest, state: .ready, current: true, path: ImageStore.relativePath(of: id),
            builtAt: 1_700_000_000_000_000, manifest: record)
        try await database.write { db in try image.insert(db) }
        return image
    }

    /// An image section with packages, two steps and a verify command; `disk` is small so the
    /// fake disk is not grown far.
    static func image(
        steps: [(String, String)] = [
            ("install-runtime", "echo runtime"), ("fetch-tool", "echo tool"),
        ],
        apt: [String] = ["git", "curl"], verify: [String] = ["git --version"]
    ) throws -> EffectiveImage {
        try EffectiveImage(
            ConfigImage(
                disk: "1MB", packages: .init(apt: apt),
                steps: steps.map { ConfigImage.StepsItem(name: $0.0, run: $0.1) },
                verify: verify))
    }

    func request(
        image: EffectiveImage?, keepVM: Bool = false, keepVersions: Int = 2,
        configHash: Character = "a"
    ) -> GoldenBuildRequest {
        GoldenBuildRequest(
            projectId: "demo", agent: Self.agent, projectPath: Self.projectPath, image: image,
            configSchema: 1, configHash: String(repeating: configHash, count: 64),
            trigger: .manual, keepVM: keepVM, keepVersions: keepVersions)
    }

    static let line = ImageLine.project(projectId: "demo", agentId: "claude-code", guest: .linux)

    func versions() async throws -> [Image] {
        try await database.read { db in try db.images(in: Self.line) }
    }

    func builds() async throws -> [ImageBuild] {
        try await database.read { db in try db.imageBuilds(in: Self.line) }
    }

    func build(_ id: BuildID) async throws -> ImageBuild? {
        try await database.read { db in try db.imageBuild(id: id.rawValue) }
    }

    func logText(_ hash: String?) throws -> String {
        guard let hash else { return "" }
        return String(decoding: try BlobStore(folder: folder).get(hash: hash), as: UTF8.self)
    }

    func children(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    func remove() async {
        try? await database.close()
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: home.path)) ?? [] {
            chflags(home.appendingPathComponent(path).path, 0)
            chmod(home.appendingPathComponent(path).path, 0o700)
        }
        chflags(home.path, 0)
        try? FileManager.default.removeItem(at: home)
    }
}

/// Polls `condition` until it holds or about five seconds have passed.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<6000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

/// True when `url` carries `chflags uchg`.
func isImmutable(_ url: URL) -> Bool {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return false }
    return info.st_flags & UInt32(UF_IMMUTABLE) != 0
}
