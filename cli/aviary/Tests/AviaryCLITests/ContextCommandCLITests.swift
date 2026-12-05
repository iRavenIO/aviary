import AviaryKit
import Foundation
import Testing

@testable import aviary

/// `aviary context <run> compact` and `clear` (amendment C47).
@Suite(.serialized) struct ContextTypeCommandTests {
    private func perform(_ words: [String], world: RunWorld) async throws -> Int32 {
        let command = try #require(
            try AviaryCommand.parseAsRoot(["context"] + words) as? ContextUseCommand)
        return await command.perform(in: world.context, services: world.services())
    }

    @Test func compactAndClearSendTheirRequest() async throws {
        for command in AviaryKit.ContextCommand.allCases {
            let world = try RunWorld()
            #expect(try await perform(["r1", command.rawValue], world: world) == ExitStatus.valid)
            let asked = world.daemon.eventsFake.withLock { $0.typeAsked }
            #expect(asked == [TypeContextCommandRequest(runId: "r1", command: command)])
            #expect(
                world.stdout.contains("The daemon typed the agent's \(command.rawValue) command"))
            #expect(world.stderr.isEmpty)
        }
    }

    @Test func notTypedPrintsTheReasonAndFails() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock {
            $0.typeReply = TypeContextCommandReply(typed: false, reason: "A turn is open.")
        }
        #expect(try await perform(["r1", "compact"], world: world) == ExitStatus.failure)
        #expect(world.stderr.contains("did not type the compact command"))
        #expect(world.stderr.contains("A turn is open."))
        #expect(world.stdout.isEmpty)
    }

    @Test func aReasonWithControlCharactersIsMadeSafe() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock {
            $0.typeReply = TypeContextCommandReply(
                typed: false, reason: "bad\u{1B}[31m red\u{07}\nnext")
        }
        #expect(try await perform(["r1", "clear"], world: world) == ExitStatus.failure)
        #expect(!world.stderr.contains("\u{1B}"))
        #expect(!world.stderr.contains("\u{07}"))
        #expect(world.stderr.contains("bad"))
    }

    @Test func jsonHoldsTypedAndReason() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock {
            $0.typeReply = TypeContextCommandReply(typed: false, reason: "Not running.")
        }
        #expect(try await perform(["r1", "clear", "--json"], world: world) == ExitStatus.failure)
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(world.stdout.utf8)) as? [String: Any])
        #expect(object["typed"] as? Bool == false)
        #expect(object["reason"] as? String == "Not running.")

        let done = try RunWorld()
        #expect(try await perform(["r1", "compact", "--json"], world: done) == ExitStatus.valid)
        let typed = try #require(
            try JSONSerialization.jsonObject(with: Data(done.stdout.utf8)) as? [String: Any])
        #expect(typed["typed"] as? Bool == true)
        #expect(typed["reason"] is NSNull)
    }

    @Test func aDaemonErrorIsShown() async throws {
        let world = try RunWorld()
        world.daemon.eventsFake.withLock {
            $0.typeError = AviaryError(.notFound, message: "No such run.")
        }
        #expect(try await perform(["nope", "compact"], world: world) == ExitStatus.usage)
        #expect(world.stderr.contains("No such run."))
    }

    @Test func theOutputFileIsOnlyForExport() async throws {
        let world = try RunWorld()
        #expect(try await perform(["r1", "compact", "-o", "x"], world: world) == ExitStatus.usage)
        #expect(world.daemon.eventsFake.withLock { $0.typeAsked.isEmpty })
    }
}

/// `aviary run --mcp-allow` (amendment C46).
@Suite(.serialized) struct McpAllowFlagTests {
    private func parsed(_ words: [String]) throws -> RunCommand {
        try #require(try AviaryCommand.parseAsRoot(["run"] + words) as? RunCommand)
    }

    @Test func goodNamesReachTheRequest() throws {
        let world = try RunWorld()
        let run = try parsed(["--mcp-allow", "github", "--mcp-allow", "my_db-2"])
        #expect(run.refusal() == nil)
        #expect(
            run.makeRequest(context: world.context, services: world.services()).mcpAllow
                == ["github", "my_db-2"])
        let longest = String(repeating: "a", count: ProjectSettingLimits.maxMcpNameBytes)
        #expect(try parsed(["--mcp-allow", longest]).refusal() == nil)
        let plain = try parsed([])
        #expect(
            plain.makeRequest(context: world.context, services: world.services()).mcpAllow == nil)
    }

    @Test func noneAloneSendsAnEmptyList() throws {
        let world = try RunWorld()
        let run = try parsed(["--mcp-allow", "none"])
        #expect(run.refusal() == nil)
        #expect(
            run.makeRequest(context: world.context, services: world.services()).mcpAllow == [])
        let mixed = try parsed(["--mcp-allow", "none", "--mcp-allow", "github"])
        #expect(mixed.refusal() == "--mcp-allow none must be given alone")
    }

    @Test func aBadNameIsRefusedByName() throws {
        let tooLong = String(repeating: "a", count: ProjectSettingLimits.maxMcpNameBytes + 1)
        for value in ["", "git hub", "a.b", "ü", "x\u{1B}y", tooLong] {
            let run = try parsed(["--mcp-allow", value])
            let refusal = try #require(run.refusal(), "\(value)")
            #expect(refusal.hasPrefix("--mcp-allow must be an MCP server name"))
            #expect(!refusal.contains("\u{1B}"))
        }
        let refusal = try #require(try parsed(["--mcp-allow", "a.b"]).refusal())
        #expect(refusal.hasSuffix("not \"a.b\""))
    }

    @Test func tooManyNamesAreRefused() throws {
        let count = ProjectSettingLimits.maxMcpServers + 1
        let words = (0..<count).flatMap { ["--mcp-allow", "s\($0)"] }
        let refusal = try #require(try parsed(words).refusal())
        #expect(refusal == "--mcp-allow can be given at most 32 times, not \(count)")
        let most = (0..<(count - 1)).flatMap { ["--mcp-allow", "s\($0)"] }
        #expect(try parsed(most).refusal() == nil)
    }

    @Test func aRefusedNameNeverReachesTheDaemon() async throws {
        let world = try RunWorld()
        let status = try await world.run(["run", "--mcp-allow", "a.b", "--"])
        #expect(status == ExitStatus.usage)
        #expect(world.stderr.contains("--mcp-allow must be"))
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func theHelpNamesTheFlagAndNone() throws {
        let help = RunCommand.helpMessage()
        #expect(help.contains("--mcp-allow <name>"))
        #expect(help.contains("none alone loads no MCP"))
    }
}

/// The `passedActMark` row (amendment C47).
@Suite struct ActMarkRowTests {
    private let row = ContextSuggestion(id: .passedActMark, signals: [AdviceSignal(.actAt, 90)])

    @Test func appliedSaysAviaryActed() {
        let words = ContextAdviceView.words(row, run: "r1", result: .applied)
        #expect(words.title == "Aviary acted at the act mark (90%).")
    }

    @Test func fellBackSaysAviaryDidNotAct() {
        let words = ContextAdviceView.words(row, run: "r1", result: .fellBack)
        #expect(
            words.title
                == "Aviary did not act at the act mark (90%): somebody typed, or the turn was open."
        )
    }

    @Test func withoutAResultTheRowIsNeutral() {
        #expect(
            ContextAdviceView.words(row, run: "r1").title == "The context passed the act mark.")
    }
}
