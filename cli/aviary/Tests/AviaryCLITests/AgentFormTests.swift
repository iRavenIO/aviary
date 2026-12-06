import AviaryTestSupport
import Foundation
import Testing

@testable import aviary

// `aviary <agent> run ...` (wave 4, D4). Every definitions folder is in a temporary root.

@Suite(.serialized) struct AgentFormTests {
    /// A definitions folder with the given ids, each a full definition (a copy of the shipped
    /// one with its id changed), and extra raw files.
    func folder(_ ids: [String], extra: [String: String] = [:]) throws -> String {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-agents-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        for id in ids {
            try definition(id).write(
                toFile: root + "/\(id).json", atomically: true, encoding: .utf8)
        }
        for (name, text) in extra {
            try text.write(toFile: root + "/\(name)", atomically: true, encoding: .utf8)
        }
        return root
    }

    func definition(_ id: String) -> String {
        """
        {
          "id": "\(id)", "name": "Agent \(id)", "command": "\(id)",
          "install": { "script": "/usr/local/libexec/install-\(id)", "version": "1.0.0", "verify": "\(id) --version" },
          "launch": { "argv": ["\(id)"] },
          "guests": ["linux"], "rules": [], "persist": []
        }
        """
    }

    @Test func theNewFormReachesTheSameRequestAsTheOldOne() async throws {
        let old = try RunWorld()
        let new = try RunWorld()
        let options = ["--profile", "work", "--net", "open", "--allow", "a.com", "--", "-p", "x"]
        _ = try await old.run(["run", "--agent", "claude-code"] + options)
        _ = try await new.run(["claude-code", "run"] + options)
        let first = try #require(old.daemon.state.withLock { $0.requests.first })
        let second = try #require(new.daemon.state.withLock { $0.requests.first })
        // The project and the folders differ per world; the rest is the same.
        var normal = second
        normal.projectRoot = first.projectRoot
        normal.workingFolder = first.workingFolder
        #expect(normal == first)
        #expect(second.agentId == "claude-code" && second.arguments == ["-p", "x"])
        // The default agent: `aviary run` still works.
        let plain = try RunWorld()
        _ = try await plain.run(["run"])
        #expect(plain.daemon.state.withLock { $0.requests.first }?.agentId == "claude-code")
    }

    @Test func codexRunReachesTheDaemonForCodex() async throws {
        // No definitions folder: the bundled ids apply, Claude Code and Codex.
        #expect(AgentCatalog.load(folder: nil).ids == ["claude-code", "codex"])
        #expect(
            AgentForm.rewrite(["codex", "run", "-i"], catalog: AgentCatalog.load(folder: nil))
                == .rewritten(["run", "--agent", "codex", "-i"]))
        let world = try RunWorld()
        _ = try await world.run(["codex", "run", "--no-banner", "--", "go"])
        let request = try #require(world.daemon.state.withLock { $0.requests.first })
        #expect(request.agentId == "codex" && request.arguments == ["go"])
        let old = try RunWorld()
        _ = try await old.run(["run", "--agent", "codex"])
        #expect(old.daemon.state.withLock { $0.requests.first }?.agentId == "codex")
        // The definitions the app bundles give the same two agents.
        let shipped = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("apps/Aviary/Resources/agents").path
        #expect(AgentCatalog.load(folder: shipped).ids == ["claude-code", "codex"])
    }

    @Test func aSecondAgentInTheFolderIsAcceptedWithoutCodeChange() async throws {
        let root = try folder(["claude-code", "second-agent"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let catalog = AgentCatalog.load(folder: root)
        #expect(catalog.ids == ["claude-code", "second-agent"])
        let world = try RunWorld()
        world.agentsFolder = root
        _ = try await world.run(["second-agent", "run", "--no-banner", "--", "go"])
        let request = try #require(world.daemon.state.withLock { $0.requests.first })
        #expect(request.agentId == "second-agent" && request.arguments == ["go"])
        // The old form takes the same agent, and one the folder does not know is refused.
        let again = try RunWorld()
        again.agentsFolder = root
        _ = try await again.run(["run", "--agent", "second-agent"])
        #expect(again.daemon.state.withLock { $0.requests.first }?.agentId == "second-agent")
        let refused = try RunWorld()
        refused.agentsFolder = root
        #expect(try await refused.run(["run", "--agent", "codex"]) == 64)
        #expect(refused.stderr.contains("second-agent"))
        #expect(refused.daemon.state.withLock { $0.requests.isEmpty })
    }

    /// Security negative tests: an unknown first word, a missing or unknown command, a second
    /// `--agent`, and a hostile word are refused; nothing reaches the daemon.
    @Test func unknownWordsAreRefusedWithTheKnownAgentsAndNothingIsSent() async throws {
        let cases: [([String], String)] = [
            (["droid", "run"], "Agents: claude-code, codex"),
            (["claude-code"], "needs a command"),
            (["claude-code", "frobnicate"], "no command"),
            (["claude-code", "run", "--agent", "other"], "already named"),
            (["claude-code", "run", "--agent=other"], "already named"),
            (["\u{1B}]52;c;AAAA\u{07}", "run"], "unknown command or agent"),
        ]
        for (arguments, expected) in cases {
            let world = try RunWorld()
            let status = try await world.run(arguments)
            #expect(status == 64, "\(arguments)")
            #expect(world.stderr.contains(expected), "\(arguments)")
            #expect(!world.stderr.contains("\u{1B}"))
            #expect(world.daemon.state.withLock { $0.requests.isEmpty })
        }
        // After `--` the words belong to the agent: `--agent` there is not a second agent.
        let world = try RunWorld()
        _ = try await world.run(["claude-code", "run", "--", "--agent", "x"])
        #expect(world.daemon.state.withLock { $0.requests.first }?.arguments == ["--agent", "x"])
    }

    /// Security negative test: an agent file named like a command never takes the command's place.
    @Test func anAgentNameCannotShadowABuiltInCommand() throws {
        let reserved = [
            "run", "config", "credential", "image", "ps", "stop", "attach", "review", "shims",
            "help",
        ]
        let root = try folder(["claude-code"] + reserved)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let catalog = AgentCatalog.load(folder: root)
        #expect(catalog.ids == ["claude-code"])
        for word in reserved {
            #expect(AgentCatalog.reserved.contains(word), Comment(rawValue: word))
            #expect(AgentForm.rewrite([word, "--help"], catalog: catalog) == .unchanged)
        }
        #expect(AgentForm.rewrite(["--version"], catalog: catalog) == .unchanged)
        #expect(AgentForm.rewrite([], catalog: catalog) == .unchanged)
    }

    @Test func badDefinitionsAreIgnoredAndAnEmptyFolderFallsBack() throws {
        let root = try folder(
            ["good"],
            extra: [
                "broken.json": "{ not json", "Upper.json": definition("Upper"),
                "other.json": definition("mismatch"), "notes.txt": "x",
            ])
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(AgentCatalog.load(folder: root).ids == ["good"])
        #expect(AgentCatalog.load(folder: nil).ids == ["claude-code", "codex"])
        #expect(
            AgentCatalog.load(folder: "/nonexistent-aviary-folder").ids == ["claude-code", "codex"])
    }

    @Test func theHelpShowsTheAgentFormFirst() async throws {
        let sandbox = try CLISandbox()
        let result = await sandbox.run(["--help"])
        #expect(result.status == 0)
        #expect(result.output.contains("aviary <agent> run"))
        let form = try #require(result.output.range(of: "aviary <agent> run"))
        let old = try #require(result.output.range(of: "aviary run [--agent"))
        #expect(form.lowerBound < old.lowerBound)
    }

    @Test func throughTheRealEntryPointAnUnknownAgentIsRefused() async throws {
        let sandbox = try CLISandbox()
        let result = await sandbox.run(["nonesuch", "run"])
        #expect(result.status == 64)
        #expect(result.error.contains("claude-code"))
    }
}
