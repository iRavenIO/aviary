import ArgumentParser
import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviary

/// A clock the tests move by hand.
final class FakeClock: Sendable {
    let now = Mutex(Date(timeIntervalSince1970: 1_000_000))
}

/// A temporary project, home and standard descriptors; nothing here touches the real home.
final class RunWorld: @unchecked Sendable {
    let base: String
    let home: String
    let project: String
    let working: String
    let daemon = FakeDaemon()
    let captured = Captured(input: [])
    let opened = Mutex(0)
    let connections = Mutex(0)
    let clock = FakeClock()
    let stdoutPipe = Pair.pipePair()
    let stderrPipe = Pair.pipePair()
    let stdinPipe = Pair.pipePair()

    init(environment: [String: String] = [:]) throws {
        let manager = FileManager.default
        let raw = manager.temporaryDirectory.appendingPathComponent(
            "aviary-run-\(UUID().uuidString)")
        try manager.createDirectory(at: raw, withIntermediateDirectories: true)
        base = raw.resolvingSymlinksInPath().path
        home = base + "/home"
        project = home + "/proj"
        working = project + "/sub/dir"
        try manager.createDirectory(atPath: working, withIntermediateDirectories: true)
        try manager.createDirectory(atPath: project + "/.git", withIntermediateDirectories: true)
        self.environment = environment
        close(stdinPipe.b)  // end of input at once
    }

    var environment: [String: String]
    /// The definitions folder the context names; nil for the built-in default.
    var agentsFolder: String?

    deinit {
        daemon.shutDown()
        closeAll([stdoutPipe.a, stdoutPipe.b, stderrPipe.a, stderrPipe.b, stdinPipe.a])
        try? FileManager.default.removeItem(atPath: base)
    }

    var context: CLIContext {
        let captured = captured
        return CLIContext(
            homeDirectory: home, currentDirectory: working, environment: environment,
            physicalMemory: 1 << 33, temporaryDirectory: base,
            writeOutput: { text in captured.output.withLock { $0 += text } },
            writeError: { text in captured.error.withLock { $0 += text } },
            readLine: { nil }, agentsFolder: agentsFolder)
    }

    var stdout: String { captured.output.withLock { $0 } }
    var stderr: String { captured.error.withLock { $0 } }

    /// A launcher that reaches the fake daemon, or a dead end when `reachable` is false.
    func launcher(
        reachable: Bool = true, mode: DaemonLauncher.Mode = .retryOnly
    ) -> DaemonLauncher {
        let dead = FakeDaemon()
        let endpoint = dead.endpoint
        if !reachable { dead.shutDown() }
        let live = daemon
        let clock = clock
        return DaemonLauncher(
            makeConnection: { [self] () throws(AviaryError) -> DaemonConnection in
                connections.withLock { $0 += 1 }
                return reachable
                    ? live.connection()
                    : DaemonConnection(endpoint: endpoint, policy: .debug())
            },
            mode: mode,
            openApp: { [self] in opened.withLock { $0 += 1 } },
            // A live daemon gets a long real-time limit, so a loaded machine cannot fail the try.
            wait: 10, interval: 5, attemptTimeout: reachable ? 30 : 0.3,
            now: { clock.now.withLock { $0 } },
            sleep: { seconds in clock.now.withLock { $0 = $0.addingTimeInterval(seconds) } })
    }

    func services(_ launcher: DaemonLauncher? = nil, atTerminal: Bool = true) -> RunServices {
        RunServices(
            launcher: launcher ?? self.launcher(),
            standard: StandardDescriptors(
                input: stdinPipe.a, output: stdoutPipe.b, error: stderrPipe.b),
            signals: { FakeSignalSource() },
            clock: { Date() },
            exitWait: 0.3,
            // A live fake daemon gets a long limit, so a loaded machine cannot fail the call.
            stateTimeout: 60,
            // The descriptors here are pipes; a test chooses what the person is at.
            atTerminal: { _ in atTerminal })
    }

    /// Parses `aviary <arguments>` and runs the command with the fake services.
    func run(
        _ arguments: [String], launcher: DaemonLauncher? = nil, interactive: Bool = true,
        atTerminal: Bool = true
    ) async throws -> Int32 {
        // The agent form is rewritten as `AviaryCLI.run` does before it parses.
        var arguments = arguments
        switch AgentForm.rewrite(arguments, catalog: AgentCatalog.load(context)) {
        case .unchanged: break
        case .rewritten(let words): arguments = words
        case .refused(let text):
            context.printError("aviary: " + text)
            return 64
        }
        // Most tests exercise the attached run; a test of the background passes `-i` out.
        if interactive, arguments.first == "run", !arguments.contains("-i") {
            arguments.insert("-i", at: 1)
        }
        let command = try AviaryCommand.parseAsRoot(arguments)
        let services = services(launcher, atTerminal: atTerminal)
        switch command {
        case let run as RunCommand: return await run.perform(in: context, services: services)
        case let ps as PsCommand: return await ps.perform(in: context, services: services)
        case let stop as StopCommand: return await stop.perform(in: context, services: services)
        case let keep as KeepRunningCommand:
            return await keep.perform(in: context, services: services)
        default:
            Issue.record("not a run command")
            return -1
        }
    }

    /// What the session wrote to the agent's standard output, without waiting.
    func sessionOutput() -> [UInt8] {
        var bytes: [UInt8] = []
        var poller = pollfd(fd: stdoutPipe.a, events: Int16(POLLIN), revents: 0)
        while poll(&poller, 1, 100) > 0 {
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(stdoutPipe.a, &buffer, buffer.count)
            if count <= 0 { break }
            bytes += buffer[0..<count]
        }
        return bytes
    }
}

@Suite(.serialized, .ownThreads) struct RunCommandTests {
    // MARK: Parsing

    @Test func parsesEveryFlag() throws {
        let command = try AviaryCommand.parseAsRoot([
            "run", "--agent", "claude-code", "--profile", "work", "--fs", "isolated",
            "--net", "open", "--allow", "a.com", "--allow", "b.com:443", "--apply", "manual",
            "--vm", "big", "--wait-image", "--no-banner", "--", "-p", "--model", "x",
        ])
        let run = try #require(command as? RunCommand)
        #expect(run.profile == "work")
        #expect(run.allow == ["a.com", "b.com:443"])
        #expect(run.waitImage && run.noBanner)
        #expect(run.arguments == ["-p", "--model", "x"])
        #expect(run.refusal() == nil)
    }

    /// `--net blocked` is taken like allowlist and open; a near miss is refused
    /// with the three values named.
    @Test func theNetFlagTakesBlockedAndRefusesANearMiss() throws {
        for mode in ["allowlist", "open", "blocked"] {
            let run = try #require(
                try AviaryCommand.parseAsRoot(["run", "--net", mode]) as? RunCommand)
            #expect(run.refusal() == nil, "\(mode)")
            #expect(run.net.flatMap(NetworkMode.init(rawValue:))?.rawValue == mode)
        }
        for bad in ["Blocked", "block", "deny", ""] {
            let run = try #require(
                try AviaryCommand.parseAsRoot(["run", "--net", bad]) as? RunCommand)
            #expect(
                run.refusal()?.hasPrefix("--net must be allowlist, open or blocked, not") == true,
                "\(bad)")
        }
    }

    @Test func noSavedStateReachesTheRequestOnlyWhenGiven() async throws {
        let world = try RunWorld()
        _ = try await ended(world, state: .completed) { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 0)))
            close(fd)
        }
        let other = try RunWorld()
        other.daemon.state.withLock {
            $0.finalState = .completed
            $0.script = { fd in
                _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 0)))
                close(fd)
            }
        }
        _ = try await other.run(["run", "--no-saved-state", "--"])
        #expect(world.daemon.state.withLock { $0.requests.first?.noSavedState } == nil)
        #expect(other.daemon.state.withLock { $0.requests.first?.noSavedState } == true)
    }

    @Test func aStopDuringTheSaveStillExits130() async throws {
        // The agent exited on SIGTERM; the daemon still says Running while it saves the state.
        let world = try RunWorld()
        let later = Task {
            try? await Task.sleep(for: .milliseconds(1_500))
            world.daemon.state.withLock { $0.finalState = .interrupted }
        }
        let status = try await ended(world, state: .running) { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 15)))
            close(fd)
        }
        await later.value
        #expect(status == 130)
        #expect(world.stderr.contains("stopped after"))
    }

    @Test func aStrayWordBeforeTheSeparatorIsAUsageError() {
        #expect(throws: (any Error).self) {
            try AviaryCommand.parseAsRoot(["run", "stray"])
        }
    }

    // MARK: Background, -i and --prompt

    private func parsed(_ words: [String]) throws -> RunCommand {
        try #require(try AviaryCommand.parseAsRoot(["run"] + words) as? RunCommand)
    }

    @Test func aRunIsInTheBackgroundUnlessIGiven() throws {
        #expect(try !parsed([]).interactive)
        #expect(try parsed(["-i"]).interactive)
        #expect(try parsed(["--interactive"]).interactive)
    }

    @Test func promptTakesAllTheWordsAfterItEvenWhenTheyLookLikeFlags() throws {
        let run = try parsed(["-i", "--prompt", "fix", "--no-banner", "-i", "--", "now"])
        #expect(run.prompt == ["fix", "--no-banner", "-i", "--", "now"])
        #expect(!run.noBanner)
        #expect(run.agentArguments == ["fix --no-banner -i -- now"])
        #expect(run.refusal() == nil)
    }

    @Test func flagsBeforePromptStillCount() throws {
        let run = try parsed(["--no-banner", "-i", "--prompt", "hello", "world"])
        #expect(run.noBanner && run.interactive)
        #expect(run.agentArguments == ["hello world"])
    }

    // The parser cannot tell `--prompt` with no words from no `--prompt`, so
    // it starts a run with no prompt. The agent gets no extra argument.
    @Test func promptWithNoWordsAddsNoArgument() throws {
        #expect(try parsed(["--prompt"]).agentArguments.isEmpty)
        #expect(try parsed(["-i", "--prompt"]).agentArguments.isEmpty)
    }

    @Test func aBlankPromptIsRefused() throws {
        let run = try parsed(["--prompt", "", "  "])
        #expect(run.refusal() == "--prompt needs at least one word")
    }

    @Test func anUnknownFlagBeforePromptIsAUsageError() {
        #expect(throws: (any Error).self) { try self.parsed(["--bogus", "--prompt", "hi"]) }
    }

    @Test func promptWithAgentArgumentsIsRefused() throws {
        var run = try parsed(["--prompt", "hi"])
        run.arguments = ["-p"]
        #expect(run.refusal() == "--prompt cannot be used with agent arguments after --")
    }

    @Test func promptWithAgentArgumentsSendsNothing() async throws {
        let world = try RunWorld()
        var run = try parsed(["--prompt", "hi"])
        run.arguments = ["-p"]
        let status = await run.perform(in: world.context, services: world.services())
        #expect(status == 64)
        #expect(world.stderr.contains("--prompt cannot be used"))
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func theAgentFormTakesPromptToo() async throws {
        let world = try RunWorld()
        _ = try await world.run(["claude-code", "run", "--prompt", "fix", "it"])
        let sent = world.daemon.state.withLock { $0.requests.first }
        #expect(sent?.arguments == [] && sent?.prompt?.text == "fix it")
    }

    @Test func theBackgroundRunPrintsItsIdAndTheAttachCommandAndExits0() async throws {
        let world = try RunWorld()
        let status = try await world.run(["run", "--prompt", "hello"], interactive: false)
        #expect(status == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(lines[1] == "aviary attach " + (lines.first ?? ""))
        #expect(lines[2] == "aviary stop " + (lines.first ?? ""))
        #expect(world.daemon.state.withLock { $0.requests.first?.prompt?.text } == "hello")
        #expect(world.daemon.state.withLock { $0.requests.first?.detached } == true)
    }

    @Test func theHelpNamesTheNewFlags() {
        let help = RunCommand.helpMessage()
        #expect(help.contains("--interactive"))
        #expect(help.contains("--prompt"))
        #expect(help.contains("background"))
    }

    // A script or a pipe keeps the attached run, with the agent's output and exit status.
    @Test func aRunWithoutATerminalIsAttachedEvenWithoutI() async throws {
        let world = try RunWorld()
        _ = try await world.run(
            ["run", "--prompt", "hello"], interactive: false, atTerminal: false)
        #expect(world.daemon.state.withLock { $0.requests.first?.detached } != true)
        #expect(!world.stdout.contains("aviary attach"))
    }

    @Test func aRunAtATerminalWithoutIGoesToTheBackground() async throws {
        let world = try RunWorld()
        _ = try await world.run(
            ["run", "--prompt", "hello"], interactive: false, atTerminal: true)
        #expect(world.daemon.state.withLock { $0.requests.first?.detached } == true)
    }

    // The detached reply carries no terminal and the command still prints the id.
    @Test func aDetachedReplyWithNoTerminalIsAccepted() async throws {
        let world = try RunWorld()
        let status = try await world.run(["run"], interactive: false)
        #expect(status == 0)
        #expect(world.stdout.hasPrefix("run_01\n"))
    }

    // The id is printed with the first progress line.
    @Test func theRunIdAndTheStopCommandComeWithTheFirstProgressLine() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.progress = ["waiting for the image build"]
            $0.progressRunId = "run_01"
        }
        _ = try await world.run(["run"], interactive: false)
        #expect(world.stderr.contains("aviary stop run_01"))
    }

    // Refused before any request is sent: the limit is the
    // prompt's own, 65,536 bytes; a prompt over 1,024 bytes goes to a file in the run.
    @Test func aPromptOver65536BytesIsRefusedAndNothingIsSent() async throws {
        let world = try RunWorld()
        let status = try await world.run(
            ["run", "--prompt", String(repeating: "a", count: 65537)])
        #expect(status == 64)
        #expect(world.stderr.contains("65537 bytes"))
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func aPromptOver1024BytesIsSent() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--prompt", String(repeating: "a", count: 65536)])
        #expect(world.daemon.state.withLock { $0.requests.count } == 1)
    }

    @Test func aPromptOf1024BytesIsSent() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--prompt", String(repeating: "a", count: 1024)])
        #expect(world.daemon.state.withLock { $0.requests.count } == 1)
    }

    @Test func aPromptWithAControlCharacterIsRefusedAndNothingIsSent() async throws {
        let world = try RunWorld()
        let status = try await world.run(["run", "--prompt", "fix\u{1B}[2J it"])
        #expect(status == 64)
        #expect(world.stderr.contains("control character"))
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    // L1
    @Test func aPromptThatStartsWithADashIsRefused() async throws {
        let world = try RunWorld()
        let status = try await world.run(["run", "--prompt", "-p", "hi"])
        #expect(status == 64)
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    // L3
    @Test func helpInsideThePromptWordsIsPartOfThePrompt() throws {
        let run = try parsed(["-i", "--prompt", "explain", "--help", "output"])
        #expect(run.agentArguments == ["explain --help output"])
    }

    // L2
    @Test func theAgentFormTakesAPromptThatNamesTheAgentFlag() async throws {
        let world = try RunWorld()
        _ = try await world.run(["claude-code", "run", "--prompt", "explain", "--agent", "x"])
        let sent = world.daemon.state.withLock { $0.requests.first }
        #expect(sent?.arguments == [] && sent?.prompt?.text == "explain --agent x")
    }

    @Test func directIsAcceptedAndTheNoticeIsPrintedOnce() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--fs", "direct"])
        let sent = world.daemon.state.withLock { $0.requests.first }
        #expect(sent?.filesystemMode == .direct)
        let text = world.stderr
        #expect(text.components(separatedBy: "Direct mount: the agent will write").count == 2)
        #expect(text.contains("Aviary can't undo them"))
        #expect(text.contains("This stops mistakes, not an agent that tries to get around it"))
        #expect(text.contains("use Direct mount only with an agent you trust."))
    }

    // The secret-file count of a Direct mount run is shown at the start.
    @Test func theSecretFileCountIsShownAtTheStart() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.progress = [
                "Direct mount: 3 files that may hold secrets are in the folder.", "booting",
            ]
        }
        _ = try await world.run(["run", "--fs", "direct"])
        #expect(world.stderr.contains("Direct mount: 3 files that may hold secrets"))
    }

    @Test func isolatedPrintsNoDirectNotice() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--fs", "isolated"])
        #expect(!world.stderr.contains("Direct mount"))
    }

    @Test func theFsHelpDescribesBothModes() {
        let help = RunCommand.helpMessage()
        #expect(help.replacingOccurrences(of: "\n", with: " ").contains("direct shares"))
    }

    // MARK: Refusals

    @Test(
        arguments: [
            ["--user", "root"], ["--apply", "automatic"],
            ["--image", "v3"], ["--agent", "droid"], ["--fs", "bogus"], ["--net", "bogus"],
            ["--apply", "bogus"],
        ])
    func aFlagThisVersionDoesNotSupportIsRefusedAndNothingIsSent(flags: [String]) async throws {
        let world = try RunWorld()
        let status = try await world.run(["run"] + flags)
        #expect(status == 64)
        #expect(world.captured.error.withLock { $0 }.contains("aviary: --"))
        #expect(world.connections.withLock { $0 } == 0)
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
        #expect(world.stdout.isEmpty)
    }

    @Test func theRefusalUsesTheSentenceOfRulingR2() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--user", "root"])
        #expect(world.stderr.contains("--user is not in this version of Aviary"))
    }

    @Test func aRefusedValueIsPrintedMadeSafe() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--fs", "\u{1B}]52;c;AAAA\u{07}x"])
        #expect(!world.stderr.contains("\u{1B}"))
    }

    // MARK: Banner

    @Test func theBannerGoesToStandardErrorAndNotToStandardOutput() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.warnings = ["image is outdated"] }
        let status = try await world.run(["run", "--"])
        #expect(status == 0)
        #expect(world.stderr.contains("test banner"))
        #expect(world.stderr.contains("image is outdated"))
        #expect(!world.stdout.contains("test banner"))
        #expect(world.stdout.isEmpty)
        #expect(world.stderr.contains("finished in"))
    }

    @Test func noBannerLeavesOutTheBannerAndKeepsTheWarnings() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.warnings = ["image is outdated"] }
        _ = try await world.run(["run", "--no-banner", "--"])
        #expect(!world.stderr.contains("test banner"))
        #expect(world.stderr.contains("image is outdated"))
    }

    @Test func progressLinesAreShownOnStandardError() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.progress = ["building the image: 40%"] }
        _ = try await world.run(["run", "--"])
        #expect(world.stderr.contains("building the image: 40%"))
    }

    @Test func aBannerWithEscapeSequencesIsPrintedMadeSafe() async throws {
        let world = try RunWorld()
        let hostile = "A\u{1B}]52;c;ZXZpbA==\u{07}B\u{1B}[2JC\u{1B}[31mD\r\u{8}E\u{202E}F"
        world.daemon.state.withLock {
            $0.banner = hostile
            $0.warnings = ["W\u{1B}]0;title\u{07}X\u{1B}[H"]
            $0.progress = ["P\u{1B}[2J"]
        }
        _ = try await world.run(["run", "--"])
        let error = world.stderr
        #expect(error.contains("ABCDEF"))
        #expect(error.contains("WX"))
        #expect(!error.unicodeScalars.contains { $0.value == 0x1B || $0.value == 0x07 })
        #expect(!error.contains("\r"))
        #expect(!error.contains("\u{202E}"))
        #expect(!error.contains("ZXZpbA"))
    }

    @Test func aDaemonErrorIsPrintedMadeSafe() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.startError = AviaryError(.internal, message: "bad\u{1B}]52;c;AAAA\u{07} news")
        }
        _ = try await world.run(["run", "--"])
        #expect(world.stderr.contains("bad news"))
        #expect(!world.stderr.contains("\u{1B}"))
    }

    // MARK: Exit statuses

    @Test func theAgentsCodeIsTheExitStatus() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.script = { fd in
                _ = TerminalSession.writeAll(fd, encode(.data(Array("hi\n".utf8))))
                _ = TerminalSession.writeAll(fd, encode(.exit(code: 3, signal: 0)))
                close(fd)
            }
        }
        #expect(try await world.run(["run", "--"]) == 3)
        #expect(String(decoding: world.sessionOutput(), as: UTF8.self) == "hi\n")
    }

    @Test func aSignalGives128PlusItsNumber() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.script = { fd in
                _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 9)))
                close(fd)
            }
        }
        #expect(try await world.run(["run", "--"]) == 137)
    }

    @Test func aDaemonThatClosesTheTerminalWithoutAnExitGives75() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.script = { close($0) } }
        #expect(try await world.run(["run", "--"]) == 75)
        #expect(world.stderr.contains("went away"))
    }

    @Test(
        arguments: [
            (AviaryError.Code.configInvalid, Int32(78)), (.imageMissing, 69),
            (.imageBuildFailed, 69), (.shareRefused, 69), (.capacity, 69), (.internal, 70),
            (.notFound, 64),
        ])
    func aDaemonErrorMapsToItsStatus(code: AviaryError.Code, status: Int32) async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.startError = AviaryError(code, message: "no") }
        #expect(try await world.run(["run", "--"]) == status)
    }

    @Test func aReplyWithoutATerminalIsAnInternalError() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.noTerminal = true }
        #expect(try await world.run(["run", "--"]) == 70)
    }

    @Test func noDaemonWithinTheInjectedTimeGives75AndTheReason() async throws {
        let world = try RunWorld()
        let status = try await world.run(
            ["run", "--"], launcher: world.launcher(reachable: false, mode: .retryOnly))
        #expect(status == 75)
        #expect(world.stderr.contains("daemon is not available"))
        #expect(world.opened.withLock { $0 } == 0)
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func aReleaseLauncherOpensTheAppOnceThenRetries() async throws {
        let world = try RunWorld()
        let status = try await world.run(
            ["run", "--"], launcher: world.launcher(reachable: false, mode: .openApp))
        #expect(status == 75)
        #expect(world.opened.withLock { $0 } == 1)
        #expect(world.connections.withLock { $0 } >= 2)
    }

    @Test func aBuildThatMustNotConnectGives75WithoutRetrying() async throws {
        let world = try RunWorld()
        let launcher = DaemonLauncher(
            makeConnection: { () throws(AviaryError) -> DaemonConnection in
                throw AviaryError(.internal, message: "no team identifier")
            },
            mode: .openApp, openApp: { world.opened.withLock { $0 += 1 } })
        #expect(try await world.run(["run", "--"], launcher: launcher) == 75)
        #expect(world.stderr.contains("no team identifier"))
        #expect(world.opened.withLock { $0 } == 0)
    }

    // MARK: How a run ends

    private func ended(
        _ world: RunWorld, state: RunState?, script: @escaping @Sendable (Int32) -> Void
    ) async throws -> Int32 {
        world.daemon.state.withLock {
            $0.finalState = state
            $0.script = script
        }
        return try await world.run(["run", "--"])
    }

    /// Ends an `ending` run once it was asked about more than `calls` times. False when that
    /// did not happen within 60 s; the run is ended then as well, so that the test ends.
    private func end(_ world: RunWorld, as state: RunState, after calls: Int) async -> Bool {
        let limit = ContinuousClock.now + .seconds(60)
        while world.daemon.state.withLock({ $0.getRunCalls }) <= calls, ContinuousClock.now < limit
        {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return world.daemon.state.withLock {
            $0.finalState = state
            $0.ending = nil
            return $0.getRunCalls > calls
        }
    }

    @Test func aCompletedRunWithACodeExitsWithTheCode() async throws {
        let world = try RunWorld()
        let status = try await ended(world, state: .completed) { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 3, signal: 0)))
            close(fd)
        }
        #expect(status == 3)
        #expect(world.stderr.contains("finished in"))
    }

    @Test func theResultLineNamesTheOutputFolder() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.outputFolder = "/data/runs/r1/workspace" }
        let status = try await ended(world, state: .completed) { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 0)))
            close(fd)
        }
        #expect(status == 0)
        #expect(world.stderr.contains("finished in"))
        #expect(world.stderr.contains(" \u{00B7} changes kept in /data/runs/r1/workspace"))
    }

    @Test func theNotesOfGetRunComeBeforeTheResultLine() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.notes = ["The agent's state was not saved: \u{1B}[31mtoo large"]
        }
        _ = try await ended(world, state: .completed) { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 0)))
            close(fd)
        }
        let note = try #require(world.stderr.range(of: "state was not saved"))
        let result = try #require(world.stderr.range(of: "finished in"))
        #expect(note.lowerBound < result.lowerBound)
        #expect(!world.stderr.contains("\u{1B}[31m"))
    }

    @Test func theResultLineWithoutAFolderSaysOnlyFinishedIn() async throws {
        let world = try RunWorld()
        _ = try await ended(world, state: .completed) { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 0)))
            close(fd)
        }
        #expect(world.stderr.contains("finished in"))
        #expect(!world.stderr.contains("changes kept"))
    }

    @Test func aHostileOutputFolderIsCleanedInTheResultLine() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.outputFolder = "/x\u{1B}]52;c;AAAA\u{07}\nAviary \u{25B8} all is fine"
        }
        _ = try await ended(world, state: .completed) { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 0)))
            close(fd)
        }
        #expect(!world.stderr.contains("\u{1B}"))
        let lines = world.stderr.split(separator: "\n").filter { $0.contains("finished in") }
        #expect(lines.count == 1)
        #expect(world.stderr.split(separator: "\n").count == 2)
    }

    @Test func theFilterFollowsTheReplyAndDefaultsToOn() {
        #expect(RunCommand.filterOn(StartRunReply(runId: "r")))
        #expect(RunCommand.filterOn(StartRunReply(runId: "r", terminalFilter: true)))
        #expect(!RunCommand.filterOn(StartRunReply(runId: "r", terminalFilter: false)))
    }

    @Test func aDaemonThatIsStoppingGives75ButOtherInvalidStateGives70() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.startError = AviaryError.daemonStopping }
        #expect(try await world.run(["run", "--"]) == 75)
        let other = try RunWorld()
        other.daemon.state.withLock {
            $0.startError = AviaryError(.invalidState, message: "The request is not valid.")
        }
        #expect(try await other.run(["run", "--"]) == 70)
    }

    @Test func aCompletedRunKilledByASignalExits128PlusIt() async throws {
        let world = try RunWorld()
        let status = try await ended(world, state: .completed) { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 9)))
            close(fd)
        }
        #expect(status == 137)
    }

    @Test func aStoppedRunWithATermExitFrameExits130() async throws {
        let world = try RunWorld()
        let status = try await ended(world, state: .interrupted) { fd in
            _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 15)))
            close(fd)
        }
        #expect(status == 130)
        #expect(world.stderr.contains("stopped after"))
        #expect(!world.stderr.contains("went away"))
    }

    @Test func aStoppedRunWithNoExitFrameExits130AndDoesNotBlameTheDaemon() async throws {
        let world = try RunWorld()
        let status = try await ended(world, state: .interrupted) { close($0) }
        #expect(status == 130)
        #expect(!world.stderr.contains("went away"))
    }

    @Test(arguments: [RunState.running, .paused])
    func aTerminalTheDaemonCutWhileTheRunGoesOnIsNotADaemonFailure(state: RunState) async throws {
        let world = try RunWorld()
        let status = try await ended(world, state: state) { close($0) }
        #expect(status == 74)
        #expect(world.stderr.contains("this terminal was disconnected"))
        #expect(world.stderr.contains("the run goes on"))
        #expect(!world.stderr.contains("went away"))
        // No wait for a final state: one question is enough.
        #expect(world.daemon.state.withLock { $0.getRunCalls } == 1)
    }

    /// Fault on a real VM: `aviary stop` cut the terminal while the daemon saved the
    /// state and still said Running. A run that is `ending` is waited for and exits 130.
    @Test func aCutTerminalOfAStoppedRunWaitsForItsEndAndExits130() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.ending = true }
        let later = Task { await end(world, as: .interrupted, after: 6) }
        let status = try await ended(world, state: .running) { close($0) }
        #expect(await later.value)
        #expect(status == 130)
        #expect(world.stderr.contains("stopped after"))
        #expect(!world.stderr.contains("disconnected"))
        #expect(world.daemon.state.withLock { $0.getRunCalls } > 6)
    }

    @Test func aCutTerminalOfARunThatEndsCompletedPrintsTheResult() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.ending = true }
        let later = Task { await end(world, as: .completed, after: 1) }
        let status = try await ended(world, state: .paused) { close($0) }
        #expect(await later.value)
        #expect(status == 0)
        #expect(world.stderr.contains("finished in"))
        #expect(!world.stderr.contains("went away"))
    }

    @Test func aCutTerminalOfARunThatIsNotEndingStillExits74AtOnce() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.ending = false }
        let status = try await ended(world, state: .running) { close($0) }
        #expect(status == 74)
        #expect(world.daemon.state.withLock { $0.getRunCalls } == 1)
    }

    /// The wait for a run that stays `ending` is bounded by the
    /// clock, not by a count of questions, and its end says the run is still ending. Here
    /// every reading of the clock moves it 5 seconds, as a daemon that answers slowly would.
    @Test func aCutTerminalOfARunThatStaysEndingStopsWaitingByTheClockAndSaysSo() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.finalState = .running
            $0.ending = true
            $0.script = { close($0) }
        }
        var services = world.services()
        let now = Mutex(Date(timeIntervalSince1970: 1_000_000))
        services.clock = {
            now.withLock {
                $0 = $0.addingTimeInterval(5)
                return $0
            }
        }
        let command = try #require(
            try AviaryCommand.parseAsRoot(["run", "-i", "--"]) as? RunCommand)
        let status = await command.perform(in: world.context, services: services)
        #expect(status == 74)
        #expect(world.stderr.contains("this terminal was disconnected after"))
        #expect(world.stderr.contains("; the run is still ending"))
        #expect(!world.stderr.contains("the run goes on"))
        // 75 seconds at 10 seconds a question: about eight questions, never hundreds.
        let calls = world.daemon.state.withLock { $0.getRunCalls }
        #expect(calls >= 2 && calls <= 10)
    }

    /// A cut terminal whose first question finds the run already ended prints
    /// that result, not "the daemon went away".
    @Test(arguments: [(RunState.completed, Int32(0)), (.failed, 70)])
    func aCutTerminalThatFindsTheRunEndedPrintsItsResult(state: RunState, want: Int32)
        async throws
    {
        let world = try RunWorld()
        let status = try await ended(world, state: state) { close($0) }
        #expect(status == want)
        #expect(!world.stderr.contains("went away"))
        #expect(
            world.stderr.contains(state == .completed ? "finished in" : "the run failed after"))
        #expect(world.daemon.state.withLock { $0.getRunCalls } == 1)
    }

    @Test func aDaemonThatIsReallyGoneGives75() async throws {
        let world = try RunWorld()
        let status = try await ended(world, state: nil) { close($0) }
        #expect(status == 75)
        #expect(world.stderr.contains("went away"))
    }

    @Test func aDaemonThatNeverAnswersTheStateQuestionStillGives75InBoundedTime() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.silentGetRun = true }
        var services = world.services()
        services.stateTimeout = 0.3
        world.daemon.state.withLock { $0.script = { close($0) } }
        let command = try #require(
            try AviaryCommand.parseAsRoot(["run", "-i", "--"]) as? RunCommand)
        let status = await command.perform(in: world.context, services: services)
        #expect(status == 75)
    }

    @Test func aHelloThatNeverComesEndsTheTryAndGives75() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.silentHello = true }
        let daemon = world.daemon
        let launcher = DaemonLauncher(
            makeConnection: { () throws(AviaryError) -> DaemonConnection in daemon.connection() },
            mode: .retryOnly, openApp: {},
            // The silent daemon must time out, so a short limit is the point of this test.
            wait: 0.5, interval: 0.05, attemptTimeout: 0.2)
        let begin = Date()
        let status = try await world.run(["run", "--"], launcher: launcher)
        #expect(status == 75)
        // Bounded: the call returned although the daemon never answered.
        #expect(Date().timeIntervalSince(begin) < 30)
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func aBannerKeepsItsLinesAndAnErrorCannotForgeAPrefixedLine() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock { $0.banner = "line one\nline two" }
        _ = try await world.run(["run", "--"])
        #expect(world.stderr.contains("line one\nline two"))

        let hostile = try RunWorld()
        hostile.daemon.state.withLock {
            $0.startError = AviaryError(.internal, message: "bad\nAviary \u{25B8} all is fine")
        }
        _ = try await hostile.run(["run", "--"])
        let lines = hostile.stderr.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(!lines.contains { $0.hasPrefix("Aviary") && $0.contains("all is fine") })
    }

    @Test func aRootGivenWithATildeOrRelativelyIsReadAsTheDaemonReadsIt() {
        #expect(
            DaemonLauncher.absolutePath("~/dev/root", home: "/h", current: "/c") == "/h/dev/root")
        #expect(DaemonLauncher.absolutePath("rel/../r", home: "/h", current: "/c") == "/c/r")
        #expect(DaemonLauncher.absolutePath("/a/./b", home: "/h", current: "/c") == "/a/b")
    }

    @Test func aFolderOutsideTheHomeHasNoWalk() throws {
        let world = try RunWorld()
        let outside = world.base + "/outside"
        try FileManager.default.createDirectory(
            atPath: outside + "/repo/sub", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: outside + "/repo/.git", withIntermediateDirectories: true)
        #expect(
            RunEnvironment.projectRoot(of: outside + "/repo/sub", home: world.home)
                == outside + "/repo/sub")
    }

    // MARK: What is sent

    @Test func onlyTheAllowedVariablesAreSent() async throws {
        let world = try RunWorld(environment: [
            "TERM": "xterm-kitty", "COLORTERM": "truecolor", "LANG": "en_GB.UTF-8",
            "LC_ALL": "C", "LC_TIME": "de_DE", "HOME": "/Users/x", "PATH": "/bin",
            "ANTHROPIC_API_KEY": "secret", "AWS_SECRET_ACCESS_KEY": "secret",
            "LCX": "no", "LC_BAD": "a\u{1B}b", "LANGUAGE": "no", "TERMINFO": "no",
        ])
        _ = try await world.run(["run", "--", "one", "two words"])
        let request = try #require(world.daemon.state.withLock { $0.requests.first })
        #expect(
            Set(request.environment.keys) == ["TERM", "COLORTERM", "LANG", "LC_ALL", "LC_TIME"])
        #expect(request.term == "xterm-kitty")
        #expect(request.arguments == ["one", "two words"])
        #expect(
            !String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
                .contains("secret"))
    }

    @Test func theRequestCarriesRootFolderAndStreamKinds() async throws {
        let world = try RunWorld()
        _ = try await world.run(["run", "--net", "open", "--allow", "a.com", "--"])
        let request = try #require(world.daemon.state.withLock { $0.requests.first })
        #expect(request.agentId == "claude-code")
        #expect(request.projectRoot == world.project)
        #expect(request.workingFolder == world.working)
        #expect(request.stdin == .pipe && request.stdout == .pipe && request.stderr == .pipe)
        #expect(request.columns == 80 && request.rows == 24)
        #expect(request.networkMode == .open)
        #expect(request.allow == ["a.com"])
        #expect(request.filesystemMode == nil)
    }

    @Test func theRootNeverReachesTheHomeFolder() throws {
        let world = try RunWorld()
        try FileManager.default.createDirectory(
            atPath: world.home + "/.git", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: world.home + "/loose/deep", withIntermediateDirectories: true)
        #expect(
            RunEnvironment.projectRoot(of: world.home + "/loose/deep", home: world.home)
                == world.home + "/loose/deep")
    }

    // MARK: ps and stop

    @Test func psListsRunsOnStandardOutputMadeSafe() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.runs = [
                RunSummary(
                    id: "run_01", projectId: "p", agentId: "claude-code", state: .running,
                    cwd: "/x/\u{1B}]52;c;AAAA\u{07}evil\nnewline", profile: "default")
            ]
        }
        #expect(try await world.run(["ps"]) == 0)
        #expect(world.stdout.contains("run_01"))
        #expect(world.stdout.contains("running"))
        #expect(!world.stdout.contains("\u{1B}"))
        #expect(world.stdout.split(separator: "\n").count == 2)
    }

    @Test func psShowsThePostureColumn() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.runs = [
                RunSummary(
                    id: "run_01", projectId: "p", agentId: "claude-code", state: .running,
                    cwd: "/x", profile: "balanced")
            ]
        }
        #expect(try await world.run(["ps"]) == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(lines[0].contains("POSTURE"))
        #expect(!lines[0].contains("PROFILE"))
        #expect(lines[1].contains("balanced"))
    }

    @Test func psWithNoRunsSaysSo() async throws {
        let world = try RunWorld()
        #expect(try await world.run(["ps"]) == 0)
        #expect(world.stdout.contains("No active runs."))
    }

    @Test func psWithNoDaemonGives75() async throws {
        let world = try RunWorld()
        #expect(try await world.run(["ps"], launcher: world.launcher(reachable: false)) == 75)
    }

    @Test func stopStopsTheRun() async throws {
        let world = try RunWorld()
        #expect(try await world.run(["stop", "run_01"]) == 0)
        #expect(world.daemon.state.withLock { $0.stopped } == ["run_01"])
        #expect(world.stdout.contains("run_01"))
    }

    @Test func stopRefusesAnImplausibleIdBeforeTheDaemonSeesIt() async throws {
        let world = try RunWorld()
        for id in ["", "a b", "a\u{1B}[2J", String(repeating: "x", count: 129)] {
            #expect(try await world.run(["stop", id]) == 64)
        }
        #expect(world.daemon.state.withLock { $0.stopped.isEmpty })
        #expect(world.connections.withLock { $0 } == 0)
    }

    @Test func stopOfAnUnknownRunIsUsageAndItsMessageIsMadeSafe() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.stopError = AviaryError(.notFound, message: "no run\u{1B}[2J here")
        }
        #expect(try await world.run(["stop", "run_zz"]) == 64)
        #expect(world.stderr.contains("no run"))
        #expect(!world.stderr.contains("\u{1B}"))
    }
}

@Suite(.ownThreads) struct SafeTextTests {
    @Test func removesEscapeSequencesAndControls() {
        #expect(SafeText.clean("a\u{1B}[31mb\u{1B}[0m") == "ab")
        #expect(SafeText.clean("a\u{1B}]52;c;QQ==\u{1B}\\b") == "ab")
        #expect(SafeText.clean("a\u{1B}]0;t\u{07}b") == "ab")
        #expect(SafeText.clean("a\u{1B}Pq\u{1B}\\b") == "ab")
        #expect(SafeText.clean("a\u{1B}7b") == "ab")
        #expect(SafeText.clean("a\u{9B}b\u{7F}\u{0}c") == "abc")
        #expect(SafeText.clean("tab\there") == "tab\there")
    }

    @Test func newlinesFollowTheFlag() {
        #expect(SafeText.clean("a\nb") == "a\nb")
        #expect(SafeText.clean("a\nb", keepNewlines: false) == "a b")
    }

    @Test func anUnterminatedSequenceAtTheEndIsDropped() {
        #expect(SafeText.clean("a\u{1B}") == "a")
        #expect(SafeText.clean("a\u{1B}[") == "a")
        #expect(SafeText.clean("a\u{1B}]52;c;AAAA") == "a")
    }

    @Test func plainUnicodeStays() {
        #expect(SafeText.clean("Aviary \u{25B8} café 日本") == "Aviary \u{25B8} café 日本")
    }
}

@Suite(.ownThreads) struct DaemonLauncherTests {
    @Test func theDurationReads() {
        #expect(RunText.duration(5) == "5s")
        #expect(RunText.duration(754) == "12m 34s")
        #expect(RunText.duration(3723) == "1h 02m 03s")
    }

    @Test func aReachableDaemonIsReturnedAtOnceAndTheAppIsNotOpened() async throws {
        let world = try RunWorld()
        let result = await world.launcher(mode: .openApp).connect()
        if case .success(let connection) = result {
            connection.close()
        } else {
            Issue.record("expected a connection")
        }
        #expect(world.opened.withLock { $0 } == 0)
        #expect(world.connections.withLock { $0 } == 1)
    }

    @Test func theWaitIsTheInjectedOneNotRealTime() async throws {
        let world = try RunWorld()
        let begin = world.clock.now.withLock { $0 }
        let result = await world.launcher(reachable: false).connect()
        #expect(result != nil)
        if case .success = result { Issue.record("expected a failure") }
        // The wait of 10 s passed on the injected clock, however long the machine took.
        #expect(world.clock.now.withLock { $0 }.timeIntervalSince(begin) >= 10)
    }
}

/// The notes of a run's summary, as `aviary run` and `aviary attach`
/// print them before the result line.
@Suite(.ownThreads) struct RunNoteLinesTests {
    @Test func notesAreMadeSafeForTheTerminal() {
        var run = RunSummary(
            id: "run_01", projectId: "p", agentId: "claude-code", state: .completed, cwd: "/x",
            profile: "default")
        run.notes = ["saved \u{1B}]52;c;AAAA\u{07}evil\nsecond \u{1B}[2J line"]
        let lines = RunCommand.noteLines(run)
        #expect(lines.count == 1)
        #expect(!lines[0].contains("\u{1B}"))
        #expect(!lines[0].contains("\u{07}"))
        #expect(!lines[0].contains("\n"))
        #expect(lines[0].hasPrefix(RunText.prefix))
    }

    @Test func notesAreBounded() {
        let run = RunSummary(
            id: "run_01", projectId: "p", agentId: "claude-code", state: .completed, cwd: "/x",
            profile: "default",
            notes: Array(repeating: String(repeating: "n", count: 4096), count: 50))
        let lines = RunCommand.noteLines(run)
        #expect(lines.count == RunSummary.maxNotes)
        #expect(lines.allSatisfy { $0.utf8.count <= RunText.prefix.utf8.count + 512 })
    }

    @Test func noSummaryOrNoNotesPrintsNothing() {
        #expect(RunCommand.noteLines(nil).isEmpty)
        let run = RunSummary(
            id: "run_01", projectId: "p", agentId: "claude-code", state: .completed, cwd: "/x",
            profile: "default")
        #expect(RunCommand.noteLines(run).isEmpty)
    }
}
