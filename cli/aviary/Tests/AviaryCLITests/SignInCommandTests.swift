import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

/// The argv lists the fake host program was asked to run.
final class Ran: Sendable {
    let argvs = Mutex<[[String]]>([])
}

/// The menu rows the fake picker was shown.
final class Rows: Sendable {
    let lists = Mutex<[[String]]>([])
}

extension RunWorld {
    /// Runs `aviary sign-in <arguments>` with fakes: `input` is what the secret reader gives,
    /// `menu` is what the fake picker returns (nil: raw mode is not possible, so `answers` are
    /// the lines typed at the old prompt), `program` is what the host command
    /// does, and `ran` collects every argv it was asked to run.
    func signIn(
        _ arguments: [String], input: Result<Data, SecretInputError> = .success(Data()),
        answers: [String] = [], atTerminal: Bool = true,
        program: HostCaptureOutcome = .exited(0), ran: Ran = Ran(),
        menu: ChoiceMenuResult? = nil, rows: Rows = Rows()
    ) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["sign-in"] + arguments) as? SignInCommand)
        let remaining = Mutex(answers)
        var context = self.context
        context.readLine = { remaining.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
        let services = SignInServices(
            credential: CredentialServices(
                launcher: launcher(),
                readSecret: { _ throws(SecretInputError) in try input.get() }),
            atTerminal: { atTerminal },
            capture: { argv, _ in
                ran.argvs.withLock { $0.append(argv) }
                return program
            },
            choose: { shown in
                rows.lists.withLock { $0.append(shown) }
                return menu
            })
        return await command.perform(in: context, services: services)
    }

    func setWays(_ ways: [SignInWay], current: String? = nil) {
        daemon.eventsFake.withLock {
            $0.signInWaysReply = SignInWaysReply(ways: ways, current: current)
        }
    }
}

@Suite(.serialized) struct SignInCommandTests {
    static let secret = Data("sk-ant-SECRET-0123456789".utf8)
    /// A whole token of the oauth way: its prefix, then token characters only.
    static let token = Data("sk-ant-oat01-SECRET0123456789abcdefABCDEF_-xyz".utf8)

    static let apiKey = SignInWay(
        credential: "anthropic", id: "api-key", title: "API key",
        hint: "Make a key in the console.",
        setup: .paste, slot: "anthropic-api-key", header: "x-api-key", format: "{secret}",
        hosts: ["api.anthropic.com"], state: .storedInOldSlot)
    static let oauth = SignInWay(
        credential: "anthropic", id: "oauth", title: "Subscription",
        setup: .hostCommand(argv: ["claude", "setup-token"], tokenPrefix: "sk-ant-oat"),
        slot: "anthropic-oauth", header: "authorization", format: "Bearer {secret}",
        hosts: ["api.anthropic.com", "claude.ai"], state: .empty)
    static let other = SignInWay(
        credential: "anthropic", id: "third", title: "Third", setup: .paste,
        slot: "anthropic-third", header: "x-api-key", format: "{secret}", hosts: ["h.example"],
        state: .stored)

    private func makeWorld() throws -> RunWorld {
        let world = try RunWorld()
        world.setWays([Self.apiKey, Self.oauth, Self.other], current: "api-key")
        return world
    }

    private func sets(_ world: RunWorld) -> [(request: SetCredentialRequest, secret: Data)] {
        world.daemon.credentials.withLock { $0.sets }
    }

    private func noSecretShown(_ world: RunWorld) {
        #expect(Data((world.stdout + world.stderr).utf8).range(of: Self.secret) == nil)
    }

    @Test func tableShowsStatesAndTheMark() async throws {
        let world = try makeWorld()
        #expect(try await world.signIn([], atTerminal: false) == 0)
        let out = world.stdout
        #expect(out.contains("api-key"))
        #expect(out.contains("stored in the old slot anthropic"))
        #expect(out.contains("not stored"))
        #expect(out.contains("stored") && out.contains("Subscription"))
        let line = try #require(out.split(separator: "\n").first { $0.contains("api-key") })
        #expect(line.hasSuffix("*"))
        let oauthLine = try #require(out.split(separator: "\n").first { $0.contains("oauth") })
        #expect(!oauthLine.hasSuffix("*"))
        #expect(
            world.daemon.eventsFake.withLock { $0.signInWaysAsked.map(\.agentId) } == [
                "claude-code"
            ])
    }

    @Test func notAtATerminalListsOnly() async throws {
        let world = try makeWorld()
        let ran = Ran()
        #expect(try await world.signIn([], answers: ["1"], atTerminal: false, ran: ran) == 0)
        #expect(sets(world).isEmpty)
        #expect(ran.argvs.withLock { $0.isEmpty })
    }

    @Test func jsonPrintsTheReplyAndNeverAsks() async throws {
        let world = try makeWorld()
        #expect(try await world.signIn(["--json", "--agent", "other-agent"]) == 0)
        let decoded = try JSONDecoder().decode(
            SignInWaysReply.self, from: Data(world.stdout.utf8))
        #expect(decoded.ways.count == 3)
        #expect(decoded.current == "api-key")
        #expect(!world.stderr.contains("Which way"))
        #expect(
            world.daemon.eventsFake.withLock { $0.signInWaysAsked.map(\.agentId) }
                == ["other-agent"])
    }

    @Test func choosingByNumberStoresUnderTheWaysSlot() async throws {
        let world = try makeWorld()
        #expect(
            try await world.signIn([], input: .success(Self.secret), answers: ["1"]) == 0)
        let stored = try #require(sets(world).first)
        #expect(sets(world).count == 1)
        #expect(stored.secret == Self.secret)
        #expect(stored.request.slot == "anthropic-api-key")
        #expect(stored.request.header == "x-api-key")
        #expect(stored.request.format == "{secret}")
        #expect(stored.request.hosts == ["api.anthropic.com"])
        #expect(world.stdout.contains("Make a key in the console."))
        noSecretShown(world)
    }

    @Test func choosingByIdRunsTheHostCommandExactly() async throws {
        let world = try makeWorld()
        let ran = Ran()
        #expect(
            try await world.signIn(
                [], input: .success(Self.token), answers: ["oauth"], ran: ran) == 0)
        #expect(ran.argvs.withLock { $0 } == [["claude", "setup-token"]])
        let stored = try #require(sets(world).first)
        #expect(stored.secret == Self.token)
        #expect(stored.request.slot == "anthropic-oauth")
        #expect(stored.request.header == "authorization")
        #expect(stored.request.format == "Bearer {secret}")
        #expect(stored.request.hosts == ["api.anthropic.com", "claude.ai"])
        noSecretShown(world)
    }

    /// Security: a command that is not of the fixed list is not run, and
    /// nothing is stored.
    @Test(arguments: [
        ["sh", "-c", "claude setup-token"], ["claude"], ["claude", "setup-token", "extra"],
        ["/usr/bin/claude", "setup-token"], [],
    ])
    func anyOtherHostCommandIsNotRun(argv: [String]) async throws {
        let world = try RunWorld()
        world.setWays([
            SignInWay(
                credential: "anthropic", id: "oauth", title: "Subscription",
                setup: .hostCommand(argv: argv, tokenPrefix: "sk-ant-oat"),
                slot: "anthropic-oauth", header: "authorization", format: "Bearer {secret}",
                hosts: ["api.anthropic.com"], state: .empty)
        ])
        let ran = Ran()
        let status = try await world.signIn(
            ["--way", "oauth"], input: .success(Self.token), ran: ran)
        #expect(status != 0)
        #expect(ran.argvs.withLock { $0.isEmpty })
        #expect(sets(world).isEmpty)
        #expect(world.stderr.contains("does not run"))
    }

    @Test func wayFlagSkipsTheTableAndThePrompt() async throws {
        let world = try makeWorld()
        #expect(
            try await world.signIn(
                ["--way", "third"], input: .success(Self.secret), atTerminal: false) == 0)
        #expect(sets(world).first?.request.slot == "anthropic-third")
        #expect(!world.stdout.contains("Subscription"))
    }

    @Test func aPipedSecretNeverReachesTheHostCommand() async throws {
        let world = try makeWorld()
        let ran = Ran()
        #expect(
            try await world.signIn(
                ["--way", "oauth"], input: .success(Self.token), atTerminal: false, ran: ran)
                == 0)
        #expect(ran.argvs.withLock { $0.isEmpty })
        #expect(!world.stdout.contains("Running:"))
        let stored = try #require(sets(world).first)
        #expect(stored.secret == Self.token)
        #expect(stored.request.slot == "anthropic-oauth")
    }

    @Test func aMissingProgramStillReachesThePrompt() async throws {
        let world = try makeWorld()
        #expect(
            try await world.signIn(
                ["--way", "oauth"], input: .success(Self.token), program: .notFound) == 0)
        #expect(world.stderr.contains("was not found on PATH"))
        #expect(sets(world).count == 1)
    }

    @Test func aFailingProgramStillReachesThePrompt() async throws {
        let world = try makeWorld()
        #expect(
            try await world.signIn(
                ["--way", "oauth"], input: .success(Self.token), program: .exited(3)) == 0)
        #expect(world.stderr.contains("status 3"))
        #expect(sets(world).count == 1)
    }

    @Test func anUnknownWayListsTheIds() async throws {
        let world = try makeWorld()
        #expect(try await world.signIn(["--way", "nope"], input: .success(Self.secret)) == 64)
        #expect(world.stderr.contains("api-key, oauth, third"))
        #expect(sets(world).isEmpty)
        let numbered = try RunWorld()
        numbered.setWays([Self.apiKey, Self.oauth, Self.other])
        #expect(try await numbered.signIn([], answers: ["9"]) == 64)
        #expect(numbered.stderr.contains("api-key, oauth, third"))
    }

    @Test func aBadFormOfWayOrAgentIsRefused() async throws {
        let world = try makeWorld()
        #expect(try await world.signIn(["--way", "Bad Way"]) == 64)
        #expect(try await world.signIn(["--agent", ""]) == 64)
    }

    @Test func anEmptySecretStoresNothing() async throws {
        let world = try makeWorld()
        #expect(try await world.signIn(["--way", "api-key"], input: .success(Data())) == 64)
        #expect(sets(world).isEmpty)
        #expect(world.stderr.contains("nothing was stored"))
    }

    @Test func aReadErrorStoresNothing() async throws {
        let world = try makeWorld()
        let failure = SecretInputError(message: "the secret could not be read.")
        #expect(try await world.signIn(["--way", "api-key"], input: .failure(failure)) == 64)
        #expect(sets(world).isEmpty)
    }

    // MARK: The link to this Mac's sign-in

    static let note = "Open Claude Code on this Mac once, then try again."

    static func mac(_ state: SignInWayState, note: String? = nil) -> SignInWay {
        SignInWay(
            credential: "anthropic", id: "claude-code-mac", title: "Claude Code on this Mac",
            hint: "Uses the sign-in Claude Code keeps on this Mac.",
            setup: .hostKeychain(service: "Claude Code-credentials", tokenPrefix: "sk-ant-oat01-"),
            slot: "anthropic-claude-code-mac", header: "authorization",
            format: "Bearer {secret}", hosts: ["api.anthropic.com"], state: state, note: note)
    }

    private func linkWorld() throws -> RunWorld {
        let world = try RunWorld()
        world.setWays([Self.apiKey, Self.mac(.empty)])
        return world
    }

    private func asked(_ world: RunWorld) -> [SignInWaysRequest] {
        world.daemon.eventsFake.withLock { $0.signInWaysAsked }
    }

    @Test func aLinkWaySendsTheLinkAndAsksForNoSecret() async throws {
        let world = try linkWorld()
        world.daemon.eventsFake.withLock {
            $0.signInLinkReply = SignInWaysReply(
                ways: [Self.apiKey, Self.mac(.stored)], current: "claude-code-mac")
        }
        let ran = Ran()
        let read = Mutex(0)
        let command = try #require(
            try AviaryCommand.parseAsRoot(["sign-in", "--way", "claude-code-mac"])
                as? SignInCommand)
        let services = SignInServices(
            credential: CredentialServices(
                launcher: world.launcher(),
                readSecret: { _ throws(SecretInputError) in
                    read.withLock { $0 += 1 }
                    return Self.secret
                }),
            atTerminal: { true },
            capture: { argv, _ in
                ran.argvs.withLock { $0.append(argv) }
                return .exited(0)
            },
            choose: { _ in nil })
        #expect(await command.perform(in: world.context, services: services) == 0)
        #expect(
            asked(world) == [
                SignInWaysRequest(agentId: "claude-code"),
                SignInWaysRequest(agentId: "claude-code", link: "claude-code-mac"),
            ])
        #expect(read.withLock { $0 } == 0)
        #expect(ran.argvs.withLock { $0.isEmpty })
        #expect(sets(world).isEmpty)
        #expect(
            world.stdout.contains(
                "Aviary now uses the sign-in of this Mac. It reads it at each run "
                    + "start and keeps no copy."))
        #expect(!world.stderr.contains("Which way"))
    }

    @Test func aLinkChosenInTheMenuIsSentToo() async throws {
        let world = try linkWorld()
        world.daemon.eventsFake.withLock {
            $0.signInLinkReply = SignInWaysReply(ways: [Self.apiKey, Self.mac(.stored)])
        }
        #expect(try await world.signIn([], menu: .picked(1)) == 0)
        #expect(asked(world).last?.link == "claude-code-mac")
        #expect(sets(world).isEmpty)
    }

    @Test func aLinkThatIsNotUsablePrintsTheNote() async throws {
        let world = try linkWorld()
        world.daemon.eventsFake.withLock {
            $0.signInLinkReply = SignInWaysReply(
                ways: [Self.apiKey, Self.mac(.empty, note: Self.note + "\u{1B}[31m")])
        }
        let status = try await world.signIn(["--way", "claude-code-mac"])
        #expect(status != 0)
        #expect(world.stderr.contains(Self.note))
        #expect(!world.stderr.contains("\u{1B}"))
        #expect(!world.stdout.contains("Aviary now uses"))
        #expect(sets(world).isEmpty)
    }

    @Test func aDaemonErrorOnTheLinkIsCleaned() async throws {
        let world = try linkWorld()
        world.daemon.eventsFake.withLock {
            $0.signInLinkError = AviaryError(
                .internal, message: "Open Claude Code\u{1B}[2J on this Mac\u{07} once.")
        }
        let status = try await world.signIn(["--way", "claude-code-mac"])
        #expect(status != 0)
        #expect(world.stderr.contains("Open Claude Code"))
        #expect(!world.stderr.contains("\u{1B}"))
        #expect(!world.stderr.contains("\u{07}"))
        #expect(!world.stdout.contains("Aviary now uses"))
        #expect(asked(world).last?.link == "claude-code-mac")
        #expect(sets(world).isEmpty)
    }

    // MARK: Capturing the token

    private func noTokenShown(_ world: RunWorld) {
        let shown = Data((world.stdout + world.stderr).utf8)
        #expect(shown.range(of: Self.token) == nil)
        #expect(shown.range(of: Data("SECRET0123456789".utf8)) == nil)
    }

    @Test func aCapturedTokenIsStoredWithoutAPaste() async throws {
        let world = try makeWorld()
        let read = Mutex(0)
        let command = try #require(
            try AviaryCommand.parseAsRoot(["sign-in", "--way", "oauth"]) as? SignInCommand)
        let services = SignInServices(
            credential: CredentialServices(
                launcher: world.launcher(),
                readSecret: { _ throws(SecretInputError) in
                    read.withLock { $0 += 1 }
                    return Self.secret
                }),
            atTerminal: { true },
            capture: { argv, prefix in
                #expect(argv == ["claude", "setup-token"])
                #expect(prefix == "sk-ant-oat")
                return .token(Self.token)
            },
            choose: { _ in nil })
        #expect(await command.perform(in: world.context, services: services) == 0)
        #expect(read.withLock { $0 } == 0)
        let stored = try #require(sets(world).first)
        #expect(sets(world).count == 1)
        #expect(stored.secret == Self.token)
        #expect(stored.request.slot == "anthropic-oauth")
        noTokenShown(world)
    }

    /// Security negative test: a token with a status other than 0 is not stored, and the paste
    /// that follows is the one stored; no token text is printed.
    @Test func aTokenWithAFailingStatusIsNotStored() async throws {
        let world = try makeWorld()
        #expect(
            try await world.signIn(
                ["--way", "oauth"], input: .success(Data()), program: .exitedWithToken(1)) == 64)
        #expect(sets(world).isEmpty)
        #expect(world.stderr.contains("status 1, so its token was not stored"))
        noTokenShown(world)
    }

    /// Security negative test: a cut token, captured or pasted, fails the format check and
    /// stores nothing; the error holds no token text.
    @Test func aCutTokenStoresNothing() async throws {
        let cut = Data(Self.token.prefix(18))
        let pasted = try makeWorld()
        #expect(
            try await pasted.signIn(
                ["--way", "oauth"], input: .success(cut), program: .exited(0)) == 64)
        #expect(sets(pasted).isEmpty)
        #expect(pasted.stderr.contains("not a whole token"))
        #expect(Data((pasted.stdout + pasted.stderr).utf8).range(of: cut) == nil)

        let captured = try makeWorld()
        #expect(
            try await captured.signIn(["--way", "oauth"], program: .token(cut)) == 64)
        #expect(sets(captured).isEmpty)
        #expect(Data((captured.stdout + captured.stderr).utf8).range(of: cut) == nil)

        var spaced = Self.token
        spaced.insert(0x20, at: 30)
        let other = try makeWorld()
        #expect(try await other.signIn(["--way", "oauth"], input: .success(spaced)) == 64)
        #expect(sets(other).isEmpty)
    }

    @Test func theFormatCheck() {
        let prefix = "sk-ant-oat"
        #expect(SignInCommand.isWholeToken(Self.token, prefix: prefix))
        #expect(!SignInCommand.isWholeToken(Self.token, prefix: ""))
        #expect(!SignInCommand.isWholeToken(Data("sk-ant-oat01-short".utf8), prefix: prefix))
        #expect(
            !SignInCommand.isWholeToken(
                Data(("x" + String(repeating: "a", count: 40)).utf8), prefix: prefix))
        #expect(!SignInCommand.isWholeToken(Self.token + Data("\n".utf8), prefix: prefix))
        #expect(!SignInCommand.isWholeToken(Self.token + Data("=".utf8), prefix: prefix))
    }

    @Test func theCapturedOutcomePrintsNoToken() {
        let outcome = HostCaptureOutcome.token(Self.token)
        var dumped = ""
        dump(outcome, to: &dumped)
        for text in ["\(outcome)", String(reflecting: outcome), dumped] {
            #expect(!text.contains("SECRET0123456789"))
        }
    }

    // MARK: A robust paste

    private func pasted(_ text: String) -> Data? {
        let pair = Pair.pipePair()
        defer { close(pair.a) }
        _ = Data(text.utf8).withUnsafeBytes { write(pair.b, $0.baseAddress, $0.count) }
        close(pair.b)
        // A pipe with all its bytes written: more input waits until its end.
        return try? SecretInput.readPasted(from: pair.a, ready: { _ in true })
    }

    @Test func aPasteSkipsLeadingEmptyLinesAndJoinsAWrappedToken() {
        let token = String(decoding: Self.token, as: UTF8.self)
        let head = String(token.prefix(20))
        let tail = String(token.dropFirst(20))
        #expect(pasted("\n" + token + "\n") == Self.token)
        #expect(pasted("\r\n \n\n" + token + "\r\n") == Self.token)
        #expect(pasted(head + "\n" + tail + "\n") == Self.token)
        #expect(pasted("\n" + head + "\r\n" + tail) == Self.token)
        // An empty line or a line with other characters ends the token.
        #expect(pasted(head + "\n\n" + tail + "\n") == Data(head.utf8))
        #expect(pasted(head + "\nnot part of it\n") == Data(head.utf8))
        // A secret with other characters is one line, as before.
        #expect(pasted("a b=c\nmore\n") == Data("a b=c".utf8))
        #expect(pasted("") == Data())
        #expect(pasted("\n\n") == Data())
    }

    /// Security negative test: a token pasted before the prompt turned echo off is kept
    /// (`TCSANOW`, not `TCSAFLUSH`), read whole with its leading line break and its wrap, and the
    /// prompt prints none of it.
    @Test func aTokenPastedBeforeThePromptIsReadWhole() async throws {
        let terminal = Pair.pty()
        defer {
            close(terminal.a)
            close(terminal.b)
        }
        let token = String(decoding: Self.token, as: UTF8.self)
        let typed = "\n" + token.prefix(20) + "\n" + token.dropFirst(20) + "\n"
        _ = typed.withCString { write(terminal.a, $0, strlen($0)) }
        // Read the echo back, so a prompt that flushes does not wait for it to drain.
        _ = fcntl(terminal.a, F_SETFL, fcntl(terminal.a, F_GETFL) | O_NONBLOCK)
        var echoed = [UInt8](repeating: 0, count: 4096)
        while read(terminal.a, &echoed, echoed.count) > 0 {}
        let slave = terminal.b
        let master = terminal.a
        let expire: @Sendable () -> Void = { hangUp(master) }
        try await withLimit(expire) {
            // The prompt blocks in `read`: on a thread of its own, not on one of the pool.
            async let read = onOwnThread {
                Result { try SecretInput.prompt(slot: "demo", from: slave) }
            }
            // Once echo is off, an empty line follows, so a prompt that dropped the paste ends
            // with nothing instead of waiting.
            for _ in 0..<500 {
                var now = termios()
                tcgetattr(slave, &now)
                if now.c_lflag & tcflag_t(ECHO) == 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            _ = "\n".withCString { write(master, $0, strlen($0)) }
            let got = try await read.get()
            #expect(got == Self.token)
        }
    }

    @Test func hostProgramResolutionNeverUsesAShell() throws {
        #expect(
            HostProgram.run(["definitely-not-a-program-xyz"], path: "/usr/bin:/bin") == .notFound)
        #expect(HostProgram.run([], path: nil) == .notFound)
        #expect(HostProgram.run(["true"], path: "/usr/bin:/bin") == .exited(0))
        #expect(HostProgram.run(["false"], path: "/usr/bin:/bin") == .exited(1))
    }

    @Test func aPathOrARelativeFolderIsNeverUsed() throws {
        #expect(HostProgram.resolve("/usr/bin/true", path: "/usr/bin") == nil)
        #expect(HostProgram.resolve("bin/true", path: "/usr") == nil)
        #expect(HostProgram.resolve("./true", path: "/usr/bin") == nil)
        // A relative PATH entry is skipped. This one reaches /usr/bin from any working folder.
        let relative = String(repeating: "../", count: 64) + "usr/bin"
        #expect(HostProgram.resolve("true", path: relative + ":.") == nil)
        #expect(HostProgram.resolve("true", path: relative + ":/usr/bin") == "/usr/bin/true")
    }
}

/// `aviary run --sign-in`.
@Suite(.serialized) struct SignInFlagTests {
    private func parsed(_ words: [String]) throws -> RunCommand {
        try #require(try AviaryCommand.parseAsRoot(["run"] + words) as? RunCommand)
    }

    @Test func aGoodWayReachesTheRequestAndNilWhenNotGiven() throws {
        let world = try RunWorld()
        let run = try parsed(["--sign-in", "api-key"])
        #expect(run.refusal() == nil)
        #expect(
            run.makeRequest(context: world.context, services: world.services()).signIn
                == "api-key")
        #expect(
            try parsed([]).makeRequest(context: world.context, services: world.services())
                .signIn == nil)
    }

    @Test func aBadFormIsRefused() throws {
        for value in ["", "Api", "a b", "a_b", "x\u{1B}y"] {
            let refusal = try #require(try parsed(["--sign-in", value]).refusal(), "\(value)")
            #expect(refusal.hasPrefix("--sign-in must be a way id"))
            #expect(!refusal.contains("\u{1B}"))
        }
    }
}
