import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

// Wave 14 (rulings N5, N9, N10): the ways from the daemon in the credential models, the token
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

/// Collects what the view would draw.
@MainActor final class Drawn {
    var bytes = Data()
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

    @Test func foundThenStoredUnderTheWaysSlotAndCleared() async throws {
        let creds = FakeCredentialsClient()
        let sink = CredentialsModel(client: creds)
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        let drawn = Drawn()
        model.onOutput = { drawn.bytes.append($0) }
        model.start(way: hostWay)
        #expect(host.argv == ["claude", "setup-token"])
        host.process.emit("\u{1B}[32mLogin ok\u{1B}[0m\r\nToken: \(sample)\r\n")
        await settle(model) { model.state == .found(length: sample.utf8.count) }
        #expect(model.state == .found(length: sample.utf8.count))
        #expect(String(decoding: drawn.bytes, as: UTF8.self).contains("Login ok"))

        await model.store()
        #expect(model.state == .stored)
        let sent = try #require(creds.sets.first)
        #expect(sent.request.slot == "anthropic-subscription")
        #expect(sent.request.header == "authorization")
        #expect(sent.request.format == "Bearer {secret}")
        #expect(sent.request.hosts == ["api.anthropic.com"])
        #expect(String(decoding: sent.secret, as: UTF8.self) == sample)
        #expect(host.process.terminated >= 1)
        #expect(!"\(model)".contains(body))
        #expect(!String(reflecting: model).contains(body))
        // A second store has nothing left to store.
        await model.store()
        #expect(creds.sets.count == 1)
    }

    @Test func tokenFoundAtTheEndOfOutputIsOffered() async {
        let sink = CredentialsModel(client: FakeCredentialsClient())
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: hostWay)
        host.process.emit(sample)
        host.process.end()
        await settle(model) { model.state != .running }
        #expect(model.state == .found(length: sample.utf8.count))
    }

    @Test func endWithoutATokenSaysSo() async {
        let sink = CredentialsModel(client: FakeCredentialsClient())
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: hostWay)
        host.process.emit("nothing here\n")
        host.process.end(exit: 3)
        await settle(model) { model.state != .running }
        #expect(model.state == .ended(exitCode: 3))
    }

    @Test func cancelEndsTheProcessAndClears() async {
        let creds = FakeCredentialsClient()
        let sink = CredentialsModel(client: creds)
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        await settle(model) { model.state != .running }
        model.cancel()
        #expect(model.state == .idle)
        #expect(host.process.terminated >= 1)
        await model.store()
        #expect(creds.sets.isEmpty)
    }

    @Test func aFailedStoreShowsASentenceWithoutTheToken() async {
        let creds = FakeCredentialsClient()
        creds.failSet = AviaryError(.internal, message: "Could not store \(sample) now.")
        let sink = CredentialsModel(client: creds)
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        await settle(model) { model.state != .running }
        await model.store()
        guard case .failed(let text) = model.state else {
            Issue.record("state \(model.state)")
            return
        }
        #expect(!text.contains(body))
        #expect(!(sink.errorText ?? "").contains(body))
        #expect(!"\(model.state)".contains(body))
        #expect(sink.secret.isEmpty)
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

    @Test func aTokenPrintedAgainDuringStoreIsNotKept() async throws {
        let creds = FakeCredentialsClient()
        let sink = CredentialsModel(client: creds)
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        await settle(model) { model.state != .running }
        #expect(model.state == .found(length: sample.utf8.count))
        let process = host.process
        creds.duringSet = {
            process.emit("\(sample)\n")
            for _ in 0..<2_000 { await Task.yield() }
        }
        await model.store()
        #expect(model.state == .stored)
        #expect(!model.holdsTokenForTests)
        #expect(model.readerStorageForTests()?.allSatisfy { $0 == 0 } ?? true)
        // Output after Store never brings the token back.
        host.process.emit("\(sample)\n")
        for _ in 0..<2_000 { await Task.yield() }
        #expect(model.state == .stored)
        #expect(!model.holdsTokenForTests)
        await model.store()
        #expect(creds.sets.count == 1)
    }

    @Test func aStoreThatEndsAfterANewStartLeavesTheNewRunAlone() async {
        let creds = FakeCredentialsClient()
        let sink = CredentialsModel(client: creds)
        let host = FreshHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: hostWay)
        host.processes[0].emit("\(sample)\n")
        await settle(model) { model.state != .running }
        let again = hostWay
        creds.duringSet = { await MainActor.run { model.start(way: again) } }
        await model.store()
        #expect(creds.sets.count == 1)
        #expect(model.state == .running)
        #expect(model.readerStorageForTests() != nil)
        #expect(host.processes.count == 2)
        #expect(host.processes[1].terminated == 0)
    }

    @Test func theModelWipesItsOwnCopies() async {
        let sink = KeepingSink()
        let host = FakeHost()
        let model = SignInSetupModel(host: host, sink: sink)
        model.start(way: hostWay)
        host.process.emit("\(sample)\n")
        await settle(model) { model.state != .running }
        #expect(model.readerStorageForTests()?.contains(UInt8(ascii: "A")) == true)
        await model.store()
        #expect(sink.stored == [Data(sample.utf8)])
        // The token it handed over, after the sink returned without wiping it.
        #expect(model.wipedLengthsForTests.contains(sample.utf8.count))
        #expect(model.readerStorageForTests()?.allSatisfy { $0 == 0 } == true)

        // Cancel wipes the found token and the reader.
        let otherHost = FakeHost()
        let third = SignInSetupModel(host: otherHost, sink: sink)
        third.start(way: hostWay)
        otherHost.process.emit("\(sample)\n")
        await settle(third) { third.state != .running }
        #expect(third.holdsTokenForTests)
        third.cancel()
        #expect(!third.holdsTokenForTests)
        #expect(third.wipedLengthsForTests == [sample.utf8.count])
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
            service: .running(daemonVersion: "1", protocolVersion: 1), baseImage: nil,
            credentials: [], commandLinked: false, commandText: nil, ways: titles)[2]
        #expect(!open.done)
        #expect(open.sentence == "Set up Title subscription or Title api-key in Settings.")
        #expect(!open.sentence.contains("anthropic"))
        let done = SetupModel.steps(
            service: .running(daemonVersion: "1", protocolVersion: 1), baseImage: nil,
            credentials: [], commandLinked: false, commandText: nil,
            ways: reply([.stored, .empty], current: "subscription"))[2]
        #expect(done.done)
        #expect(done.sentence == "You can sign in with Title subscription.")
        #expect(done.action == .none)
    }

    @Test func setupModelAsksTheDaemonForTheWays() async {
        let client = FakeCredentialsClient()
        client.waysReply = reply([.stored, .empty], current: "subscription")
        let app = makeModel(FakeSupervisor(), FakeClient())
        await app.start()
        let setup = SetupModel(
            app: app, client: client, wrapper: nil,
            link: FileManager.default.temporaryDirectory.appendingPathComponent("nolink-\(UUID())"))
        #expect(setup.ways == nil)
        await setup.refresh()
        #expect(setup.ways?.current == "subscription")
        #expect(setup.steps[2].done)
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
