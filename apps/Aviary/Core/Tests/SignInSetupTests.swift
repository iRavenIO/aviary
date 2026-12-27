import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

// The ways from the daemon in the credential models, the token
// reader, the host command and the setup model. No test here waits on the clock.

private let prefix = "sk-ant-oat01-"
private let body = "AbCdEf0123456789_-ZyXwVu9876543210QrStUv"
private let sample = prefix + body

private func way(
    _ id: String, state: SignInWayState = .empty, setup: SignInWaySetup = .paste,
    header: String = "authorization", format: String = "Bearer {secret}"
) -> SignInWay {
    SignInWay(
        credential: "anthropic", id: id, title: "Title \(id)", setup: setup,
        slot: "anthropic-\(id)", header: header, format: format, hosts: ["api.anthropic.com"],
        state: state)
}

private func feedAll(_ reader: SignInTokenReader, _ parts: [Data]) -> Data? {
    var last: Data?
    for part in parts { if let token = reader.feed(part) { last = token } }
    return last
}

@Suite("SignInTokenReader")
struct SignInTokenReaderTests {
    private func reader() -> SignInTokenReader { SignInTokenReader(tokenPrefix: prefix) }

    @Test func findsAPlainToken() {
        let r = reader()
        #expect(r.feed(Data("Your token:\n\(sample)\nDone\n".utf8)) == Data(sample.utf8))
    }

    @Test func tokenWaitsForTheEndOfItsRun() {
        let r = reader()
        #expect(r.feed(Data("x \(sample)".utf8)) == nil)
        #expect(r.finish() == Data(sample.utf8))
    }

    @Test func colourCodesAroundAndInsideAreRemoved() {
        let r = reader()
        let half = sample.index(sample.startIndex, offsetBy: 30)
        let text =
            "\u{1B}[1;32mToken\u{1B}[0m \u{1B}[36m\(sample[..<half])\u{1B}[0m\u{1B}[39m"
            + "\(sample[half...])\u{1B}[0m\r\n"
        #expect(r.feed(Data(text.utf8)) == Data(sample.utf8))
    }

    @Test func oscAndOtherEscapesAreRemoved() {
        let r = reader()
        let text =
            "\u{1B}]0;title \(prefix)zzzzzzzzzzzzzzzzzzzzzzzz\u{07}\u{1B}]8;;http://x\u{1B}\\"
            + "\u{1B}(B\u{1B}=\(sample)\r\n"
        #expect(r.feed(Data(text.utf8)) == Data(sample.utf8))
    }

    @Test func splitInEveryPositionStillFindsIt() {
        let text = Array("\u{1B}[32mHere \u{1B}[0m\(sample)\u{1B}[0m\r\nend\n".utf8)
        for cut in 0...text.count {
            let r = reader()
            let found = feedAll(r, [Data(text[..<cut]), Data(text[cut...])])
            #expect(found == Data(sample.utf8), "cut at \(cut)")
        }
    }

    @Test func splitIntoSingleBytesFindsIt() {
        let r = reader()
        let parts = Array("a \u{1B}[1m\(sample)\u{1B}[0m\n".utf8).map { Data([$0]) }
        #expect(feedAll(r, parts) == Data(sample.utf8))
    }

    @Test func noTokenGivesNil() {
        let r = reader()
        #expect(r.feed(Data("Open the browser and sign in\nsk-ant-api03-\(body)\n".utf8)) == nil)
        #expect(r.finish() == nil)
        #expect(r.token == nil)
    }

    @Test func aShortRunAfterThePrefixIsRefused() {
        let r = reader()
        let short = prefix + String(repeating: "a", count: SignInTokenReader.minimumAfterPrefix - 1)
        #expect(r.feed(Data("\(short)\n".utf8)) == nil)
        let enough = prefix + String(repeating: "a", count: SignInTokenReader.minimumAfterPrefix)
        #expect(r.feed(Data("\(enough)\n".utf8)) == Data(enough.utf8))
    }

    @Test func thePrefixMustStartTheRun() {
        let r = reader()
        #expect(r.feed(Data("x\(sample)\n".utf8)) == nil)
    }

    @Test func theLongestCandidateWins() {
        let r = reader()
        let other = prefix + "ZZZZZZZZZZZZZZZZZZZZZZZZZZZZ"
        let found = feedAll(r, [Data("\(other)\nmore text \(sample)\n".utf8)])
        #expect(found == Data(sample.utf8))
        #expect(r.token == Data(sample.utf8))
    }

    @Test func aCutRedrawNeverReplacesTheWholeToken() {
        let r = reader()
        let cut = String(sample.prefix(prefix.count + SignInTokenReader.minimumAfterPrefix + 2))
        _ = r.feed(Data("Token: \(sample)\r\n".utf8))
        let rest = sample.dropFirst(cut.count)
        _ = r.feed(Data("\u{1B}[2J\u{1B}[HToken: \(cut)\r\n\(rest)\r\n".utf8))
        #expect(r.finish() == nil)
        #expect(r.token == Data(sample.utf8))
    }

    @Test func aCursorMoveEndsTheRun() {
        for move in ["2C", "1;40H", "G", "5d", "3;1f", "A", "B", "D", "E", "F"] {
            let r = reader()
            _ = r.feed(Data("\(sample)\u{1B}[\(move)Press-Enter-to-go-on\r\n".utf8))
            #expect(r.token == Data(sample.utf8), "move \(move)")
        }
        // A colour code is not a move: the run goes on across it.
        let r = reader()
        _ = r.feed(Data("\(sample)\u{1B}[0mtail\n".utf8))
        #expect(r.token == Data((sample + "tail").utf8))
    }

    @Test func aRedrawWithCursorMovesKeepsTheToken() {
        let r = reader()
        let screen =
            "\u{1B}[1;1HYour token:\u{1B}[2;1H\(sample)\u{1B}[3;1HStore it now"
            + "\u{1B}[1;1HYour token:\u{1B}[2;1H\(sample)\u{1B}[3;1HStore it now"
        _ = r.feed(Data(screen.utf8))
        _ = r.finish()
        #expect(r.token == Data(sample.utf8))
    }

    @Test func aLongerRunIsTakenWhole() {
        let r = reader()
        #expect(r.feed(Data("\(sample)-extra_tail\n".utf8)) == Data((sample + "-extra_tail").utf8))
    }

    @Test func theTailStaysBounded() {
        let r = reader()
        _ = r.feed(Data(repeating: UInt8(ascii: "a"), count: 300_000))
        #expect(r.bufferedCount <= 64 * 1024)
        #expect(r.finish() == nil)
        // Noise of any size leaves room for a token that follows.
        for _ in 0..<50 { _ = r.feed(Data(repeating: UInt8(ascii: " "), count: 10_000)) }
        #expect(r.bufferedCount <= 64 * 1024)
        #expect(r.feed(Data("\(sample)\n".utf8)) == Data(sample.utf8))
    }

    @Test func clearLeavesNoTokenBytesInTheBuffers() {
        let r = reader()
        _ = r.feed(Data("\(sample)\n\(prefix)partial".utf8))
        #expect(r.token != nil)
        let before = r.storageForTests()
        #expect(before.contains(UInt8(ascii: "A")))
        r.clear()
        #expect(r.token == nil)
        #expect(r.bufferedCount == 0)
        #expect(r.storageForTests().allSatisfy { $0 == 0 })
        #expect(r.finish() == nil)
    }
}

/// A host command that prints what the test gives it.
final class FakeHostProcess: SignInHostProcess, @unchecked Sendable {
    let output: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var _sent: [Data] = []
    private var _terminated = 0
    private var _exit: Int32 = 0
    private var _sizes: [Int] = []
    var sent: [Data] { lock.withLock { _sent } }
    var columns: [Int] { lock.withLock { _sizes } }
    var terminated: Int { lock.withLock { _terminated } }

    init() { (output, continuation) = AsyncStream.makeStream(of: Data.self) }

    func emit(_ text: String) { continuation.yield(Data(text.utf8)) }
    func end(exit code: Int32 = 0) {
        lock.withLock { _exit = code }
        continuation.finish()
    }

    func send(_ bytes: Data) { lock.withLock { _sent.append(bytes) } }
    func resize(columns: Int, rows: Int) { lock.withLock { _sizes.append(columns) } }
    func terminate() { lock.withLock { _terminated += 1 } }
    func waitForExit() async -> Int32 { lock.withLock { _exit } }
}

final class FakeHost: SignInHostCommand, @unchecked Sendable {
    let process = FakeHostProcess()
    private let lock = NSLock()
    private var _argv: [String] = []
    var argv: [String] { lock.withLock { _argv } }
    var failure: AviaryError?

    private var _columns = 0
    var columns: Int { lock.withLock { _columns } }

    func start(argv: [String], columns: Int, rows: Int) throws -> any SignInHostProcess {
        if let failure { throw failure }
        lock.withLock {
            _argv = argv
            _columns = columns
        }
        return process
    }
}

/// A host that starts a new fake process each time.
final class FreshHost: SignInHostCommand, @unchecked Sendable {
    private let lock = NSLock()
    private var _processes: [FakeHostProcess] = []
    var processes: [FakeHostProcess] { lock.withLock { _processes } }

    func start(argv: [String], columns: Int, rows: Int) throws -> any SignInHostProcess {
        let process = FakeHostProcess()
        lock.withLock { _processes.append(process) }
        return process
    }
}

/// A sink that keeps the token and does not wipe it, to see what the model wipes itself.
@MainActor final class KeepingSink: SignInTokenSink {
    var stored: [Data] = []
    func storeToken(_ token: inout Data, for way: SignInWay) async -> String? {
        stored.append(token)
        return nil
    }
}

/// A sink that keeps the token without wiping it, runs `during` inside the call and returns
/// `result`.
@MainActor final class ScriptedSink: SignInTokenSink {
    var stored: [Data] = []
    var result: String?
    var during: (@MainActor () async -> Void)?
    func storeToken(_ token: inout Data, for way: SignInWay) async -> String? {
        stored.append(token)
        await during?()
        return result
    }
}

/// What a sink saw of the model during its call.
@MainActor final class SignInSeen {
    var states: [SignInSetupState] = []
    var texts: [String] = []
}

/// Collects what the view would draw.
@MainActor final class Drawn {
    var bytes = Data()
}

/// A sleeper the test resumes by hand, so no test waits on the clock. A cancelled sleep throws.
final class ManualSleeper: @unchecked Sendable {
    private struct Waiter {
        let id: Int
        let duration: Duration
        let continuation: CheckedContinuation<Void, Error>
    }
    private let lock = NSLock()
    private var waiters: [Waiter] = []
    private var count = 0
    /// How many sleeps began, cancelled ones included.
    var started: Int { lock.withLock { count } }
    var waiting: [Duration] { lock.withLock { waiters.map(\.duration) } }

    var sleep: SignInSleeper { { [self] duration in try await self.wait(duration) } }

    private func wait(_ duration: Duration) async throws {
        let id = lock.withLock {
            count += 1
            return count
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                let cancelled: Bool = lock.withLock {
                    if Task.isCancelled { return true }
                    waiters.append(Waiter(id: id, duration: duration, continuation: continuation))
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let found: Waiter? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index)
            }
            found?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Ends every sleep of `duration` that is waiting now.
    func fire(_ duration: Duration) {
        let ready: [Waiter] = lock.withLock {
            let ready = waiters.filter { $0.duration == duration }
            waiters.removeAll { $0.duration == duration }
            return ready
        }
        for waiter in ready { waiter.continuation.resume() }
    }
}

/// Holds callers until `release()`; after it, `wait()` returns at once.
actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

@MainActor
@Suite("SignInSetupModel")
struct SignInSetupModelTests {
    private let hostWay = way(
        "subscription", setup: .hostCommand(argv: ["claude", "setup-token"], tokenPrefix: prefix))

    private func settle(_ model: SignInSetupModel, until check: () -> Bool) async {
        // No clock: yield until the model reaches the state, bounded by turns of the scheduler.
        var turns = 0
        while !check() && turns < 100_000 {
            await Task.yield()
            turns += 1
        }
    }

    /// Yields until the run left `running` and `storing`, then waits for its store call.
    private func finish(_ model: SignInSetupModel) async {
        await settle(model) { model.state != .running && model.state != .storing }
        await model.waitForStoreForTests()
    }

    @Test func aTokenIsStoredWhenTheCommandExitsWithZero() async throws {
        let creds = FakeCredentialsClient()
        let sink = CredentialsModel(client: creds)
        let host = FakeHost()
        let sleeper = ManualSleeper()
        let model = SignInSetupModel(host: host, sink: sink, sleep: sleeper.sleep)
        let drawn = Drawn()
        model.onOutput = { drawn.bytes.append($0) }
        model.start(way: hostWay)
        #expect(host.argv == ["claude", "setup-token"])
        host.process.emit("\u{1B}[32mLogin ok\u{1B}[0m\r\nToken: \(sample)\r\n")
        host.process.end(exit: 0)
        await finish(model)
        #expect(model.state == .stored)
        #expect(String(decoding: drawn.bytes, as: UTF8.self).contains("Login ok"))
        let sent = try #require(creds.sets.first)
        #expect(creds.sets.count == 1)
        #expect(sent.request.slot == "anthropic-subscription")
        #expect(sent.request.header == "authorization")
        #expect(sent.request.format == "Bearer {secret}")
        #expect(sent.request.hosts == ["api.anthropic.com"])
        #expect(String(decoding: sent.secret, as: UTF8.self) == sample)
        // The command is ended and nothing of the token is left in the model.
        #expect(host.process.terminated >= 1)
        #expect(!model.holdsTokenForTests)
        #expect(model.readerStorageForTests() == nil)
        #expect(!"\(model)".contains(body))
        #expect(!String(reflecting: model).contains(body))
    }

    @Test func aShortTokenThenALongerOneStoresTheLonger() async {
        let sink = ScriptedSink()
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink, sleep: ManualSleeper().sleep)
        model.start(way: hostWay)
        let short = prefix + String(body.prefix(22))
        host.process.emit("Example: \(short)\n")
        host.process.emit("Token: \(sample)\n")
        host.process.end(exit: 0)
        await finish(model)
        #expect(model.state == .stored)
        #expect(sink.stored == [Data(sample.utf8)])
    }

    @Test func outputInsideTheQuietTimeDelaysTheStore() async {
        let sink = ScriptedSink()
        let host = FakeHost()
        let sleeper = ManualSleeper()
        let model = SignInSetupModel(host: host, sink: sink, sleep: sleeper.sleep)
        model.start(way: hostWay)
        host.process.emit("Token: \(sample)\n")
        await settle(model) { sleeper.waiting == [SignInSetupModel.quietTime] }
        #expect(model.state == .running)
        // More output inside the quiet time: the first wait is cancelled, a new one begins.
        host.process.emit("Store this token safely.\n")
        await settle(model) { sleeper.started == 2 && sleeper.waiting.count == 1 }
        #expect(sleeper.waiting == [SignInSetupModel.quietTime])
        #expect(model.state == .running)
        #expect(sink.stored.isEmpty)
        // Quiet now: the token is stored while the command still runs, then the command ends.
        sleeper.fire(SignInSetupModel.quietTime)
        await finish(model)
        #expect(model.state == .stored)
        #expect(sink.stored == [Data(sample.utf8)])
        #expect(host.process.terminated >= 1)
    }

    @Test func anExitWithAnotherStatusAndATokenStoresNothingAndWipes() async {
        let sink = ScriptedSink()
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink, sleep: ManualSleeper().sleep)
        model.start(way: hostWay)
        host.process.emit("Token: \(sample)\n")
        host.process.end(exit: 1)
        await finish(model)
        #expect(model.state == .endedWithoutStoring(exitCode: 1))
        #expect(sink.stored.isEmpty)
        #expect(!model.holdsTokenForTests)
        #expect(model.readerStorageForTests()?.allSatisfy { $0 == 0 } ?? true)
    }

    @Test func anEndWithoutATokenStoresNothing() async {
        let creds = FakeCredentialsClient()
        let sink = CredentialsModel(client: creds)
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink, sleep: ManualSleeper().sleep)
        model.start(way: hostWay)
        // A run that starts like a token but is too short is not a token.
        host.process.emit("nothing here \(prefix)short\n")
        host.process.end(exit: 0)
        await finish(model)
        #expect(model.state == .ended(exitCode: 0))
        #expect(creds.sets.isEmpty)
        #expect(!model.holdsTokenForTests)
        #expect(model.wipedLengthsForTests.isEmpty)
    }

    @Test func aTokenAfterCancelIsNeverStored() async {
        let creds = FakeCredentialsClient()
        let sink = CredentialsModel(client: creds)
        let host = FakeHost()
        let sleeper = ManualSleeper()
        let model = SignInSetupModel(host: host, sink: sink, sleep: sleeper.sleep)
        model.start(way: hostWay)
        model.cancel()
        #expect(model.state == .idle)
        #expect(host.process.terminated >= 1)
        host.process.emit("\(sample)\n")
        host.process.end(exit: 0)
        for _ in 0..<2_000 { await Task.yield() }
        sleeper.fire(SignInSetupModel.quietTime)
        await model.waitForStoreForTests()
        #expect(model.state == .idle)
        #expect(creds.sets.isEmpty)
        #expect(!model.holdsTokenForTests)
    }

    @Test func aCancelDuringStoringLetsTheCallEndAndLeavesNoToken() async {
        let sink = ScriptedSink()
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink, sleep: ManualSleeper().sleep)
        let seen = SignInSeen()
        sink.during = {
            seen.states.append(model.state)
            seen.texts += ["\(model)", String(reflecting: model), "\(model.state)"]
            model.cancel()
            seen.states.append(model.state)
        }
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        host.process.end(exit: 0)
        await finish(model)
        // Cancel does not change the state; the call that began tells how it ended.
        #expect(seen.states == [.storing, .storing])
        #expect(seen.texts.allSatisfy { !$0.contains(body) })
        #expect(model.state == .stored)
        #expect(!model.holdsTokenForTests)
        #expect(model.readerStorageForTests() == nil)
        // The sink did not wipe its copy; the model wiped the one it handed over.
        #expect(model.wipedLengthsForTests == [sample.utf8.count])
        #expect(host.process.terminated >= 1)
    }

    @Test func aFailedStoreWipesTheTokenAndShowsTheSentence() async {
        let sink = ScriptedSink()
        sink.result = "The token could not be stored."
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink, sleep: ManualSleeper().sleep)
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        host.process.end(exit: 0)
        await finish(model)
        #expect(model.state == .failed("The token could not be stored."))
        #expect(sink.stored.count == 1)
        #expect(model.wipedLengthsForTests == [sample.utf8.count])
        #expect(!model.holdsTokenForTests)
        #expect(model.readerStorageForTests() == nil)
    }

    @Test func aFailedStoreShowsASentenceWithoutTheToken() async {
        let creds = FakeCredentialsClient()
        creds.failSet = AviaryError(.internal, message: "Could not store \(sample) now.")
        let sink = CredentialsModel(client: creds)
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink, sleep: ManualSleeper().sleep)
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        host.process.end(exit: 0)
        await finish(model)
        guard case .failed(let text) = model.state else {
            Issue.record("state \(model.state)")
            return
        }
        #expect(!text.contains(body))
        #expect(!(sink.errorText ?? "").contains(body))
        #expect(!"\(model.state)".contains(body))
        #expect(sink.secret.isEmpty)
    }

    /// Security: a command that is not of the fixed list is never started.
    @Test(arguments: [
        ["sh", "-c", "claude setup-token"], ["claude"], ["claude", "setup-token", "extra"],
        ["/usr/bin/claude", "setup-token"], [],
    ])
    func anyOtherHostCommandIsNotStarted(argv: [String]) {
        let host = FakeHost()
        let model = SignInSetupModel(
            host: host, sink: CredentialsModel(client: FakeCredentialsClient()))
        model.start(way: way("subscription", setup: .hostCommand(argv: argv, tokenPrefix: prefix)))
        #expect(model.state == .failed("This way names a command Aviary does not run."))
        #expect(host.argv.isEmpty)
    }

    @Test func aWayWithoutACommandAndAStartErrorGiveSentences() {
        let sink = CredentialsModel(client: FakeCredentialsClient())
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: way("api-key"))
        guard case .failed = model.state else {
            Issue.record("no failure")
            return
        }
        host.failure = AviaryError(.configInvalid, message: "The sign-in command is not valid.")
        model.start(way: hostWay)
        #expect(model.state == .failed("The sign-in command is not valid."))
    }

    @Test func aSecondTokenInTheOutputIsNotStoredTwice() async {
        let sink = ScriptedSink()
        let host = FakeHost()
        let sleeper = ManualSleeper()
        let model = SignInSetupModel(host: host, sink: sink, sleep: sleeper.sleep)
        let other = prefix + String(body.reversed())
        let process = host.process
        // The token is printed again, and another one, while the store call is open.
        sink.during = {
            process.emit("\(sample)\n\(other)\n")
            for _ in 0..<2_000 { await Task.yield() }
        }
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        await settle(model) { !sleeper.waiting.isEmpty }
        sleeper.fire(SignInSetupModel.quietTime)
        await finish(model)
        #expect(model.state == .stored)
        #expect(sink.stored == [Data(sample.utf8)])
        #expect(!model.holdsTokenForTests)
        // Output after the store never brings the token back nor stores again.
        host.process.emit("\(sample)\n")
        host.process.end(exit: 0)
        for _ in 0..<2_000 { await Task.yield() }
        sleeper.fire(SignInSetupModel.quietTime)
        await model.waitForStoreForTests()
        #expect(model.state == .stored)
        #expect(sink.stored.count == 1)
        #expect(!model.holdsTokenForTests)
    }

    @Test func aStoreThatEndsAfterANewStartLeavesTheNewRunAlone() async {
        let creds = FakeCredentialsClient()
        let sink = CredentialsModel(client: creds)
        let host = FreshHost()
        let model = SignInSetupModel(host: host, sink: sink, sleep: ManualSleeper().sleep)
        let again = hostWay
        creds.duringSet = { await MainActor.run { model.start(way: again) } }
        model.start(way: hostWay)
        host.processes[0].emit("\(sample)\n")
        host.processes[0].end(exit: 0)
        await settle(model) { creds.sets.count == 1 }
        await model.waitForStoreForTests()
        #expect(creds.sets.count == 1)
        #expect(model.state == .running)
        #expect(model.readerStorageForTests() != nil)
        #expect(host.processes.count == 2)
        #expect(host.processes[1].terminated == 0)
    }

    @Test func leavingTheTerminalDuringTheStoreKeepsTheResult() async {
        let sink = ScriptedSink()
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink, sleep: ManualSleeper().sleep)
        sink.during = { model.cancelIfRunning() }
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        host.process.end(exit: 0)
        await finish(model)
        #expect(model.state == .stored)
        // While the command runs, leaving the terminal ends it.
        let second = FakeHost()
        let other = SignInSetupModel(host: second, sink: sink)
        other.start(way: hostWay)
        other.cancelIfRunning()
        #expect(other.state == .idle)
        #expect(second.process.terminated >= 1)
    }

    @Test func theModelWipesItsOwnCopies() async {
        let sink = KeepingSink()
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink, sleep: ManualSleeper().sleep)
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        host.process.end(exit: 0)
        await finish(model)
        #expect(sink.stored == [Data(sample.utf8)])
        // The token it handed over, after the sink returned without wiping it.
        #expect(model.wipedLengthsForTests == [sample.utf8.count])
        #expect(!model.holdsTokenForTests)
    }

    @Test func aMissingSinkEndsTheCommandAndWipes() async {
        let host = FakeHost()
        let sleeper = ManualSleeper()
        var sink: ScriptedSink? = ScriptedSink()
        let model = SignInSetupModel(host: host, sink: sink!, sleep: sleeper.sleep)
        sink = nil
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        await settle(model) { !sleeper.waiting.isEmpty }
        sleeper.fire(SignInSetupModel.quietTime)
        await finish(model)
        #expect(model.state == .failed("The sign-in could not be stored. Try again."))
        #expect(host.process.terminated >= 1)
        #expect(model.readerStorageForTests() == nil)
        #expect(!model.holdsTokenForTests)
        #expect(model.wipedLengthsForTests == [sample.utf8.count])
    }

    @Test func aStoreWithoutAnAnswerFailsAfterTheLimit() async {
        let sink = ScriptedSink()
        let gate = AsyncGate()
        sink.during = { await gate.wait() }
        let host = FakeHost()
        let sleeper = ManualSleeper()
        let model = SignInSetupModel(host: host, sink: sink, sleep: sleeper.sleep)
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        host.process.end(exit: 0)
        await settle(model) { sleeper.waiting.contains(SignInSetupModel.storeTimeout) }
        #expect(model.state == .storing)
        sleeper.fire(SignInSetupModel.storeTimeout)
        await settle(model) { model.state != .storing }
        #expect(model.state == .failed(SignInSetupModel.timeoutSentence))
        #expect(host.process.terminated >= 1)
        // The late answer does not change the state, and the copy is wiped when it comes.
        await gate.release()
        await model.waitForStoreForTests()
        #expect(model.state == .failed(SignInSetupModel.timeoutSentence))
        #expect(model.wipedLengthsForTests == [sample.utf8.count])
        #expect(!model.holdsTokenForTests)
    }

    @Test func aFoundTokenWaitsForABusyCredentialCall() async {
        let creds = FakeCredentialsClient()
        let gate = AsyncGate()
        creds.duringSet = { await gate.wait() }
        let credentials = CredentialsModel(client: creds)
        credentials.openWay(way("api-key"))
        credentials.secret = "typed-secret-0123456789"
        let save = Task { await credentials.save() }
        await settle(SignInSetupModel(host: FakeHost(), sink: credentials)) {
            credentials.isBusy
        }
        let target = hostWay
        let store = Task { @MainActor in
            var token = Data(sample.utf8)
            return await credentials.storeToken(&token, for: target)
        }
        for _ in 0..<2_000 { await Task.yield() }
        await gate.release()
        await save.value
        let failure = await store.value
        #expect(failure == nil)
        #expect(creds.sets.count == 2)
        #expect(creds.sets.last?.request.slot == "anthropic-subscription")
        #expect(String(decoding: creds.sets.last?.secret ?? Data(), as: UTF8.self) == sample)
    }

    @Test func theTerminalIsNeverNarrowerThan200Columns() {
        let sink = CredentialsModel(client: FakeCredentialsClient())
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: hostWay, columns: 80)
        #expect(host.columns == 200)
        model.resize(columns: 90, rows: 30)
        model.resize(columns: 250, rows: 30)
        #expect(host.process.columns == [200, 250])
    }

    @Test func typedInputGoesToTheCommand() {
        let sink = CredentialsModel(client: FakeCredentialsClient())
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: hostWay)
        model.send(Data("y\r".utf8))
        #expect(host.process.sent == [Data("y\r".utf8)])
    }
}

@MainActor
@Suite("Sign-in ways in the credential models")
struct SignInWaysModelTests {
    private func reply(_ states: [SignInWayState], current: String? = nil) -> SignInWaysReply {
        SignInWaysReply(
            ways: [
                way("subscription", state: states[0]),
                way("api-key", state: states[1], header: "x-api-key", format: "{secret}"),
            ], current: current)
    }

    @Test func waysComeFromTheDaemonAndSaveUnderTheirOwnSlot() async throws {
        let client = FakeCredentialsClient()
        client.waysReply = reply([.empty, .empty])
        let model = CredentialsModel(client: client)
        await model.refresh()
        #expect(model.ways.map(\.id) == ["subscription", "api-key"])
        model.openWay(model.ways[1])
        model.secret = "  sk-ant-api03-TheKey \n"
        await model.save()
        let sent = try #require(client.sets.first)
        #expect(sent.request.slot == "anthropic-api-key")
        #expect(sent.request.header == "x-api-key")
        #expect(sent.request.format == "{secret}")
        #expect(sent.request.hosts == ["api.anthropic.com"])
        #expect(String(decoding: sent.secret, as: UTF8.self) == "sk-ant-api03-TheKey")
        #expect(model.way == nil)
        #expect(model.secret.isEmpty)
    }

    @Test func removingAWayRemovesItsOwnSlotOnly() async {
        let client = FakeCredentialsClient()
        client.waysReply = reply([.stored, .stored])
        let model = CredentialsModel(client: client)
        await model.refresh()
        model.askRemove(way: model.ways[0])
        #expect(model.pendingRemoval == "anthropic-subscription")
        await model.confirmRemove()
        #expect(client.removed == ["anthropic-subscription"])
    }

    @Test func aWayInTheOldSlotRemovesTheOldSlotAfterTheSameQuestion() async {
        let client = FakeCredentialsClient()
        client.waysReply = reply([.storedInOldSlot, .empty])
        let model = CredentialsModel(client: client)
        await model.refresh()
        #expect(CredentialsModel.stateText(model.ways[0]).contains("old slot anthropic"))
        await model.confirmRemove()
        #expect(client.removed.isEmpty)
        model.askRemove(way: model.ways[0])
        #expect(model.pendingRemoval == "anthropic")
        #expect(client.removed.isEmpty)
        await model.confirmRemove()
        #expect(client.removed == ["anthropic"])
    }

    @Test func aWayWithNoSecretAsksNothing() async {
        let client = FakeCredentialsClient()
        client.waysReply = reply([.empty, .empty])
        let model = CredentialsModel(client: client)
        await model.refresh()
        model.askRemove(way: model.ways[0])
        #expect(model.pendingRemoval == nil)
        #expect(CredentialsModel.stateText(model.ways[0]) == "Not set.")
    }

    @Test func storeTokenUsesTheWaysRecordAndFailureLeavesNoSecret() async {
        let client = FakeCredentialsClient()
        let model = CredentialsModel(client: client)
        var token = Data(sample.utf8)
        let ok = await model.storeToken(&token, for: way("subscription"))
        #expect(ok == nil)
        #expect(token.isEmpty)
        #expect(client.sets.first?.request.slot == "anthropic-subscription")
        client.failSet = AviaryError(.internal, message: "No \(sample).")
        var again = Data(sample.utf8)
        let text = await model.storeToken(&again, for: way("subscription"))
        #expect(!(text ?? "").contains(body))
        #expect(!(model.errorText ?? "").contains(body))
    }

    @Test func storeTokenWipesOnEveryPathAndRedactsOnBytes() async {
        let model = CredentialsModel(client: nil)
        var token = Data(sample.utf8)
        #expect(await model.storeToken(&token, for: way("subscription")) != nil)
        #expect(token.isEmpty)
        let error = AviaryError(.internal, message: "Bad \(sample) and \(sample)\nend")
        let text = CredentialsModel.sentence(error, redactingBytes: Data(sample.utf8))
        #expect(text == "Bad [removed] and [removed] end")
    }

    @Test func setupStepIsDoneWhenTheReplyHasACurrentWay() {
        let titles = reply([.empty, .empty])
        let open = SetupModel.steps(
            service: .running(daemonVersion: "1", protocolVersion: 1),
            command: CommandStepInput(available: false, installed: false),
            credentials: [], ways: [SetupModel.agentId: titles]
        ).first { $0.id == .signIn }!
        #expect(!open.done)
        #expect(!open.sentence.contains("anthropic"))
        let done = SetupModel.steps(
            service: .running(daemonVersion: "1", protocolVersion: 1),
            command: CommandStepInput(available: false, installed: false),
            credentials: [],
            ways: [SetupModel.agentId: reply([.stored, .empty], current: "subscription")]
        ).first { $0.id == .signIn }!
        #expect(done.done)
        #expect(done.sentence.hasPrefix("Connected: Claude Code."))
        #expect(done.action == .signIn)
    }

    @Test func setupModelAsksTheDaemonForTheWays() async {
        let client = FakeCredentialsClient()
        client.waysReply = reply([.stored, .empty], current: "subscription")
        let app = makeModel(FakeSupervisor(), FakeClient())
        await app.start()
        let defaults = MemoryDefaults()
        let setup = SetupModel(app: app, client: client, command: nil, defaults: defaults)
        #expect(setup.ways == nil)
        await setup.refresh()
        // No agent is picked at first, so the step shows no ways until the person picks one.
        #expect(setup.ways == nil)
        setup.pickSignInAgent(SetupModel.agentId)
        #expect(setup.ways?.current == "subscription")
        #expect(setup.steps.first { $0.id == .signIn }!.done)
    }
}

@Suite("LiveSignInHostCommand")
struct LiveSignInHostCommandTests {
    private func run(_ argv: [String]) async throws -> (text: String, code: Int32) {
        let process = try LiveSignInHostCommand().start(argv: argv, columns: 120, rows: 24)
        var data = Data()
        for await chunk in process.output { data.append(chunk) }
        let code = await process.waitForExit()
        return (String(decoding: data, as: UTF8.self), code)
    }

    @Test func echoPrintsAndExitsZero() async throws {
        let result = try await run(["echo", "hello-from-host"])
        #expect(result.text.contains("hello-from-host"))
        #expect(result.code == 0)
    }

    /// Many commands at once, each ending at once: every one keeps its own output.
    @Test func commandsAtTheSameTimeKeepTheirOwnOutput() async throws {
        var lost = 0
        for round in 0..<12 {
            lost += try await withThrowingTaskGroup(of: Bool.self) { group in
                for number in 0..<16 {
                    let line = "line-\(round)-\(number)-end"
                    group.addTask { try await !run(["echo", line]).text.contains(line) }
                }
                return try await group.reduce(into: 0) { $0 += $1 ? 1 : 0 }
            }
        }
        #expect(lost == 0)
    }

    @Test func aMissingProgramEndsWithAnExitCode() async throws {
        let result = try await run(["aviary-no-such-program-xyz"])
        #expect(result.code != 0)
    }

    @Test func inputReachesTheCommand() async throws {
        let process = try LiveSignInHostCommand().start(
            argv: ["head", "-n", "1"], columns: 120, rows: 24)
        process.send(Data("typed-line\n".utf8))
        var data = Data()
        for await chunk in process.output { data.append(chunk) }
        #expect(String(decoding: data, as: UTF8.self).contains("typed-line"))
        #expect(await process.waitForExit() == 0)
    }

    @Test func theEnvironmentHoldsNoOutsideSecret() {
        let host = LiveSignInHostCommand(
            environment: [
                "HOME": "/Users/x", "PATH": "/usr/bin", "AVIARY_TOKEN": "s1", "VAULT_TOKEN": "s2",
                "ANTHROPIC_API_KEY": "s3", "LC_ALL": "C",
            ], home: "/Users/x")
        let env = host.commandEnvironment()
        #expect(Set(env.keys) == ["HOME", "PATH", "TERM", "LC_ALL"])
        let path = env["PATH"] ?? ""
        #expect(path.hasPrefix("/usr/bin:"))
        #expect(path.contains("/opt/homebrew/bin"))
        #expect(path.contains("/Users/x/.local/bin"))
        #expect(path.contains("/Users/x/.claude/local"))
    }

    @Test func relativePathFoldersAreDropped() {
        let host = LiveSignInHostCommand(
            environment: ["PATH": ".:bin::/usr/bin:../x"], home: "/Users/x")
        let folders = (host.commandEnvironment()["PATH"] ?? "").split(separator: ":")
        #expect(folders.first == "/usr/bin")
        #expect(folders.allSatisfy { $0.hasPrefix("/") })
    }

    @Test func aBadArgvIsRefusedBeforeAnyProcess() {
        let host = LiveSignInHostCommand()
        for argv in [
            [], [""], ["-i"], ["A=b", "echo"], ["echo", "a\0b"], ["/bin/echo"], ["./echo"],
        ] {
            #expect(throws: AviaryError.self) {
                _ = try host.start(argv: argv, columns: 80, rows: 24)
            }
        }
    }
}
