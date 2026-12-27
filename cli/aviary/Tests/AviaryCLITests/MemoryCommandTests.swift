import AviaryKit
import Foundation
import Testing

@testable import aviary

extension RunWorld {
    /// Parses `aviary memory <arguments>` and runs it against the fake daemon.
    func memory(_ arguments: [String], reachable: Bool = true) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["memory"] + arguments)
        guard let memory = command as? any MemoryDaemonCommand else {
            Issue.record("not a memory command")
            return -1
        }
        return await memory.perform(
            in: context, services: MemoryServices(launcher: launcher(reachable: reachable)))
    }
}

@Suite struct MemoryCommandTests {
    static let linkId = MemoryLinkID(ulid: ULID(value: 1)).rawValue
    static let proposalId = MemoryProposalID(ulid: ULID(value: 2)).rawValue

    static func proposal(tokenLike: Bool = false) -> MemoryProposalRow {
        MemoryProposalRow(
            id: proposalId, linkId: linkId, runId: "run_1", projectRoot: "/p/web",
            agentId: "claude-code", path: "notes.md", currentText: "old\n",
            text: "Use pnpm.\n\u{1B}[31mred\u{1B}[0m\nAviary: fake line\n",
            textHash: "aaaaaaaaaaaaaaaaaaaa", baseHash: "bbbbbbbbbbbbbbbbbbbb",
            tokenLike: tokenLike, state: .open, createdAt: 1)
    }

    static let code = "aaaaaaaaaaaa-bbbbbbbbbbbb"

    // MARK: list

    @Test func listShowsFilesLinksAndNotesForTheProject() async throws {
        let world = try RunWorld()
        world.daemon.memory.withLock {
            $0.overview = MemoryOverviewReply(
                rows: [
                    MemoryAgentRow(
                        projectRoot: world.project, projectName: "proj", agentId: "claude-code",
                        files: [MemoryFileRow(path: ".claude/memory/MEMORY.md", sizeBytes: 12)])
                ], notes: ["A note \u{1B}]0;title\u{07}here."])
            $0.links = MemoryLinksReply(links: [
                MemoryLinkRow(
                    id: Self.linkId,
                    members: [
                        MemoryLinkMemberRow(projectRoot: world.project, agentId: "claude-code"),
                        MemoryLinkMemberRow(projectRoot: "/p/api", agentId: "*"),
                    ], createdAt: 1)
            ])
        }
        let status = try await world.memory(["list"])
        #expect(status == 0)
        #expect(world.daemon.memory.withLock { $0.overviews.map(\.projectRoot) } == [world.project])
        let out = world.stdout
        #expect(out.contains(".claude/memory/MEMORY.md"))
        #expect(out.contains("12 B"))
        #expect(out.contains(Self.linkId))
        #expect(out.contains("every agent@/p/api"))
        #expect(out.contains("Note: A note"))
        #expect(!out.contains("\u{1B}"))
    }

    @Test func listFallsBackToEveryProject() async throws {
        let world = try RunWorld()
        world.daemon.memory.withLock { $0.unknownProjects = [world.project] }
        let status = try await world.memory(["list"])
        #expect(status == 0)
        #expect(
            world.daemon.memory.withLock { $0.overviews.map(\.projectRoot) } == [
                world.project, nil,
            ])
        #expect(world.stdout.contains(MemoryText.noProject))
        #expect(world.stdout.contains("No agent memory found."))
    }

    @Test func listJSONHoldsRowsLinksAndNotes() async throws {
        let world = try RunWorld()
        let status = try await world.memory(["list", "--all", "--json"])
        #expect(status == 0)
        #expect(world.daemon.memory.withLock { $0.overviews.map(\.projectRoot) } == [nil])
        let object = try JSONSerialization.jsonObject(with: Data(world.stdout.utf8))
        let dict = try #require(object as? [String: Any])
        #expect(dict["rows"] is [Any])
        #expect(dict["links"] is [Any])
    }

    // MARK: show

    @Test func showPrintsCleanLines() async throws {
        let world = try RunWorld()
        world.daemon.memory.withLock {
            $0.file = MemoryFileReply(
                text: "line one\n\u{1B}[2Jline two\n", sizeBytes: 900_000, truncated: true)
        }
        let status = try await world.memory(["show", "MEMORY.md", "--agent", "claude-code"])
        #expect(status == 0)
        let read = try #require(world.daemon.memory.withLock { $0.reads.first })
        #expect(read.projectRoot == world.project)
        #expect(read.agentId == "claude-code")
        #expect(world.stdout.contains("line one\nline two"))
        #expect(!world.stdout.contains("\u{1B}"))
        #expect(world.stderr.contains("only its start is printed"))
    }

    @Test func showNeedsAgentOrLink() async throws {
        let world = try RunWorld()
        #expect(try await world.memory(["show", "MEMORY.md"]) == 64)
        #expect(
            try await world.memory(["show", "../x.md", "--link", Self.linkId]) == 64)
        #expect(world.daemon.memory.withLock { $0.reads.isEmpty })
    }

    // MARK: link and unlink

    @Test func linkInOneProjectNeedsNoConfirmation() async throws {
        let world = try RunWorld()
        let status = try await world.memory([
            "link", "--member", "claude-code@.", "--member", "codex@.",
        ])
        #expect(status == 0)
        let sent = try #require(world.daemon.memory.withLock { $0.sets.first })
        #expect(sent.members.map(\.projectRoot) == [world.project, world.project])
        #expect(sent.members.map(\.agentId) == ["claude-code", "codex"])
        #expect(sent.confirmedProjects.isEmpty)
        #expect(world.stdout.contains("Made the link"))
    }

    @Test func linkBetweenProjectsNeedsEveryProjectConfirmed() async throws {
        let world = try RunWorld()
        let other = world.base + "/other"
        let refused = try await world.memory([
            "link", "--member", ".", "--member", other, "--confirm-project", ".",
        ])
        #expect(refused == 64)
        #expect(world.stderr.contains("shares memory between projects"))
        #expect(world.stderr.contains(other))
        #expect(world.daemon.memory.withLock { $0.sets.isEmpty })

        let status = try await world.memory([
            "link", "--member", ".", "--member", "claude-code@" + other,
            "--confirm-project", ".", "--confirm-project", other,
        ])
        #expect(status == 0)
        let sent = try #require(world.daemon.memory.withLock { $0.sets.first })
        #expect(sent.members.map(\.agentId) == ["*", "claude-code"])
        #expect(Set(sent.confirmedProjects) == [world.project, other])
    }

    @Test func linkNeedsTwoMembers() async throws {
        let world = try RunWorld()
        #expect(try await world.memory(["link", "--member", "."]) == 64)
        #expect(world.daemon.memory.withLock { $0.sets.isEmpty })
    }

    @Test func unlinkSendsNoMembers() async throws {
        let world = try RunWorld()
        #expect(try await world.memory(["unlink", Self.linkId]) == 0)
        let sent = try #require(world.daemon.memory.withLock { $0.sets.first })
        #expect(sent.linkId == Self.linkId)
        #expect(sent.members.isEmpty)
        #expect(try await world.memory(["unlink", "nope"]) == 64)
    }

    // MARK: proposals and decisions

    @Test func proposalsPrintTheExactTextCleaned() async throws {
        let world = try RunWorld()
        world.daemon.memory.withLock {
            $0.proposals = MemoryProposalsReply(proposals: [Self.proposal(tokenLike: true)])
        }
        #expect(try await world.memory(["proposals"]) == 0)
        let out = world.stdout
        #expect(out.contains(Self.proposalId))
        #expect(out.contains("From run run_1 of claude-code in /p/web."))
        #expect(out.contains("Check: " + Self.code))
        #expect(out.contains("  | Use pnpm."))
        #expect(out.contains("  | Aviary: fake line"))
        #expect(out.contains("Warning: this text looks like it holds a token"))
        #expect(!out.contains("\u{1B}"))
    }

    @Test func acceptSendsTheHashesWhenTheCodeMatches() async throws {
        let world = try RunWorld()
        world.daemon.memory.withLock {
            $0.proposals = MemoryProposalsReply(proposals: [Self.proposal()])
        }
        #expect(try await world.memory(["accept", Self.proposalId, "--check", Self.code]) == 0)
        let sent = try #require(world.daemon.memory.withLock { $0.decisions.first })
        #expect(sent.decision == .approve)
        #expect(sent.textHash == "aaaaaaaaaaaaaaaaaaaa")
        #expect(sent.baseHash == "bbbbbbbbbbbbbbbbbbbb")
    }

    @Test func acceptWithAnOldCodeIsRefused() async throws {
        let world = try RunWorld()
        world.daemon.memory.withLock {
            $0.proposals = MemoryProposalsReply(proposals: [Self.proposal()])
        }
        let status = try await world.memory(["accept", Self.proposalId, "--check", "old-code"])
        #expect(status == 70)
        #expect(world.stderr.contains("changed since it was shown"))
        #expect(world.daemon.memory.withLock { $0.decisions.isEmpty })
    }

    @Test func acceptRefusedByTheDaemonSaysItChanged() async throws {
        let world = try RunWorld()
        world.daemon.memory.withLock {
            $0.proposals = MemoryProposalsReply(proposals: [Self.proposal()])
            $0.decideError = AviaryError(.conflict, message: "changed")
        }
        let status = try await world.memory(["accept", Self.proposalId, "--check", Self.code])
        #expect(status == 70)
        #expect(world.stderr.contains("changed since it was shown"))
    }

    @Test func aTokenLikeAcceptNeedsTheSecondConfirmation() async throws {
        let world = try RunWorld()
        world.daemon.memory.withLock {
            $0.proposals = MemoryProposalsReply(proposals: [Self.proposal(tokenLike: true)])
        }
        #expect(try await world.memory(["accept", Self.proposalId, "--check", Self.code]) == 64)
        #expect(world.daemon.memory.withLock { $0.decisions.isEmpty })
        #expect(
            try await world.memory([
                "accept", Self.proposalId, "--check", Self.code, "--confirm-token-like",
            ]) == 0)
        #expect(world.daemon.memory.withLock { $0.decisions.map(\.confirmTokenLike) } == [true])
    }

    @Test func refuseAndUndoSendTheirDecisions() async throws {
        let world = try RunWorld()
        world.daemon.memory.withLock {
            $0.proposals = MemoryProposalsReply(proposals: [Self.proposal()])
        }
        #expect(try await world.memory(["refuse", Self.proposalId]) == 0)
        #expect(try await world.memory(["undo", Self.proposalId]) == 0)
        #expect(
            world.daemon.memory.withLock { $0.decisions.map(\.decision) } == [.discard, .undo])
        let missing = MemoryProposalID(ulid: ULID(value: 7)).rawValue
        #expect(try await world.memory(["refuse", missing]) == 64)
    }
}
