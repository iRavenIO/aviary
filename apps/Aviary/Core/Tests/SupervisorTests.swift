import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A process runner that records calls and starts nothing.
final class FakeRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var loaded: Bool
    var bootstrapStatus: Int32 = 0
    var childStatus: Int32 = 0
    var childLines: [String] = []
    /// The `program = ` line `launchctl print` shows for a loaded job; nil prints no such line.
    var loadedProgram: String?
    /// When true the child ends only after `cancel()`.
    var childWaitsForCancel = false
    private(set) var child: FakeChild?

    init(loaded: Bool = false) { self.loaded = loaded }

    var calls: [[String]] { lock.withLock { _calls } }

    func run(_ executable: String, _ arguments: [String]) async throws -> ProcessResult {
        lock.withLock { _calls.append([executable] + arguments) }
        switch arguments.first {
        case "print":
            let (isLoaded, program) = lock.withLock { (loaded, loadedProgram) }
            let text = program.map { "gui/501/x = {\n\tactive count = 1\n\tprogram = \($0)\n}\n" }
            return ProcessResult(status: isLoaded ? 0 : 113, output: text ?? "")
        case "bootout":
            lock.withLock { loaded = false }
            return ProcessResult(status: 0, output: "")
        case "bootstrap":
            if bootstrapStatus == 0 { lock.withLock { loaded = true } }
            return ProcessResult(status: bootstrapStatus, output: "boom")
        default: return ProcessResult(status: 0, output: "")
        }
    }

    func start(_ executable: String, _ arguments: [String]) throws -> RunningChild {
        lock.withLock { _calls.append(["START", executable] + arguments) }
        let made = FakeChild(
            lines: childLines, status: childStatus, waitsForCancel: childWaitsForCancel)
        lock.withLock { child = made }
        return made
    }
}

final class FakeChild: RunningChild, @unchecked Sendable {
    let lines: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let exit: AsyncStream<Int32>
    private let exitContinuation: AsyncStream<Int32>.Continuation
    private let status: Int32
    private let lock = NSLock()
    private var _cancelled = false

    init(lines: [String], status: Int32, waitsForCancel: Bool) {
        let (stream, cont) = AsyncStream<String>.makeStream()
        let (exitStream, exitCont) = AsyncStream<Int32>.makeStream()
        self.lines = stream
        self.continuation = cont
        self.exit = exitStream
        self.exitContinuation = exitCont
        self.status = status
        for line in lines { cont.yield(line) }
        if !waitsForCancel {
            cont.finish()
            exitCont.yield(status)
        }
    }

    var cancelled: Bool { lock.withLock { _cancelled } }

    func wait() async -> Int32 {
        for await value in exit { return value }
        return status
    }

    func cancel() {
        lock.withLock { _cancelled = true }
        continuation.finish()
        exitContinuation.yield(143)
    }
}

func temporaryFolder() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("aviary-core-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

struct Fixture {
    let base: URL
    let roots: PreviewRoots
    let contents: URL
    let runner: FakeRunner

    init(loaded: Bool = false) throws {
        base = try temporaryFolder()
        let home = base.appendingPathComponent("home", isDirectory: true)
        roots = try PreviewRoots(
            configRoot: base.appendingPathComponent("root", isDirectory: true),
            dataRoot: base.appendingPathComponent("data", isDirectory: true), home: home)
        contents = base.appendingPathComponent("App.app/Contents", isDirectory: true)
        runner = FakeRunner(loaded: loaded)
    }

    func supervisor(hello: @escaping @Sendable () async -> Bool = { true }) -> DaemonSupervisor {
        DaemonSupervisor(
            roots: roots, bundleContents: contents, uid: 501, runner: runner, hello: hello,
            sleep: { _ in })
    }

    func remove() { try? FileManager.default.removeItem(at: base) }
}

@Suite("DaemonSupervisor")
struct SupervisorTests {
    @Test func plistHasTheArgumentsAndTheServiceName() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let s = f.supervisor()
        try await s.start()
        let data = try Data(contentsOf: s.plistURL)
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == s.label)
        #expect(s.label.hasPrefix("com.iraven.aviary.preview."))
        #expect(s.label.count == "com.iraven.aviary.preview.".count + 8)
        let args = try #require(plist["ProgramArguments"] as? [String])
        #expect(
            args == [
                f.contents.path + "/MacOS/aviaryd", "serve", "--root", f.roots.configRoot.path,
                "--data-root", f.roots.dataRoot.path, "--app-contents", f.contents.path,
            ])
        let mach = try #require(plist["MachServices"] as? [String: Bool])
        #expect(mach == [ServiceName.debug(root: f.roots.configRoot.path): true])
        #expect(s.plistURL.path.hasPrefix(f.roots.configRoot.path + "/"))
        #expect(f.runner.calls.last == ["/bin/launchctl", "bootstrap", "gui/501", s.plistURL.path])
    }

    @Test func aLoadedLabelIsBootedOutBeforeBootstrap() async throws {
        let f = try Fixture(loaded: true)
        defer { f.remove() }
        try await f.supervisor().start()
        let verbs = f.runner.calls.compactMap { $0.dropFirst().first }
        #expect(verbs == ["print", "bootout", "print", "bootstrap"])
    }

    @Test func aFreeLabelIsNotBootedOut() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try await f.supervisor().start()
        #expect(!f.runner.calls.contains { $0.dropFirst().first == "bootout" })
    }

    @Test func stopBootsOutOnce() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let s = f.supervisor()
        try await s.start()
        try await s.stop()
        try await s.stop()
        #expect(f.runner.calls.filter { $0.dropFirst().first == "bootout" }.count == 1)
    }

    @Test func aFailedBootstrapIsReported() async throws {
        let f = try Fixture()
        defer { f.remove() }
        f.runner.bootstrapStatus = 5
        await #expect(throws: SupervisorError.bootstrapFailed("boom")) {
            try await f.supervisor().start()
        }
    }

    @Test func aSilentDaemonFailsAfterTheWait() async throws {
        let f = try Fixture()
        defer { f.remove() }
        await #expect(throws: SupervisorError.daemonDidNotAnswer) {
            try await f.supervisor(hello: { false }).start()
        }
    }

    @Test func shutdownBootsOutAndRefusesALaterStart() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let s = f.supervisor()
        try await s.start()
        try await s.shutdown()
        #expect(f.runner.loaded == false)
        await #expect(throws: SupervisorError.closed) { try await s.start() }
        #expect(f.runner.calls.filter { $0.contains("bootstrap") }.count == 1)
    }

    /// The fault of 6 December 2026: an older copy of Aviary in another folder quit and booted
    /// out the job the new copy had registered under the same label. A job that runs another
    /// copy's daemon is left alone at shutdown and at stop.
    @Test func shutdownLeavesTheJobOfAnotherCopy() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let s = f.supervisor()
        try await s.start()
        f.runner.loadedProgram = "/Applications/Aviary.app/Contents/MacOS/aviaryd"
        try await s.shutdown()
        #expect(f.runner.loaded == true)
        #expect(!f.runner.calls.contains { $0.dropFirst().first == "bootout" })
    }

    @Test func stopLeavesTheJobOfAnotherCopy() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let s = f.supervisor()
        try await s.start()
        f.runner.loadedProgram = "/Users/someone/Applications/Aviary.app/Contents/MacOS/aviaryd"
        try await s.stop()
        #expect(f.runner.loaded == true)
        #expect(!f.runner.calls.contains { $0.dropFirst().first == "bootout" })
    }

    @Test func shutdownBootsOutItsOwnJobByProgramPath() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let s = f.supervisor()
        try await s.start()
        f.runner.loadedProgram = s.daemonPath
        try await s.shutdown()
        #expect(f.runner.loaded == false)
    }

    /// A crash of this copy can leave its job loaded; a new shutdown still removes it.
    @Test func shutdownBootsOutALeftoverJobOfThisCopy() async throws {
        let f = try Fixture(loaded: true)
        defer { f.remove() }
        f.runner.loadedProgram = f.contents.path + "/MacOS/../MacOS/aviaryd"
        try await f.supervisor().shutdown()
        #expect(f.runner.loaded == false)
    }

    /// Review S1, security negative test: a start (app launch, "Try again", restart) never
    /// boots out a job that runs another copy's daemon; it throws and changes nothing.
    @Test func aStartLeavesTheJobOfAnotherCopy() async throws {
        let f = try Fixture(loaded: true)
        defer { f.remove() }
        let other = "/Applications/Aviary.app/Contents/MacOS/aviaryd"
        f.runner.loadedProgram = other
        let s = f.supervisor()
        await #expect(throws: SupervisorError.otherCopy(program: other)) { try await s.start() }
        await #expect(throws: SupervisorError.otherCopy(program: other)) { try await s.restart() }
        #expect(f.runner.loaded == true)
        let verbs = f.runner.calls.compactMap { $0.dropFirst().first }
        #expect(!verbs.contains("bootout") && !verbs.contains("bootstrap"))
        // The quit after it leaves the job alone too.
        try await s.shutdown()
        #expect(f.runner.loaded == true)
    }

    /// Only a caller that asks for it explicitly takes another copy's job over.
    @Test func anExplicitTakeOverBootsTheOtherJobOut() async throws {
        let f = try Fixture(loaded: true)
        defer { f.remove() }
        f.runner.loadedProgram = "/Applications/Aviary.app/Contents/MacOS/aviaryd"
        try await f.supervisor().start(takeOverOtherCopy: true)
        let verbs = f.runner.calls.compactMap { $0.dropFirst().first }
        #expect(verbs.contains("bootout") && verbs.last == "bootstrap")
    }

    @Test func ownerReadsTheProgramLine() {
        let mine = "/Applications/Aviary.app/Contents/MacOS/aviaryd"
        #expect(DaemonSupervisor.owner(printOutput: "x = {\n}\n", daemonPath: mine) == .this)
        #expect(
            DaemonSupervisor.owner(printOutput: "\tprogram = \(mine)\n", daemonPath: mine)
                == .this)
        let other = "/Users/u/Applications/Aviary.app/Contents/MacOS/aviaryd"
        #expect(
            DaemonSupervisor.owner(printOutput: "\tprogram = \(other)\n", daemonPath: mine)
                == .other(program: other))
        // A path that only starts like this copy's is another copy.
        #expect(
            DaemonSupervisor.owner(printOutput: "\tprogram = \(mine)2\n", daemonPath: mine)
                == .other(program: mine + "2"))
    }

    /// Ruling K2: the daemon builds the base image, so the supervisor starts no child process
    /// and never boots the daemon out for a build.
    @Test func theSupervisorStartsNoChildProcess() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let s = f.supervisor()
        try await s.start()
        try await s.restart()
        try await s.shutdown()
        #expect(!f.runner.calls.contains { $0.first == "START" })
    }
}
