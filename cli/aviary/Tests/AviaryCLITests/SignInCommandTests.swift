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
        program: HostProgramOutcome = .exited(0), ran: Ran = Ran(),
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
            runProgram: { argv in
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

    static let apiKey = SignInWay(
        credential: "anthropic", id: "api-key", title: "API key",
        hint: "Make a key in the console.",
        setup: .paste, slot: "anthropic-api-key", header: "x-api-key", format: "{secret}",
        hosts: ["api.anthropic.com"], state: .storedInOldSlot)
    static let oauth = SignInWay(
        credential: "anthropic", id: "oauth", title: "Subscription",
        setup: .hostCommand(argv: ["claude", "setup-token", "--x"], tokenPrefix: "sk-ant-oat"),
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
                [], input: .success(Self.secret), answers: ["oauth"], ran: ran) == 0)
        #expect(ran.argvs.withLock { $0 } == [["claude", "setup-token", "--x"]])
        let stored = try #require(sets(world).first)
        #expect(stored.secret == Self.secret)
        #expect(stored.request.slot == "anthropic-oauth")
        #expect(stored.request.header == "authorization")
        #expect(stored.request.format == "Bearer {secret}")
        #expect(stored.request.hosts == ["api.anthropic.com", "claude.ai"])
        noSecretShown(world)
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
                ["--way", "oauth"], input: .success(Self.secret), atTerminal: false, ran: ran)
                == 0)
        #expect(ran.argvs.withLock { $0.isEmpty })
        #expect(!world.stdout.contains("Running:"))
        let stored = try #require(sets(world).first)
        #expect(stored.secret == Self.secret)
        #expect(stored.request.slot == "anthropic-oauth")
    }

    @Test func aMissingProgramStillReachesThePrompt() async throws {
        let world = try makeWorld()
        #expect(
            try await world.signIn(
                ["--way", "oauth"], input: .success(Self.secret), program: .notFound) == 0)
        #expect(world.stderr.contains("was not found on PATH"))
        #expect(sets(world).count == 1)
    }

    @Test func aFailingProgramStillReachesThePrompt() async throws {
        let world = try makeWorld()
        #expect(
            try await world.signIn(
                ["--way", "oauth"], input: .success(Self.secret), program: .exited(3)) == 0)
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

    // MARK: The link to this Mac's sign-in (premium plan A4b)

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
            runProgram: { argv in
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
                "Aviary now uses the Claude Code sign-in of this Mac. It reads it at each run "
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

/// `aviary run --sign-in` (ruling N6).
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
