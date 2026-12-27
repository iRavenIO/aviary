import AviaryKit
import Foundation
import GRDB
import Testing

@testable import AviaryStorage

/// Migration 10 and the memory link queries.
@Suite struct MemoryLinkQueriesTests {
    private static let generator = ULIDGenerator()

    private func project(_ id: String, path: String) -> Project {
        Project(id: id, path: path, name: id, configValid: true, createdAt: 5)
    }

    private func run(project: String, agent: String = "claude-code") -> Run {
        Run(
            id: RunID(generator: Self.generator), projectId: project, agentId: agent,
            state: .completed, cwd: "/work/p", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
    }

    private func proposal(link: MemoryLinkID, run: Run, path: String = "notes.md")
        -> MemoryProposalRecord
    {
        MemoryProposalRecord(
            id: MemoryProposalID(generator: Self.generator), linkId: link, runId: run.id,
            projectId: run.projectId, agentId: run.agentId, path: path, baseHash: "",
            text: "remember x", textHash: "h", tokenLike: false, createdAt: 9)
    }

    private func withDatabase(_ body: (AviaryDatabase) async throws -> Void) async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: try DataFolder.open(home: home))
        try await database.write { db in
            try db.insertProject(project("p-a", path: "/work/a"))
            try db.insertProject(project("p-b", path: "/work/b"))
            try db.insertProject(project("p-c", path: "/work/c"))
        }
        try await body(database)
        try await database.close()
    }

    private func code(of error: any Error) -> AviaryError.Code? { (error as? AviaryError)?.code }

    @Test func migrationTenIsTenth() {
        #expect(Migration0010.version == 10)
        #expect(Migrations.all[9].version == 10)
    }

    /// From schema 9 every row is kept and the new tables appear.
    @Test func migrationFromNineKeepsRows() async throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        let first = try AviaryDatabase(folder: folder, migrations: Array(Migrations.all.prefix(9)))
        let stored = run(project: "p-a")
        try await first.write { db in
            try db.insertProject(project("p-a", path: "/work/a"))
            try db.insertRunOfOldSchema(stored)
        }
        await #expect(throws: (any Error).self) {
            try await first.read { db in try db.memoryLinks() }
        }
        try await first.close()

        let second = try AviaryDatabase(folder: folder)
        #expect(second.migration.fromVersion == 9)
        #expect(second.migration.toVersion == SchemaVersion.current)
        let (projects, runs, links) = try await second.read { db in
            (try db.project(id: "p-a"), try db.run(id: stored.id), try db.memoryLinks())
        }
        #expect(projects?.path == "/work/a")
        #expect(runs?.id == stored.id)
        #expect(links.isEmpty)
        try await second.close()
    }

    @Test func linkOfTwoAndOfThreePairsRoundTrip() async throws {
        try await withDatabase { database in
            let two = MemoryLinkID(generator: Self.generator)
            let three = MemoryLinkID(generator: Self.generator)
            try await database.write { db in
                try db.setMemoryLink(
                    id: two,
                    members: [
                        .init(projectId: "p-a", agentId: "claude-code"),
                        .init(projectId: "p-b", agentId: "claude-code"),
                    ], createdAt: 1)
                try db.setMemoryLink(
                    id: three,
                    members: [
                        .init(projectId: "p-a", agentId: "codex"),
                        .init(projectId: "p-b", agentId: "*"),
                        .init(projectId: "p-c", agentId: "claude-code"),
                    ], createdAt: 2)
            }
            let links = try await database.read { db in try db.memoryLinks() }
            #expect(links.map(\.id) == [two, three])
            #expect(links[0].members.count == 2)
            #expect(links[1].members.count == 3)
            #expect(links[1].crossesProjects)
            // `*` covers an agent that never ran in the project.
            let forB = try await database.read { db in
                try db.memoryLinks(projectId: "p-b", agentId: "gemini")
            }
            #expect(forB.map(\.id) == [three])
            // Replacing the members keeps the link's time.
            try await database.write { db in
                try db.setMemoryLink(
                    id: two,
                    members: [
                        .init(projectId: "p-a", agentId: "claude-code"),
                        .init(projectId: "p-c", agentId: "claude-code"),
                    ], createdAt: 50)
            }
            let changed = try await database.read { db in try db.memoryLink(id: two) }
            #expect(changed?.createdAt == 1)
            #expect(changed?.members.map(\.projectId) == ["p-a", "p-c"])
        }
    }

    /// Security negative: a link to an unknown project, a single pair, a pair twice and a bad
    /// agent id are refused.
    @Test func badLinksAreRefused() async throws {
        try await withDatabase { database in
            let id = MemoryLinkID(generator: Self.generator)
            let cases: [([MemoryLinkMember], AviaryError.Code)] = [
                (
                    [
                        .init(projectId: "p-a", agentId: "claude-code"),
                        .init(projectId: "p-zz", agentId: "claude-code"),
                    ], .notFound
                ),
                ([.init(projectId: "p-a", agentId: "claude-code")], .configInvalid),
                (
                    [
                        .init(projectId: "p-a", agentId: "codex"),
                        .init(projectId: "p-a", agentId: "codex"),
                    ], .configInvalid
                ),
                (
                    [
                        .init(projectId: "p-a", agentId: "../x"),
                        .init(projectId: "p-b", agentId: "codex"),
                    ], .configInvalid
                ),
            ]
            for (members, expected) in cases {
                do {
                    try await database.write { db in
                        try db.setMemoryLink(id: id, members: members, createdAt: 1)
                    }
                    Issue.record("a bad link was stored")
                } catch {
                    #expect(code(of: error) == expected)
                }
            }
            let stored = try await database.read { db in try db.memoryLinks() }
            #expect(stored.isEmpty)
        }
    }

    /// Security negative: a run cannot offer a proposal to a link it is not a member of, nor
    /// name a file outside the notebook.
    @Test func proposalOfAnOutsideRunIsRefused() async throws {
        try await withDatabase { database in
            let link = MemoryLinkID(generator: Self.generator)
            let inside = run(project: "p-a")
            let outside = run(project: "p-c")
            try await database.write { db in
                try db.insertRunOfOldSchema(inside)
                try db.insertRunOfOldSchema(outside)
                try db.setMemoryLink(
                    id: link,
                    members: [
                        .init(projectId: "p-a", agentId: "claude-code"),
                        .init(projectId: "p-b", agentId: "claude-code"),
                    ], createdAt: 1)
                try db.insertMemoryProposal(proposal(link: link, run: inside))
            }
            do {
                try await database.write { db in
                    try db.insertMemoryProposal(proposal(link: link, run: outside))
                }
                Issue.record("an outside run made a proposal")
            } catch { #expect(code(of: error) == .shareRefused) }
            // A proposal that lies about its project is refused too.
            var lie = proposal(link: link, run: outside)
            lie.projectId = "p-a"
            let lying = lie
            await #expect(throws: (any Error).self) {
                try await database.write { db in try db.insertMemoryProposal(lying) }
            }
            for bad in ["../x.md", "a/b.md", ".hidden.md", "x.txt", "/etc/x.md"] {
                await #expect(throws: (any Error).self) {
                    try await database.write { db in
                        try db.insertMemoryProposal(proposal(link: link, run: inside, path: bad))
                    }
                }
            }
            let open = try await database.read { db in try db.memoryProposals(state: .open) }
            #expect(open.count == 1)
        }
    }

    @Test func proposalStateMovesOnlyFromTheShownState() async throws {
        try await withDatabase { database in
            let link = MemoryLinkID(generator: Self.generator)
            let stored = run(project: "p-a")
            let made = proposal(link: link, run: stored)
            try await database.write { db in
                try db.insertRunOfOldSchema(stored)
                try db.setMemoryLink(
                    id: link,
                    members: [
                        .init(projectId: "p-a", agentId: "*"),
                        .init(projectId: "p-b", agentId: "*"),
                    ], createdAt: 1)
                try db.insertMemoryProposal(made)
                try db.setMemoryProposalState(
                    id: made.id, from: .open, to: .approved, previousText: "old", decidedAt: 3)
            }
            let read = try await database.read { db in try db.memoryProposal(id: made.id) }
            #expect(read?.state == .approved)
            #expect(read?.previousText == "old")
            #expect(read?.text == "remember x")
            do {
                try await database.write { db in
                    try db.setMemoryProposalState(
                        id: made.id, from: .open, to: .discarded, previousText: nil, decidedAt: 4)
                }
                Issue.record("a decided proposal was decided again")
            } catch { #expect(code(of: error) == .invalidState) }
        }
    }

    /// Security negative: when a member leaves a link, its open proposals are discarded and an
    /// approval of one is refused; a member that stays keeps its proposals open.
    @Test func aRemovedMembersProposalsAreDiscarded() async throws {
        try await withDatabase { database in
            let link = MemoryLinkID(generator: Self.generator)
            let gone = run(project: "p-c")
            let kept = run(project: "p-a")
            let goneProposal = proposal(link: link, run: gone)
            let keptProposal = proposal(link: link, run: kept)
            try await database.write { db in
                try db.insertRunOfOldSchema(gone)
                try db.insertRunOfOldSchema(kept)
                try db.setMemoryLink(
                    id: link,
                    members: [
                        .init(projectId: "p-a", agentId: "*"),
                        .init(projectId: "p-b", agentId: "*"),
                        .init(projectId: "p-c", agentId: "claude-code"),
                    ], createdAt: 1)
                try db.insertMemoryProposal(goneProposal)
                try db.insertMemoryProposal(keptProposal)
                try db.setMemoryLink(
                    id: link,
                    members: [
                        .init(projectId: "p-a", agentId: "claude-code"),
                        .init(projectId: "p-b", agentId: "*"),
                    ], createdAt: 7)
            }
            let read = try await database.read { db in
                (
                    try db.memoryProposal(id: goneProposal.id),
                    try db.memoryProposal(id: keptProposal.id)
                )
            }
            #expect(read.0?.state == .discarded)
            #expect(read.1?.state == .open)
            do {
                try await database.write { db in
                    try db.setMemoryProposalState(
                        id: goneProposal.id, from: .open, to: .approved, previousText: nil,
                        decidedAt: 8)
                }
                Issue.record("a removed member's proposal was approved")
            } catch { #expect(code(of: error) == .invalidState) }
        }
    }

    /// Deletes follow the owner row: a run's proposals go with the run, a link's proposals go
    /// with its last member.
    @Test func deletesFollowTheOwner() async throws {
        try await withDatabase { database in
            let link = MemoryLinkID(generator: Self.generator)
            let first = run(project: "p-a")
            let second = run(project: "p-b")
            try await database.write { db in
                try db.insertRunOfOldSchema(first)
                try db.insertRunOfOldSchema(second)
                try db.setMemoryLink(
                    id: link,
                    members: [
                        .init(projectId: "p-a", agentId: "claude-code"),
                        .init(projectId: "p-b", agentId: "claude-code"),
                    ], createdAt: 1)
                try db.insertMemoryProposal(proposal(link: link, run: first))
                try db.insertMemoryProposal(proposal(link: link, run: second))
                try db.execute(sql: "DELETE FROM runs WHERE id = ?", arguments: [first.id.rawValue])
            }
            let afterRunDelete = try await database.read { db in try db.memoryProposals() }
            #expect(afterRunDelete.count == 1)
            try await database.write { db in try db.deleteMemoryLink(id: link) }
            let afterLinkDelete = try await database.read { db in try db.memoryProposals() }
            #expect(afterLinkDelete.isEmpty)
            await #expect(throws: (any Error).self) {
                try await database.write { db in try db.deleteMemoryLink(id: link) }
            }
        }
    }
}
