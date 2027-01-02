import AviaryConfig
import AviaryCredentials
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import AviaryRuns
@testable import aviaryd

// `aviaryd serve` and its API. The listener is anonymous and the services are
// fakes: no VM starts, and nothing reads or changes the real `~/.aviary` or the real data folder.
// Every path is under the sandbox's temporary folder.

// MARK: Fakes

/// A value behind a lock, shared by reference (`Mutex` cannot be copied into a closure).
final class Shared<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

/// The relay's end of one terminal socket pair. It answers `ping` with `EXIT` and records when it
/// sees the end of the stream, which is what the daemon's own copy of the client's end would
/// otherwise prevent.
final class FakeRelayEnd: Sendable {
    let sawEOF = Shared(false)
    let received = Shared(Data())
    private let descriptor: Int32

    init(descriptor: Int32) {
        self.descriptor = descriptor
        let fd = descriptor
        let eof = sawEOF
        let received = received
        DispatchQueue.global().async {
            // A bounded wait: a daemon that keeps its copy never lets the stream end.
            let deadline = Date().addingTimeInterval(60)
            var buffer = [UInt8](repeating: 0, count: 256)
            while Date() < deadline {
                var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&item, 1, 100) > 0 else { continue }
                let count = read(fd, &buffer, buffer.count)
                if count == 0 {
                    eof.withLock { $0 = true }
                    break
                }
                if count < 0 { break }
                received.withLock { $0.append(contentsOf: buffer.prefix(count)) }
                if String(decoding: buffer.prefix(count), as: UTF8.self).contains("ping") {
                    _ = write(fd, "EXIT", 4)
                }
            }
            close(fd)
        }
    }
}

/// A coordinator that records what it is asked and starts nothing.
final class FakeRuns: RunControlling {
    let started = Shared<[StartRunRequest]>([])
    let stopped = Shared<[RunID]>([])
    let active = Shared<[RunID]>([])
    let relays = Shared<[FakeRelayEnd]>([])
    let recoverCalls = Shared(0)
    let recovered: [RunID]
    let startError: AviaryError?
    /// A hook that sees each stop before it happens, in order.
    let order: Shared<[String]>
    /// The id the next start returns. Nil: a new one.
    let launchID: RunID?
    /// The id of a live run of the chain each resume answers with; nothing starts.
    let liveAnswer = Shared<RunID?>(nil)
    /// How long a start takes after it has named its run in a progress line.
    let startDelay: Duration?
    /// A closed gate the recovery waits at, so a test can hold the recovery open.
    let recoverHold: StartGate?

    init(
        recovered: [RunID] = [], startError: AviaryError? = nil,
        order: Shared<[String]> = Shared([]), launchID: RunID? = nil,
        startDelay: Duration? = nil, recoverHold: StartGate? = nil
    ) {
        self.recoverHold = recoverHold
        self.launchID = launchID
        self.startDelay = startDelay
        self.recovered = recovered
        self.startError = startError
        self.order = order
    }

    static func newID() -> RunID { RunID(generator: ULIDGenerator()) }

    /// What `settleEnd` throws, and the deletes announced after it.
    let settleError = Shared<AviaryError?>(nil)
    let deletes = Shared<[RunID]>([])
    func settleEnd(_ id: RunID) async throws(AviaryError) {
        if let error = settleError.withLock({ $0 }) { throw error }
    }
    func willDelete(_ id: RunID) async { deletes.withLock { $0.append(id) } }

    /// The calls about kept runs, in order, and the runs the daemon itself stopped.
    let keptCalls = Shared<[String]>([])
    let shutdownStops = Shared<[RunID]>([])
    func restartKept() async { keptCalls.withLock { $0.append("restart") } }
    func stopRestarts() async { keptCalls.withLock { $0.append("stop") } }
    func restartsEnded() async { keptCalls.withLock { $0.append("ended") } }
    func stopForShutdown(_ id: RunID) async throws(AviaryError) {
        shutdownStops.withLock { $0.append(id) }
        try await stop(id)
    }

    /// The refusals `resumeRefusals` answers, and the run lists it was asked about.
    let refusals = Shared<[RunID: String]>([:])
    let refusalAsks = Shared<[[RunID]]>([])

    func resumeRefusals(_ runs: [Run]) async -> [RunID: String] {
        refusalAsks.withLock { $0.append(runs.map(\.id)) }
        let known = refusals.withLock { $0 }
        return known.filter { key, _ in runs.contains { $0.id == key } }
    }

    func start(
        _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
    ) async throws(AviaryError) -> RunLaunch {
        started.withLock { $0.append(request) }
        if let startError { throw startError }
        if let live = liveAnswer.withLock({ $0 }) {
            // As the coordinator: no progress names the run, and no terminal goes back.
            if let startDelay { try? await Task.sleep(for: startDelay) }
            return RunLaunch(runId: live, banner: "", warnings: [], terminal: nil, liveRun: true)
        }
        let id = launchID ?? Self.newID()
        active.withLock { $0.append(id) }
        progress(
            RunProgress(runId: id.rawValue, text: "waiting for the image build to finish"))
        if let startDelay { try? await Task.sleep(for: startDelay) }
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        relays.withLock { $0.append(FakeRelayEnd(descriptor: pair[1])) }
        // `closeOnDealloc: false`: only the daemon's explicit close may close this end.
        // A detached start has no terminal: the daemon's end of the pair is closed here.
        if request.detached == true {
            close(pair[0])
            return RunLaunch(
                runId: id, banner: "Aviary banner", warnings: ["a warning"], terminal: nil)
        }
        return RunLaunch(
            runId: id, banner: "Aviary banner", warnings: ["a warning"],
            terminal: FileHandle(fileDescriptor: pair[0], closeOnDealloc: false))
    }

    let paused = Shared<[RunID]>([])

    func pause(_ id: RunID) async throws(AviaryError) {
        guard active.withLock({ $0.contains(id) }) else {
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        paused.withLock { $0.append(id) }
    }

    func isStandby(_ id: RunID) async -> Bool { paused.withLock { $0.contains(id) } }

    func stop(_ id: RunID) async throws(AviaryError) {
        guard active.withLock({ $0.contains(id) }) else {
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        stopped.withLock { $0.append(id) }
        order.withLock { $0.append("stop") }
        active.withLock { $0.removeAll { $0 == id } }
    }

    var activeRuns: [RunID] { active.withLock { $0 } }

    /// The runs `attach` refuses as not Running, and the ids it was asked for.
    let notRunning = Shared<[RunID]>([])
    let attached = Shared<[RunID]>([])

    func attach(_ id: RunID) async throws(AviaryError) -> FileHandle {
        attached.withLock { $0.append(id) }
        if notRunning.withLock({ $0.contains(id) }) {
            throw AviaryError(.invalidState, message: "The run \(id.rawValue) is not Running.")
        }
        guard active.withLock({ $0.contains(id) }) else {
            throw AviaryError(.notFound, message: "The run \(id.rawValue) does not exist.")
        }
        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        relays.withLock { $0.append(FakeRelayEnd(descriptor: pair[1])) }
        return FileHandle(fileDescriptor: pair[0], closeOnDealloc: false)
    }

    /// The shells asked for: run, rows, columns.
    let shellsAsked = Shared<[String]>([])

    func openShell(_ id: RunID, rows: Int, columns: Int) async throws(AviaryError) -> FileHandle {
        shellsAsked.withLock { $0.append("\(id.rawValue) \(rows)x\(columns)") }
        return try await attach(id)
    }

    /// The SSH connections asked for, and the guest end of each.
    let sshAsked = Shared<[String]>([])
    let sshGuests = Shared<[Int32]>([])
    /// Runs that have no SSH gate: the open is refused.
    let sshRefused = Shared<Bool>(false)

    func openSSH(_ id: RunID) async throws(AviaryError) -> any GuestConnection {
        sshAsked.withLock { $0.append(id.rawValue) }
        if sshRefused.withLock({ $0 }) {
            throw AviaryError(.invalidState, message: "The run \(id.rawValue) has no SSH gate.")
        }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        sshGuests.withLock { $0.append(pair[1]) }
        return FileDescriptorConnection(adopting: pair[0])
    }

    func recover() async throws(AviaryError) -> [RunID] {
        recoverCalls.withLock { $0 += 1 }
        order.withLock { $0.append("recover") }
        try? await recoverHold?.wait()
        return recovered
    }
}

struct FakeReader: RunReading {
    var runs: [Run]

    func list(_ filter: RunListRequest) async throws(AviaryError) -> [Run] {
        let found = runs.filter { filter.projectId == nil || $0.projectId == filter.projectId }
        return Array(found.dropFirst(filter.offset).prefix(filter.limit))
    }

    func get(_ id: RunID) async throws(AviaryError) -> Run? { runs.first { $0.id == id } }

    static func run(
        _ id: RunID, state: RunState = .interrupted, effectiveConfig: RecordJSON? = nil
    ) -> Run {
        Run(
            id: id, projectId: "web-app-91c2e0", agentId: "claude-code", state: state,
            cwd: "/tmp/web", profile: "strict", filesystemMode: .isolated, guestUser: .agent,
            networkMode: .allowlist, effectiveConfig: effectiveConfig)
    }
}

/// Everything one serve test needs.
final class ServeFixture: Sendable {
    let box: DaemonSandbox
    let runs: FakeRuns
    let services: ServeServices
    let closeCalls = Shared(0)
    let makeCount = Shared(0)
    /// What `setRunLabel` was asked to store: "<title>|<pinned>", "-" for no change.
    let labels = Shared<[String]>([])
    let order: Shared<[String]>

    let builds: Shared<[String]>
    let buildRecoveryError: AviaryError?

    init(
        runs: FakeRuns? = nil, stored: [Run] = [], order: Shared<[String]> = Shared([]),
        builds: [String] = [], buildRecoveryError: AviaryError? = nil,
        outputFolder: String? = nil, notes: [String] = [], ending: Bool = false,
        removeSpools: (@Sendable () async -> Void)? = nil
    ) throws {
        self.builds = Shared(builds)
        self.buildRecoveryError = buildRecoveryError
        box = try DaemonSandbox()
        self.order = order
        let fake = runs ?? FakeRuns(order: order)
        self.runs = fake
        let store = ConfigStore(
            homeDirectory: box.sandbox.home, root: ConfigRoot(path: box.sandbox.root),
            fileSystem: LocalConfigStoreFileSystem(), physicalMemory: 16 << 30,
            clock: { Date() })
        let close = closeCalls
        let order = order
        let recovered = self.builds
        let labels = labels
        let buildError = buildRecoveryError
        services = ServeServices(
            runs: fake, reader: FakeReader(runs: stored), config: store,
            effectiveConfig: { _, _ in Data("{}".utf8) },
            outputFolder: { _ in outputFolder },
            notes: { _ in notes },
            ending: { _ in ending },
            setRunLabel: { _, title, pinned in
                let shown = title.map { $0 ?? "<clear>" } ?? "-"
                labels.withLock { $0.append("\(shown)|\(pinned.map(String.init) ?? "-")") }
            },
            removeSpools: removeSpools ?? {},
            recoverBuilds: { () async throws(AviaryError) -> [String] in
                order.withLock { $0.append("builds") }
                if let buildError { throw buildError }
                return recovered.withLock { $0 }
            },
            sweepStaging: {
                order.withLock { $0.append("sweep") }
                return []
            },
            close: {
                close.withLock { $0 += 1 }
                order.withLock { $0.append("close") }
            })
    }

    func remove() { box.remove() }

    func environment(
        policy: PeerPolicy = .debug(), ready: Shared<DaemonListener?>
    ) -> ServeEnvironment {
        let services = services
        let make = makeCount
        let order = order
        return ServeEnvironment(
            makeServices: { _ in
                make.withLock { $0 += 1 }
                return services
            },
            policy: { policy }, target: { _ in .anonymous },
            ready: { listener in
                order.withLock { $0.append("listen") }
                ready.withLock { $0 = listener }
            })
    }

    func runner(_ environment: ServeEnvironment) -> ForegroundRunner {
        ForegroundRunner(
            environment: box.environment,
            makeServices: { (_: ForegroundSetup) throws(AviaryError) -> any ForegroundServices in
                throw AviaryError(.internal, message: "not a build")
            },
            allowsDebugOptions: true, serveEnvironment: environment)
    }

    var arguments: [String] { ["serve"] + box.options }
}

/// A serve in a task, with its listener.
struct RunningServe {
    let task: Task<Int32, Never>
    let listener: DaemonListener

    /// Stops it as SIGTERM does (the task is cancelled) and returns the exit status.
    func stop() async -> Int32 {
        task.cancel()
        return await task.value
    }

    func connection(policy: PeerPolicy = .debug()) -> DaemonConnection {
        DaemonConnection(endpoint: listener.endpoint, policy: policy)
    }
}

/// Returns when the listener is open and, unless `waitForRecovery` is false, when the start-up
/// recovery has ended (the listener opens before it).
func startServe(
    _ fixture: ServeFixture, policy: PeerPolicy = .debug(), waitForRecovery: Bool = true
) async throws -> RunningServe {
    let ready = Shared<DaemonListener?>(nil)
    let runner = fixture.runner(fixture.environment(policy: policy, ready: ready))
    let arguments = fixture.arguments
    let task = Task { await runner.run(arguments) }
    for _ in 0..<500 {
        if let listener = ready.withLock({ $0 }) {
            let serving = RunningServe(task: task, listener: listener)
            guard waitForRecovery else { return serving }
            let connection = serving.connection()
            for _ in 0..<500 {
                if let info = try? await connection.hello(), !info.isStarting {
                    connection.close()
                    return serving
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            connection.close()
            task.cancel()
            throw AviaryError(.internal, message: "serve did not end its recovery")
        }
        try await Task.sleep(for: .milliseconds(20))
    }
    task.cancel()
    throw AviaryError(.internal, message: "serve did not open its listener: \(await task.value)")
}

func waitUntil(_ seconds: Double = 60, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

func validRequest() -> StartRunRequest {
    StartRunRequest(
        agentId: "claude-code", projectRoot: "/tmp/aviary-t14", workingFolder: "/tmp/aviary-t14")
}

/// A raw client: sends bytes the typed client never would.
final class RawClient: @unchecked Sendable {
    private final class Sink: NSObject, RunProgressSink {
        func runProgress(_ line: Data) {}
    }
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.withLock {
                defer { done = true }
                return !done
            }
        }
    }

    private let connection: NSXPCConnection

    init(_ endpoint: NSXPCListenerEndpoint) {
        connection = NSXPCConnection(listenerEndpoint: endpoint)
        connection.remoteObjectInterface = XPCInterface.daemon()
        connection.resume()
    }

    deinit { connection.invalidate() }

    /// The error of a `startRun` with these bytes, or nil when the call failed on the wire.
    func startRun(_ request: Data) async -> AviaryError? {
        await withCheckedContinuation { (continuation: CheckedContinuation<AviaryError?, Never>) in
            let once = Once()
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                if once.claim() { continuation.resume(returning: nil) }
            }
            guard let typed = proxy as? any AviaryDaemonProtocol else {
                continuation.resume(returning: nil)
                return
            }
            typed.startRun(request: request, progress: Sink()) { payload, terminal, error in
                try? terminal?.close()
                guard once.claim() else { return }
                continuation.resume(
                    returning: error.flatMap {
                        try? JSONDecoder().decode(AviaryError.self, from: $0)
                    })
            }
        }
    }
}

// MARK: Tests

@Suite(.ownThreads) struct ServeTests {
    // MARK: The happy path

    @Test func answersHelloStartListAndStop() async throws {
        let id = FakeRuns.newID()
        let fixture = try ServeFixture(stored: [FakeReader.run(id)])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()

        let info = try await client.hello()
        #expect(info.protocolVersion == ProtocolVersion.current)

        let lines = Shared<[String]>([])
        let started = try await client.startRun(
            validRequest(), progress: { line in lines.withLock { $0.append(line.text) } })
        #expect(started.reply.banner == "Aviary banner")
        #expect(started.reply.warnings == ["a warning"])
        let terminal = try #require(started.terminal)
        #expect(await waitUntil { !lines.withLock { $0 }.isEmpty })

        // The agent's side: a word goes in, the exit marker comes back.
        try terminal.write(contentsOf: Data("ping".utf8))
        let answer = try #require(try terminal.read(upToCount: 4))
        #expect(String(decoding: answer, as: UTF8.self) == "EXIT")
        try terminal.close()

        #expect(fixture.runs.started.withLock { $0.count } == 1)
        #expect(fixture.runs.started.withLock { $0[0].projectRoot } == "/tmp/aviary-t14")

        let listed = try await client.listRuns()
        #expect(listed.map(\.id) == [id.rawValue])
        #expect(listed[0].state == .interrupted)
        let one = try await client.getRun(id.rawValue)
        #expect(one.projectId == "web-app-91c2e0")

        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// A policy never stops the daemon itself. It starts, shows the runs and says why no
    /// run can start; runs that wait to come back wait on.
    @Test(arguments: [
        ("force: [\n", false),
        ("schema: 1\nkind: Policy\nid: acme\nversion: 3\nforce: {run: {ports: [\"80\"]}}\n", false),
        (
            "schema: 1\nkind: Policy\nid: acme\nversion: 3\ndefaults: {run: {ports: [\"80\"]}}\n",
            true
        ),
        ("schema: 1\nkind: Policy\nid: acme\nversion: 3\nallow: {run.vm.cpus: [four]}\n", true),
        ("schema: 1\nkind: Policy\nid: acme\nversion: 3\nallow: {run.guest.user: [root]}\n", true),
    ])
    func noPolicyStopsTheDaemon(_ policy: String, _ isValid: Bool) async throws {
        let id = FakeRuns.newID()
        let fixture = try ServeFixture(stored: [FakeReader.run(id)])
        defer { fixture.remove() }
        let path = fixture.box.sandbox.root + "/" + ConfigRoot.policyFileName
        try policy.write(toFile: path, atomically: true, encoding: .utf8)
        let serving = try await startServe(fixture)
        let client = serving.connection()
        #expect(try await client.listRuns().map(\.id) == [id.rawValue])
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
        #expect(fixture.runs.keptCalls.withLock { $0.contains("restart") } == isValid)
        let log = try String(
            contentsOf: URL(fileURLWithPath: fixture.box.dataRoot)
                .appendingPathComponent("logs/aviaryd.log"), encoding: .utf8)
        #expect(log.contains(path) == !isValid, "\(log)")
    }

    /// The stored result, what a row without one says, and the refusals.
    @Test func runResultAnswersForAnEndedRunOnly() async throws {
        let (task, session, live) = (FakeRuns.newID(), FakeRuns.newID(), FakeRuns.newID())
        var ended = FakeReader.run(task, state: .completed)
        ended.stats = .object([
            "taskResult": .object([
                "exitStatus": .int(3), "endReason": .string("exited"),
                "lastMessage": .string("done"), "isError": .bool(true),
                "refusedToolCalls": .int(2), "droppedOutputBytes": .int(5),
                "droppedErrorBytes": .int(0),
            ])
        ])
        let fixture = try ServeFixture(stored: [
            ended, FakeReader.run(session), FakeReader.run(live, state: .running),
        ])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()

        let reply = try await client.runResult(task.rawValue)
        #expect(
            reply
                == RunResultReply(
                    runId: task.rawValue, state: .completed,
                    result: RunResult(
                        exitStatus: 3, endReason: .exited, lastMessage: "done", isError: true,
                        refusedToolCalls: 2, droppedOutputBytes: 5)))
        let old = try await client.runResult(session.rawValue)
        #expect(old.state == .interrupted && old.result == RunResult(endReason: .interrupted))
        for (id, code) in [
            (live.rawValue, AviaryError.Code.invalidState),
            (FakeRuns.newID().rawValue, .notFound), ("../x", .notFound),
        ] {
            do {
                _ = try await client.runResult(id)
                Issue.record("runResult answered for \(id)")
            } catch {
                #expect((error as? AviaryError)?.code == code, "\(id): \(error)")
            }
        }
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func setRunLabelCleansTheTitleAndPassesThePin() async throws {
        let id = FakeRuns.newID()
        let fixture = try ServeFixture(stored: [FakeReader.run(id)])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()

        _ = try await client.setRunLabel(
            SetRunLabelRequest(
                runId: id.rawValue, title: "  Fix\u{0007} the\nlogin  ", pinned: true))
        _ = try await client.setRunLabel(
            SetRunLabelRequest(runId: id.rawValue, title: "   "))
        _ = try await client.setRunLabel(
            SetRunLabelRequest(runId: id.rawValue, clearTitle: true))
        _ = try await client.setRunLabel(SetRunLabelRequest(runId: id.rawValue, pinned: false))
        _ = try await client.setRunLabel(
            SetRunLabelRequest(runId: id.rawValue, title: String(repeating: "a", count: 300)))
        let stored = fixture.labels.withLock { $0 }
        #expect(stored.count == 5)
        #expect(stored[0] == "Fix thelogin|true")
        #expect(stored[1] == "<clear>|-")
        #expect(stored[2] == "<clear>|-")
        #expect(stored[3] == "-|false")
        #expect(stored[4] == String(repeating: "a", count: 200) + "|-")

        let unknown = FakeRuns.newID()
        await #expect(throws: AviaryError.self) {
            _ = try await client.setRunLabel(
                SetRunLabelRequest(runId: unknown.rawValue, title: "x"))
        }
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func theSummaryCarriesTheOutputFolderOfListAndGet() async throws {
        let id = FakeRuns.newID()
        let fixture = try ServeFixture(
            stored: [FakeReader.run(id)], outputFolder: "/data/runs/r1/workspace",
            notes: ["The earlier state was kept."])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        // `getRun` carries the notes.
        #expect(try await client.getRun(id.rawValue).notes == ["The earlier state was kept."])
        #expect(try await client.listRuns().first?.outputFolder == "/data/runs/r1/workspace")
        #expect(try await client.getRun(id.rawValue).outputFolder == "/data/runs/r1/workspace")
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// List and get carry the stored `resumeOf`; a run that resumed none has nil.
    @Test func theSummaryCarriesTheRunItResumed() async throws {
        let first = FakeRuns.newID()
        let second = FakeRuns.newID()
        var resumed = FakeReader.run(second)
        resumed.resumeOf = first.rawValue
        let fixture = try ServeFixture(stored: [FakeReader.run(first), resumed])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let listed = try await client.listRuns()
        #expect(listed.first { $0.id == second.rawValue }?.resumeOf == first.rawValue)
        #expect(listed.first { $0.id == first.rawValue }?.resumeOf == nil)
        #expect(try await client.getRun(second.rawValue).resumeOf == first.rawValue)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// List and get carry the coordinator's resume refusal; a run it
    /// does not refuse has nil. The list asks once for the whole page.
    @Test func theSummaryCarriesTheResumeRefusal() async throws {
        let refused = FakeRuns.newID()
        let free = FakeRuns.newID()
        let runs = FakeRuns()
        let message =
            "The run \(refused.rawValue) cannot be resumed: no agent state of this "
            + "project is saved."
        runs.refusals.withLock { $0 = [refused: message] }
        let fixture = try ServeFixture(
            runs: runs, stored: [FakeReader.run(refused), FakeReader.run(free)])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let listed = try await client.listRuns()
        #expect(listed.first { $0.id == refused.rawValue }?.resumeRefusal == message)
        #expect(listed.first { $0.id == free.rawValue }?.resumeRefusal == nil)
        #expect(runs.refusalAsks.withLock { $0.count } == 1)
        #expect(try await client.getRun(refused.rawValue).resumeRefusal == message)
        #expect(try await client.getRun(free.rawValue).resumeRefusal == nil)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// `getRun` says `ending` only for a run recorded Running or Paused.
    @Test(arguments: [
        (RunState.running, true, true as Bool?), (.paused, true, true), (.running, false, false),
        (.interrupted, true, nil), (.completed, false, nil),
    ])
    func theSummarySaysEndingForALiveRunOnly(
        state: RunState, ending: Bool, expected: Bool?
    ) async throws {
        let id = FakeRuns.newID()
        let fixture = try ServeFixture(
            stored: [FakeReader.run(id, state: state)], ending: ending)
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        #expect(try await client.getRun(id.rawValue).ending == expected)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func aRunWithoutAFolderHasNoOutputFolder() async throws {
        let id = FakeRuns.newID()
        let fixture = try ServeFixture(stored: [FakeReader.run(id)])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        #expect(try await client.getRun(id.rawValue).outputFolder == nil)
        #expect(try await client.getRun(id.rawValue).notes.isEmpty)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test(arguments: [(false as Bool?, false), (true, true), (nil, true)])
    func theStartReplyCarriesTheTerminalFilterOfTheFrozenConfig(
        setting: Bool?, expected: Bool
    ) async throws {
        let id = FakeRuns.newID()
        var security: [String: RecordJSON] = [:]
        if let setting { security["terminalFilter"] = .bool(setting) }
        let config = RecordJSON.object(["security": .object(security)])
        let fixture = try ServeFixture(
            runs: FakeRuns(launchID: id),
            stored: [FakeReader.run(id, state: .running, effectiveConfig: config)])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest(), progress: { _ in })
        try? started.terminal?.close()
        #expect(started.reply.terminalFilter == expected)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func aRunWhoseRowCannotBeReadKeepsTheFilterOn() async throws {
        // The fake reader holds no row for the started run.
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest(), progress: { _ in })
        try? started.terminal?.close()
        #expect(started.reply.terminalFilter == true)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    // A detached start crosses the real XPC connection with no terminal handle.
    @Test func aDetachedStartRepliesWithNoTerminal() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        var request = validRequest()
        request.detached = true
        let started = try await client.startRun(request, progress: { _ in })
        #expect(started.terminal == nil)
        #expect(started.reply.banner == "Aviary banner")
        #expect(fixture.runs.started.withLock { $0.first?.detached } == true)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    // A client that goes away before the reply must not leave a run behind.
    @Test func aRunWhoseStarterWentAwayIsStopped() async throws {
        let runs = FakeRuns(startDelay: .milliseconds(600))
        let fixture = try ServeFixture(runs: runs)
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let pending = Task { try? await client.startRun(validRequest(), progress: { _ in }) }
        #expect(await waitUntil { !runs.active.withLock { $0 }.isEmpty })
        client.close()
        #expect(await waitUntil { !runs.stopped.withLock { $0 }.isEmpty })
        #expect(runs.active.withLock { $0.isEmpty })
        _ = await pending.value
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// A resume that met the live run of its chain answers
    /// with its id and no terminal, and that run is not stopped when the client goes away.
    @Test func aResumeAnsweredWithTheLiveRunOfItsChainSaysSoAndNeverStopsIt() async throws {
        let runs = FakeRuns(startDelay: .milliseconds(300))
        let live = FakeRuns.newID()
        runs.liveAnswer.withLock { $0 = live }
        runs.active.withLock { $0 = [live] }
        let fixture = try ServeFixture(runs: runs)
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest(), progress: { _ in })
        #expect(started.reply.runId == live.rawValue)
        #expect(started.reply.liveRun == true)
        #expect(started.terminal == nil)
        // A client that goes away before the answer leaves the live run alone.
        let gone = serving.connection()
        let pending = Task { try? await gone.startRun(validRequest(), progress: { _ in }) }
        #expect(await waitUntil { runs.started.withLock { $0.count } == 2 })
        gone.close()
        _ = await pending.value
        try await Task.sleep(for: .milliseconds(500))
        #expect(runs.stopped.withLock { $0.isEmpty })
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func aRunWhoseStarterStaysIsNotStopped() async throws {
        let runs = FakeRuns(startDelay: .milliseconds(100))
        let fixture = try ServeFixture(runs: runs)
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest(), progress: { _ in })
        try? started.terminal?.close()
        try await Task.sleep(for: .milliseconds(200))
        #expect(runs.stopped.withLock { $0.isEmpty })
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func stopRunReturnsTheSummary() async throws {
        let runs = FakeRuns()
        let id = FakeRuns.newID()
        runs.active.withLock { $0 = [id] }
        let fixture = try ServeFixture(runs: runs, stored: [FakeReader.run(id)])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let summary = try await client.stopRun(id.rawValue)
        #expect(summary.id == id.rawValue)
        #expect(runs.stopped.withLock { $0 } == [id])
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func pauseRunPausesARunningRun() async throws {
        let runs = FakeRuns()
        let id = FakeRuns.newID()
        runs.active.withLock { $0 = [id] }
        let fixture = try ServeFixture(runs: runs, stored: [FakeReader.run(id)])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let summary = try await client.pauseRun(id.rawValue)
        #expect(summary.id == id.rawValue)
        #expect(runs.paused.withLock { $0 } == [id])
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    /// Negative test: an ended run is refused with `invalidState`, an unknown or malformed id
    /// with `notFound`, and nothing is paused.
    @Test func pauseRunRefusesARunThatIsNotRunning() async throws {
        let runs = FakeRuns()
        let ended = FakeRuns.newID()
        let fixture = try ServeFixture(runs: runs, stored: [FakeReader.run(ended)])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        do {
            _ = try await client.pauseRun(ended.rawValue)
            Issue.record("an ended run was paused")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
        }
        for text in [FakeRuns.newID().rawValue, "../../etc/passwd", ""] {
            do {
                _ = try await client.pauseRun(text)
                Issue.record("pauseRun of \"\(text)\" did not fail")
            } catch let error as AviaryError {
                #expect(error.code == .notFound)
            }
        }
        #expect(runs.paused.withLock { $0 }.isEmpty)
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func recoversBeforeItListens() async throws {
        let order = Shared<[String]>([])
        let runs = FakeRuns(recovered: [FakeRuns.newID()], order: order)
        let fixture = try ServeFixture(runs: runs, order: order)
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        #expect(runs.recoverCalls.withLock { $0 } == 1)
        #expect(fixture.box.capture.errorText.contains("Interrupted"))
        #expect(await serving.stop() == DaemonExit.success)
        // The kept runs come back after the recovery, and none after a stop has begun.
        #expect(runs.keptCalls.withLock { $0 } == ["restart", "stop", "ended"])
    }

    /// The spool files a stopped daemon left are removed before the recovery.
    @Test func removesSpoolsBeforeTheRecovery() async throws {
        let order = Shared<[String]>([])
        let runs = FakeRuns(recovered: [FakeRuns.newID()], order: order)
        let fixture = try ServeFixture(
            runs: runs, order: order,
            removeSpools: { order.withLock { $0.append("losses") } })
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let seen = order.withLock { $0 }
        let losses = try #require(seen.firstIndex(of: "losses"))
        let recover = try #require(seen.firstIndex(of: "recover"))
        #expect(losses < recover)
        #expect(await serving.stop() == DaemonExit.success)
    }

    // MARK: The lock

    @Test func aSecondServeOnOneRootExits75() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)

        // The second serve gets the same folders, so it meets the first one's lock.
        let ready = Shared<DaemonListener?>(nil)
        let runner = fixture.runner(fixture.environment(ready: ready))
        let status = await runner.run(fixture.arguments)
        #expect(status == DaemonExit.unavailable)
        #expect(fixture.box.capture.errorText.contains("already running"))
        // Only the first serve made services.
        #expect(fixture.makeCount.withLock { $0 } == 1)
        #expect(ready.withLock { $0 } == nil)
        #expect(await serving.stop() == DaemonExit.success)
    }

    // MARK: Negative tests at the trust boundary

    @Test func aPeerThePolicyRefusesGetsNoAnswer() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        // The daemon accepts only another user id, so this process is refused.
        let serving = try await startServe(
            fixture, policy: .sameUser(uid: geteuid() &+ 1), waitForRecovery: false)
        let client = serving.connection()
        await #expect(throws: (any Error).self) { _ = try await client.hello() }
        await #expect(throws: (any Error).self) { _ = try await client.startRun(validRequest()) }
        #expect(fixture.runs.started.withLock { $0.isEmpty })
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func aMalformedRequestGetsAnErrorAndTheDaemonStaysUp() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let raw = RawClient(serving.listener.endpoint)

        let garbage = await raw.startRun(Data("not json {{{".utf8))
        #expect(garbage != nil)

        let wrongShape = await raw.startRun(Data("{\"agentId\": 7}".utf8))
        #expect(wrongShape != nil)

        // Over the limit: more than the daemon reads.
        let huge = await raw.startRun(
            Data(repeating: 0x20, count: DaemonAPI.Limit.requestBytes + 1))
        #expect(huge?.code == .invalidState)

        // A terminal size that would not fit the 16-bit frame fields.
        var wide = validRequest()
        wide.columns = 70_000
        let wideError = await raw.startRun(try XPCEnvelope.encode(wide))
        #expect(wideError?.code == .invalidState)

        // None of them reached the coordinator, and the daemon still answers.
        #expect(fixture.runs.started.withLock { $0.isEmpty })
        let client = serving.connection()
        _ = try await client.hello()
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func requestFieldsAreBounded() throws {
        func refuses(_ change: (inout StartRunRequest) -> Void) throws -> Bool {
            var request = validRequest()
            change(&request)
            do {
                _ = try DaemonAPI.parse(startRequest: try XPCEnvelope.encode(request))
                return false
            } catch {
                return error.code == .invalidState
            }
        }
        #expect(try !refuses { _ in })
        // What the guest would refuse after the VM has booted is refused here.
        #expect(try !refuses { $0.arguments = [String(repeating: "a", count: 1024)] })
        #expect(try refuses { $0.arguments = [String(repeating: "a", count: 1025)] })
        #expect(try refuses { $0.arguments = ["fix\u{1B}[2J"] })
        #expect(try !refuses { $0.arguments = ["two\nlines\tand tab"] })
        #expect(try refuses { $0.arguments = Array(repeating: "x", count: 49) })
        #expect(try !refuses { $0.arguments = Array(repeating: "x", count: 48) })
        #expect(try refuses { $0.agentId = "" })
        #expect(try refuses { $0.projectRoot = "relative/path" })
        #expect(try refuses { $0.workingFolder = "/a\0b" })
        #expect(try refuses { $0.columns = 0 })
        #expect(try refuses { $0.rows = Int.max })
        #expect(try refuses { $0.term = "xterm\u{1B}[31m" })
        #expect(try refuses { $0.environment = ["A=B": "x"] })
        #expect(try refuses { $0.environment = ["A": "x\0y"] })
        #expect(try refuses { $0.arguments = Array(repeating: "a", count: 5000) })
        #expect(try refuses { $0.cpus = 0 })
        #expect(try refuses { $0.cpus = 100_000 })
        #expect(try refuses { $0.imageVersion = -1 })
        #expect(try refuses { $0.memory = String(repeating: "9", count: 100) })
    }

    @Test func stopRunOfAnUnknownIdIsNotFound() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        for text in [
            FakeRuns.newID().rawValue, "../../etc/passwd", "", String(repeating: "x", count: 5000),
        ] {
            do {
                _ = try await client.stopRun(text)
                Issue.record("stopRun of \"\(text.prefix(20))\" did not fail")
            } catch let error as AviaryError {
                #expect(error.code == .notFound)
                // The reply never echoes a long id back.
                #expect(error.message.count < 200)
            }
        }
        let unknown = FakeRuns.newID()
        await #expect(throws: AviaryError.self) { _ = try await client.getRun(unknown.rawValue) }
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func listRunsRefusesAnOutOfRangePage() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        for page in [
            RunListRequest(limit: 0), RunListRequest(limit: 1_000_000), RunListRequest(offset: -1),
        ] {
            do {
                _ = try await client.listRuns(page)
                Issue.record("listRuns accepted a page it should refuse")
            } catch let error as AviaryError {
                #expect(error.code == .invalidState)
            }
        }
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func aConfigPathOutsideTheRootIsRefused() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let raw = NSXPCConnection(listenerEndpoint: serving.listener.endpoint)
        raw.remoteObjectInterface = XPCInterface.daemon()
        raw.resume()
        defer { raw.invalidate() }
        let error: AviaryError? = await withCheckedContinuation { continuation in
            let proxy = raw.remoteObjectProxyWithErrorHandler { _ in
                continuation.resume(returning: nil)
            }
            guard let typed = proxy as? any AviaryDaemonProtocol else {
                continuation.resume(returning: nil)
                return
            }
            typed.readConfigFile(path: "/etc/passwd") { _, error in
                continuation.resume(
                    returning: error.flatMap {
                        try? JSONDecoder().decode(AviaryError.self, from: $0)
                    })
            }
        }
        #expect(error?.code == .notFound)
        #expect(await serving.stop() == DaemonExit.success)
    }

    // MARK: The terminal descriptor

    @Test func theDaemonsCopyOfTheTerminalIsClosedAfterTheReply() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest())
        let terminal = try #require(started.terminal)
        let relay = try #require(fixture.runs.relays.withLock { $0.first })
        // The client still holds the end, so the relay's end sees no end of stream yet.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!relay.sawEOF.withLock { $0 })
        // When the client closes, the relay's end sees the end of stream. It does so only when
        // no other copy of the client's end is open, the daemon's included.
        try terminal.close()
        #expect(await waitUntil { relay.sawEOF.withLock { $0 } })
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    // MARK: attachRun

    @Test func attachRunGivesOneMoreTerminalAndDropsTheDaemonsCopy() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        let started = try await client.startRun(validRequest())
        let runId = try #require(RunID(rawValue: started.reply.runId))
        let second = try await client.attachRun(runId.rawValue)
        #expect(fixture.runs.attached.withLock { $0 } == [runId])
        let relay = try #require(fixture.runs.relays.withLock { $0.count == 2 ? $0[1] : nil })
        try second.write(contentsOf: Data("ping".utf8))
        #expect(await waitUntil { !relay.received.withLock { $0 }.isEmpty })
        try await Task.sleep(for: .milliseconds(200))
        #expect(!relay.sawEOF.withLock { $0 })
        try second.close()
        #expect(await waitUntil { relay.sawEOF.withLock { $0 } })
        try started.terminal?.close()
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func attachRunRefusesARunThatIsNotRunning() async throws {
        let ended = FakeRuns.newID()
        let fixture = try ServeFixture(stored: [FakeReader.run(ended)])
        defer { fixture.remove() }
        let starting = FakeRuns.newID()
        fixture.runs.active.withLock { $0.append(starting) }
        fixture.runs.notRunning.withLock { $0 = [starting] }
        let serving = try await startServe(fixture)
        let client = serving.connection()
        // Not Running in the coordinator, and ended (only the database knows it).
        for id in [starting, ended] {
            do {
                _ = try await client.attachRun(id.rawValue)
                Issue.record("a run that is not Running was attached")
            } catch let error as AviaryError {
                #expect(error.code == .invalidState)
            }
        }
        for text in [FakeRuns.newID().rawValue, "not-an-id", String(repeating: "x", count: 5000)] {
            do {
                _ = try await client.attachRun(text)
                Issue.record("an unknown run was attached")
            } catch let error as AviaryError {
                #expect(error.code == .notFound)
                #expect(error.message.count < 200)
            }
        }
        #expect(fixture.runs.relays.withLock { $0.isEmpty })
        client.close()
        #expect(await serving.stop() == DaemonExit.success)
    }

    // MARK: Stop

    @Test func aStopEndsActiveRunsThenClosesThenExits0() async throws {
        let order = Shared<[String]>([])
        let runs = FakeRuns(order: order)
        let a = FakeRuns.newID()
        let b = FakeRuns.newID()
        runs.active.withLock { $0 = [a, b] }
        let fixture = try ServeFixture(runs: runs, order: order)
        defer { fixture.remove() }
        let serving = try await startServe(fixture)

        let status = await serving.stop()
        #expect(status == DaemonExit.success)
        #expect(Set(runs.stopped.withLock { $0 }) == [a, b])
        // The listener, the recovery of runs and builds, the sweep, both stops, then the close.
        #expect(
            order.withLock { $0 }
                == ["listen", "recover", "builds", "sweep", "stop", "stop", "close"])
        #expect(fixture.closeCalls.withLock { $0 } == 1)
        // The listener is closed: a new client gets no answer.
        let late = serving.connection()
        await #expect(throws: (any Error).self) { _ = try await late.hello() }
        late.close()
    }

    @Test func theStopFunctionEndsEveryActiveRun() async {
        let runs = FakeRuns()
        let ids = (0..<3).map { _ in FakeRuns.newID() }
        runs.active.withLock { $0 = ids }
        await ServeShutdown.stopActiveRuns(runs, startsInFlight: { 0 }, log: { _ in })
        #expect(Set(runs.stopped.withLock { $0 }) == Set(ids))
        #expect(runs.activeRuns.isEmpty)
    }

    @Test func aRunThatCannotBeStoppedDoesNotHoldUpTheOthers() async {
        final class Stubborn: RunControlling {
            let good = FakeRuns()
            let bad = FakeRuns.newID()
            var activeRuns: [RunID] { good.activeRuns + remaining.withLock { $0 } }
            func attach(_ id: RunID) async throws(AviaryError) -> FileHandle {
                throw AviaryError(.internal, message: "unused")
            }
            let remaining = Shared<[RunID]>([])
            let logged = Shared<[String]>([])
            init() { remaining.withLock { $0 = [bad] } }
            func start(
                _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
            ) async throws(AviaryError) -> RunLaunch {
                throw AviaryError(.internal, message: "unused")
            }
            func stop(_ id: RunID) async throws(AviaryError) {
                if id == bad {
                    remaining.withLock { $0.removeAll() }
                    throw AviaryError(.internal, message: "stuck")
                }
                try await good.stop(id)
            }
            func recover() async throws(AviaryError) -> [RunID] { [] }
        }
        let runs = Stubborn()
        let ok = FakeRuns.newID()
        runs.good.active.withLock { $0 = [ok] }
        let logged = runs.logged
        await ServeShutdown.stopActiveRuns(
            runs, startsInFlight: { 0 }, log: { line in logged.withLock { $0.append(line) } })
        #expect(runs.good.stopped.withLock { $0 } == [ok])
        #expect(logged.withLock { $0.count } == 1)
    }

    /// The person's stop takes the mark of a kept run off; the daemon's own must not.
    @Test func theDaemonsStopIsNotThePersons() async {
        let runs = FakeRuns()
        let id = FakeRuns.newID()
        runs.active.withLock { $0 = [id] }
        await ServeShutdown.stopActiveRuns(runs, startsInFlight: { 0 }, log: { _ in })
        #expect(runs.shutdownStops.withLock { $0 } == [id])
    }

    @Test func aRunStartedWhileStoppingIsRefused() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let state = ServeState()
        state.beginStop()
        let api = DaemonAPI(services: fixture.services, state: state)
        let error: AviaryError? = await withCheckedContinuation { continuation in
            api.startRun(
                request: (try? XPCEnvelope.encode(validRequest())) ?? Data(),
                progress: NullProgress()
            ) { _, terminal, error in
                try? terminal?.close()
                continuation.resume(
                    returning: error.flatMap {
                        try? JSONDecoder().decode(AviaryError.self, from: $0)
                    })
            }
        }
        #expect(error?.code == .invalidState)
        #expect(error?.isDaemonStopping == true)
        #expect(fixture.runs.started.withLock { $0.isEmpty })
    }

    // MARK: Builds and staging are recovered; after the listener opens

    @Test func buildsAreRecoveredAndStagingSweptAfterTheListenerOpens() async throws {
        let order = Shared<[String]>([])
        let fixture = try ServeFixture(order: order, builds: ["build-1"])
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let seen = order.withLock { $0 }
        #expect(Array(seen.prefix(4)) == ["listen", "recover", "builds", "sweep"])
        #expect(fixture.box.capture.errorText.contains("build-1"))
        #expect(await serving.stop() == DaemonExit.success)
    }

    @Test func aFailedBuildRecoveryKeepsServingAndAnswersEachCallWithTheError() async throws {
        let fixture = try ServeFixture(
            buildRecoveryError: AviaryError(.internal, message: "disk"))
        defer { fixture.remove() }
        let serving = try await startServe(fixture)
        let connection = serving.connection()
        defer { connection.close() }
        let info = try await connection.hello()
        #expect(!info.isStarting)
        do {
            _ = try await connection.listRuns()
            Issue.record("the call should have failed with the recovery error")
        } catch let error as AviaryError {
            #expect(error.message == "disk")
        }
        #expect(await serving.stop() == DaemonExit.success)
        #expect(fixture.closeCalls.withLock { $0 } == 1)
    }

    // MARK: A Debug serve needs its own root

    @Test func aDebugServeWithoutARootIsRefusedAndTouchesNothing() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let ready = Shared<DaemonListener?>(nil)
        let runner = fixture.runner(fixture.environment(ready: ready))
        for arguments in [["serve"], ["serve", "--data-root", fixture.box.dataRoot]] {
            #expect(await runner.run(arguments) == DaemonExit.usage)
        }
        #expect(fixture.box.capture.errorText.contains("--root"))
        #expect(fixture.makeCount.withLock { $0 } == 0)
        #expect(ready.withLock { $0 } == nil)
    }

    // MARK: The stop has a deadline, a second signal and counts starts

    /// A coordinator whose stop never ends until it is cancelled.
    final class Hanging: RunControlling {
        let id = FakeRuns.newID()
        let entered = Shared(false)
        var activeRuns: [RunID] { [id] }
        func attach(_ id: RunID) async throws(AviaryError) -> FileHandle {
            throw AviaryError(.internal, message: "unused")
        }
        func start(
            _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
        ) async throws(AviaryError) -> RunLaunch {
            throw AviaryError(.internal, message: "unused")
        }
        func stop(_ id: RunID) async throws(AviaryError) {
            entered.withLock { $0 = true }
            try? await Task.sleep(for: .seconds(3600))
        }
        func recover() async throws(AviaryError) -> [RunID] { [] }
    }

    private func hangingFixture() throws -> (ServeFixture, Hanging) {
        let fixture = try ServeFixture()
        let hanging = Hanging()
        return (fixture, hanging)
    }

    private func serveWithHangingStop(
        deadline: Duration, signals: Shared<(@Sendable () -> Void)?>, hanging: Hanging,
        fixture: ServeFixture
    ) async throws -> RunningServe {
        var changed = fixture.services
        changed.runs = hanging
        let services = changed
        let ready = Shared<DaemonListener?>(nil)
        var environment = fixture.environment(ready: ready)
        environment.makeServices = { _ in services }
        environment.stopDeadline = deadline
        environment.stopSignals = { handler in
            signals.withLock { $0 = handler }
            return {}
        }
        let runner = fixture.runner(environment)
        let arguments = fixture.arguments
        let task = Task { await runner.run(arguments) }
        let listening = await waitUntil { ready.withLock { $0 } != nil }
        guard listening, let listener = ready.withLock({ $0 }) else {
            task.cancel()
            throw AviaryError(.internal, message: "serve did not listen")
        }
        return RunningServe(task: task, listener: listener)
    }

    @Test func aStopThatTakesTooLongEndsAtTheDeadlineWithoutClosingTheDatabase() async throws {
        let (fixture, hanging) = try hangingFixture()
        defer { fixture.remove() }
        let signals = Shared<(@Sendable () -> Void)?>(nil)
        let serving = try await serveWithHangingStop(
            deadline: .milliseconds(200), signals: signals, hanging: hanging, fixture: fixture)
        #expect(await serving.stop() == DaemonExit.failure)
        #expect(hanging.entered.withLock { $0 })
        #expect(fixture.closeCalls.withLock { $0 } == 0)
        #expect(fixture.box.capture.errorText.contains("did not stop cleanly"))
    }

    @Test func aSecondSignalEndsAStuckStopAtOnce() async throws {
        let (fixture, hanging) = try hangingFixture()
        defer { fixture.remove() }
        let signals = Shared<(@Sendable () -> Void)?>(nil)
        // An hour: only the second signal can end this stop in time.
        let serving = try await serveWithHangingStop(
            deadline: .seconds(3600), signals: signals, hanging: hanging, fixture: fixture)
        serving.task.cancel()
        #expect(
            await waitUntil { hanging.entered.withLock { $0 } && signals.withLock { $0 } != nil })
        let fire = try #require(signals.withLock { $0 })
        fire()
        #expect(await serving.task.value == DaemonExit.failure)
    }

    @Test func theDeadlineAndTheForceEndTheRaceAndAFinishedJobWins() async {
        let quiet: @Sendable (String) -> Void = { _ in }
        let finished = await ServeShutdown.run(
            deadline: .seconds(3600), force: ForceStop(), log: quiet, work: {})
        #expect(finished)
        let late = await ServeShutdown.run(
            deadline: .milliseconds(50), force: ForceStop(), log: quiet,
            work: { try? await Task.sleep(for: .seconds(3600)) })
        #expect(!late)
        let forced = ForceStop()
        forced.fire()
        let cut = await ServeShutdown.run(
            deadline: .seconds(3600), force: forced, log: quiet,
            work: { try? await Task.sleep(for: .seconds(3600)) })
        #expect(!cut)
    }

    @Test func aStartStillInFlightIsWaitedForAndItsRunIsStopped() async {
        let runs = FakeRuns()
        let late = FakeRuns.newID()
        let inFlight = Shared(1)
        let task = Task {
            try? await Task.sleep(for: .milliseconds(100))
            // The start ends: its run now exists, then the count drops.
            runs.active.withLock { $0 = [late] }
            inFlight.withLock { $0 = 0 }
        }
        await ServeShutdown.stopActiveRuns(
            runs, startsInFlight: { inFlight.withLock { $0 } }, log: { _ in })
        await task.value
        #expect(runs.stopped.withLock { $0 } == [late])
    }

    @Test func theStateCountsStartsAndRefusesNewOnesOnceStopping() {
        let state = ServeState()
        #expect(state.beginStart())
        #expect(state.startsInFlight == 1)
        state.beginStop()
        #expect(!state.beginStart())
        #expect(state.startsInFlight == 1)
        state.endStart()
        #expect(state.startsInFlight == 0)
    }

    @Test func aStartRunInsideTheCoordinatorIsCountedUntilItReturns() async throws {
        final class Gated: RunControlling {
            let open = Shared(false)
            let inside = Shared(false)
            var activeRuns: [RunID] { [] }
            func attach(_ id: RunID) async throws(AviaryError) -> FileHandle {
                throw AviaryError(.internal, message: "unused")
            }
            func start(
                _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
            ) async throws(AviaryError) -> RunLaunch {
                inside.withLock { $0 = true }
                while !open.withLock({ $0 }) { await steadyPause(.milliseconds(10)) }
                throw AviaryError(.internal, message: "refused")
            }
            func stop(_ id: RunID) async throws(AviaryError) {}
            func recover() async throws(AviaryError) -> [RunID] { [] }
        }
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let gated = Gated()
        var changed = fixture.services
        changed.runs = gated
        let state = ServeState()
        let api = DaemonAPI(services: changed, state: state)
        let finished = Shared(false)
        api.startRun(
            request: (try? XPCEnvelope.encode(validRequest())) ?? Data(), progress: NullProgress()
        ) { _, terminal, _ in
            try? terminal?.close()
            finished.withLock { $0 = true }
        }
        #expect(await waitUntil { gated.inside.withLock { $0 } })
        #expect(state.startsInFlight == 1)
        gated.open.withLock { $0 = true }
        #expect(await waitUntil { finished.withLock { $0 } })
        #expect(state.startsInFlight == 0)
    }

    @Test func aChosenImageVersionIsRefused() throws {
        var request = validRequest()
        request.imageVersion = 3
        #expect(throws: AviaryError.self) {
            _ = try DaemonAPI.parse(startRequest: try XPCEnvelope.encode(request))
        }
    }

    // MARK: Start-up refusals

    @Test func aProgramWhoseSignatureCannotBeReadDoesNotListen() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let ready = Shared<DaemonListener?>(nil)
        var environment = fixture.environment(ready: ready)
        environment.policy = { () throws(AviaryError) -> PeerPolicy in
            try PeerPolicy.forThisProgram { () throws(AviaryError) -> String? in
                throw AviaryError(.internal, message: "unreadable")
            }
        }
        let status = await fixture.runner(environment).run(fixture.arguments)
        #expect(status == DaemonExit.failure)
        #expect(ready.withLock { $0 } == nil)
        #expect(fixture.makeCount.withLock { $0 } == 0)
    }

    @Test func aFailedRunRecoveryKeepsServingAndAnswersEachCallWithTheError() async throws {
        final class Failing: RunControlling {
            var activeRuns: [RunID] { [] }
            func attach(_ id: RunID) async throws(AviaryError) -> FileHandle {
                throw AviaryError(.internal, message: "unused")
            }
            func start(
                _ request: StartRunRequest, progress: @escaping @Sendable (RunProgress) -> Void
            ) async throws(AviaryError) -> RunLaunch {
                throw AviaryError(.internal, message: "unused")
            }
            func stop(_ id: RunID) async throws(AviaryError) {}
            func recover() async throws(AviaryError) -> [RunID] {
                throw AviaryError(.internal, message: "disk")
            }
        }
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        var changed = fixture.services
        changed.runs = Failing()
        let services = changed
        let ready = Shared<DaemonListener?>(nil)
        let environment = ServeEnvironment(
            makeServices: { _ in services }, policy: { .debug() }, target: { _ in .anonymous },
            ready: { listener in ready.withLock { $0 = listener } })
        let runner = fixture.runner(environment)
        let arguments = fixture.arguments
        let task = Task { await runner.run(arguments) }
        #expect(await waitUntil { ready.withLock { $0 } != nil })
        guard let listener = ready.withLock({ $0 }) else {
            task.cancel()
            return
        }
        let serving = RunningServe(task: task, listener: listener)
        let connection = serving.connection()
        defer { connection.close() }
        // The gate opens on the failure: `hello` stops saying "starting", other calls fail.
        var info: DaemonInfo?
        for _ in 0..<500 where info?.isStarting != false {
            info = try? await connection.hello()
            if info?.isStarting != false { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(info?.isStarting == false)
        do {
            _ = try await connection.listRuns()
            Issue.record("the call should have failed with the recovery error")
        } catch let error as AviaryError {
            #expect(error.message == "disk")
        }
        #expect(await serving.stop() == DaemonExit.success)
        #expect(fixture.closeCalls.withLock { $0 } == 1)
    }

    // MARK: Arguments and names

    @Test func theServeCommandParses() throws {
        #expect(
            try ForegroundArguments.parse(["serve"], allowsDebugOptions: true)
                == .serve(options: ForegroundOptions()))
        let parsed = try ForegroundArguments.parse(
            ["serve", "--root", "/r", "--data-root", "/d"], allowsDebugOptions: true)
        #expect(parsed == .serve(options: ForegroundOptions(configRoot: "/r", dataRoot: "/d")))
        #expect(throws: ForegroundUsageError.self) {
            try ForegroundArguments.parse(["serve", "--root", "/r"], allowsDebugOptions: false)
        }
        #expect(throws: ForegroundUsageError.self) {
            try ForegroundArguments.parse(["serve", "--project", "/p"], allowsDebugOptions: true)
        }
        #expect(throws: ForegroundUsageError.self) {
            try ForegroundArguments.parse(["serve", "extra"], allowsDebugOptions: true)
        }
    }

    @Test func theServiceNameFollowsTheRoot() {
        #expect(ServeEnvironment.live.target(nil) == .machService(ServiceName.release))
        #if DEBUG
            #expect(
                ServeEnvironment.live.target("/tmp/root")
                    == .machService(ServiceName.debug(root: "/tmp/root")))
        #endif
    }
}

final class NullProgress: NSObject, RunProgressSink {
    func runProgress(_ line: Data) {}
}

/// A credential store that shows only what the daemon lists, and counts every other call: a
/// call to `set` is the one way a secret could pass through it.
final class FakeCredentialListing: CredentialManaging {
    let summaries: [CredentialSummary]
    let secretCalls = Shared(0)

    init(_ summaries: [CredentialSummary]) { self.summaries = summaries }

    func set(_ credential: CheckedCredential, secret: Secret) async throws(AviaryError)
        -> CredentialSummary
    {
        secretCalls.withLock { $0 += 1 }
        throw AviaryError(.internal, message: "not used")
    }

    func remove(_ slot: SlotName) async throws(AviaryError) {
        secretCalls.withLock { $0 += 1 }
    }

    func list() async throws(AviaryError) -> [CredentialSummary] { summaries }
}

@Suite("signInWays API", .ownThreads) struct SignInWaysAPITests {
    static let secretText = "sk-ant-oat01-SECRETVALUE0123456789"

    static let credential = RunAgentCredential(
        slot: "anthropic", hosts: ["api.anthropic.com"],
        choices: [
            .init(
                id: "api-key", title: "API key", environment: "ANTHROPIC_API_KEY",
                header: "x-api-key", format: "{secret}"),
            .init(
                id: "subscription", title: "Claude subscription",
                environment: "CLAUDE_CODE_OAUTH_TOKEN", header: "authorization",
                format: "Bearer {secret}",
                setup: .hostCommand(argv: ["claude", "setup-token"], tokenPrefix: "sk-ant-oat01-"),
                hint: "Needs a plan"),
        ])

    static func summary(_ slot: String, header: String, prefix: String) -> CredentialSummary {
        CredentialSummary(
            slot: slot, label: "Anthropic", kind: .header, header: header, formatPrefix: prefix,
            hosts: ["api.anthropic.com"], placeholderPrefix: "sk-ant-", hasSecret: true,
            createdAt: 1)
    }

    func ask(_ services: ServeServices, agent: String) async -> (Data?, Data?) {
        let api = DaemonAPI(services: services, state: ServeState())
        let request = try! XPCEnvelope.encode(SignInWaysRequest(agentId: agent))
        return await withCheckedContinuation { continuation in
            api.signInWays(request: request) { payload, error in
                continuation.resume(returning: (payload, error))
            }
        }
    }

    @Test func listsTheWaysWithTheirStateAndNeverASecret() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        let store = FakeCredentialListing([
            Self.summary("anthropic-subscription", header: "authorization", prefix: "Bearer ")
        ])
        var services = fixture.services
        services.credentials = store
        services.agentCredentials = { $0 == "claude-code" ? [Self.credential] : nil }

        let reply = await ask(services, agent: "claude-code")
        let decoded = try XPCEnvelope.decodeReply(
            SignInWaysReply.self, payload: reply.0, error: reply.1)
        #expect(decoded.current == "subscription")
        #expect(decoded.ways.map(\.id) == ["api-key", "subscription"])
        #expect(decoded.ways.map(\.state) == [.empty, .stored])
        #expect(decoded.ways[1].slot == "anthropic-subscription")
        #expect(
            decoded.ways[1].setup
                == .hostCommand(argv: ["claude", "setup-token"], tokenPrefix: "sk-ant-oat01-"))
        #expect(decoded.ways[1].hint == "Needs a plan")
        for part in [reply.0, reply.1].compactMap({ $0 }) {
            #expect(part.range(of: Data(Self.secretText.utf8)) == nil)
        }
        #expect(store.secretCalls.withLock { $0 } == 0)
    }

    @Test func anUnknownAgentIsNotFound() async throws {
        let fixture = try ServeFixture()
        defer { fixture.remove() }
        var services = fixture.services
        services.agentCredentials = { _ in nil }
        let reply = await ask(services, agent: "nobody")
        #expect(reply.0 == nil)
        let error = try XPCEnvelope.decode(AviaryError.self, from: try #require(reply.1))
        #expect(error.code == .notFound)
    }
}
