import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// The notebook and the proposals of design C72 (task K6). Every test works in a temporary
/// folder; nothing here touches the real `~/.aviary` or Application Support.
@Suite struct MemoryProposalsTests {
    static let ids = ULIDGenerator()

    private final class Place: @unchecked Sendable {
        let base: String
        let data: String
        let database: AviaryDatabase
        let notebooks: MemoryNotebookStore
        let proposals: MemoryProposals

        init() throws {
            let raw = NSTemporaryDirectory() + "aviary-notebook-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
            base = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
            data = base + "/data"
            try FileManager.default.createDirectory(atPath: data, withIntermediateDirectories: true)
            database = try AviaryDatabase(
                folder: try DataFolder.open(home: URL(fileURLWithPath: base + "/home")))
            notebooks = MemoryNotebookStore(storageRoot: data)
            proposals = MemoryProposals(database: database, notebooks: notebooks, now: { 7 })
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(atPath: base)
        }
    }

    private func run(_ project: String, agent: String = "claude-code") -> Run {
        Run(
            id: RunID(generator: Self.ids), projectId: project, agentId: agent, state: .completed,
            cwd: "/work", profile: "default", filesystemMode: .isolated, guestUser: .agent,
            networkMode: .allowlist, changeApply: .manual)
    }

    private func memory(_ name: String, _ text: String) -> AgentStateMemoryFile {
        AgentStateMemoryFile(
            path: ".claude/projects/-work/memory/\(name)", sizeBytes: UInt64(text.utf8.count),
            bytes: Data(text.utf8))
    }

    /// Three projects; a and b are linked, c is not.
    private func linked(_ place: Place) async throws -> (MemoryLinkID, Run, Run) {
        let link = MemoryLinkID(generator: Self.ids)
        let inA = run("p-a")
        let inC = run("p-c")
        try await place.database.write { db in
            for id in ["p-a", "p-b", "p-c"] {
                try db.insertProject(
                    Project(id: id, path: "/work/\(id)", name: id, configValid: true, createdAt: 1))
            }
            try db.insertRun(inA)
            try db.insertRun(inC)
            try db.setMemoryLink(
                id: link,
                members: [
                    .init(projectId: "p-a", agentId: "claude-code"),
                    .init(projectId: "p-b", agentId: "*"),
                ], createdAt: 1)
        }
        return (link, inA, inC)
    }

    /// Security negative: once a member leaves the link, its proposal is discarded, and
    /// neither an approval nor an undo of the discard brings it back.
    @Test func aRemovedMembersProposalCannotBeApproved() async throws {
        let place = try Place()
        let (link, inA, _) = try await linked(place)
        let made = try await place.proposals.offer(run: inA.id, files: [memory("a.md", "x\n")])
        let proposal = try #require(made.proposals.first)
        try await place.database.write { db in
            try db.setMemoryLink(
                id: link,
                members: [
                    .init(projectId: "p-b", agentId: "*"), .init(projectId: "p-c", agentId: "*"),
                ], createdAt: 2)
        }
        for decision in [MemoryProposalDecision.approve, .undo] {
            do {
                _ = try await place.proposals.decide(
                    id: proposal.id, decision: decision, textHash: proposal.textHash,
                    baseHash: proposal.baseHash, confirmTokenLike: true)
                Issue.record("a removed member's proposal was decided: \(decision)")
            } catch { #expect((error as? AviaryError)?.code == .shareRefused) }
        }
        #expect(try place.notebooks.read(link: link, name: "a.md") == nil)
        let state = try await place.database.read { db in try db.memoryProposal(id: proposal.id) }
        #expect(state?.state == .discarded)
        await place.remove()
    }

    @Test func approveWritesAndUndoRestores() async throws {
        let place = try Place()
        let (link, inA, _) = try await linked(place)
        let made = try await place.proposals.offer(
            run: inA.id, files: [memory("MEMORY.md", "use pnpm\n")])
        let proposal = try #require(made.proposals.first)
        // Nothing reaches the notebook before an approval.
        #expect(try place.notebooks.read(link: link, name: "MEMORY.md") == nil)
        let state = try await place.proposals.decide(
            id: proposal.id, decision: .approve, textHash: proposal.textHash,
            baseHash: proposal.baseHash, confirmTokenLike: false)
        #expect(state == .approved)
        #expect(try place.notebooks.read(link: link, name: "MEMORY.md") == "use pnpm\n")
        let path = place.data + "/memory/\(link.rawValue)/MEMORY.md"
        #expect(
            try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
                == 0o600)
        let undone = try await place.proposals.decide(
            id: proposal.id, decision: .undo, textHash: "", baseHash: "", confirmTokenLike: false)
        #expect(undone == .open)
        #expect(try place.notebooks.read(link: link, name: "MEMORY.md") == nil)
        // The same text is not offered twice while it is open.
        let again = try await place.proposals.offer(
            run: inA.id, files: [memory("MEMORY.md", "use pnpm\n")])
        #expect(again.proposals.isEmpty)
        await place.remove()
    }

    /// Security negative: an approval of a proposal whose notebook changed since it was shown,
    /// or with hashes other than the ones shown, is refused and changes nothing.
    @Test func anApprovalOfAChangedProposalIsRefused() async throws {
        let place = try Place()
        let (link, inA, _) = try await linked(place)
        let proposal = try #require(
            try await place.proposals.offer(run: inA.id, files: [memory("a.md", "one")]).proposals
                .first)
        for (text, base) in [("x", proposal.baseHash), (proposal.textHash, "y")] {
            await #expect(throws: AviaryError.self) {
                _ = try await place.proposals.decide(
                    id: proposal.id, decision: .approve, textHash: text, baseHash: base,
                    confirmTokenLike: false)
            }
        }
        try place.notebooks.write(link: link, name: "a.md", text: "written since")
        do {
            _ = try await place.proposals.decide(
                id: proposal.id, decision: .approve, textHash: proposal.textHash,
                baseHash: proposal.baseHash, confirmTokenLike: false)
            Issue.record("a changed notebook was overwritten")
        } catch { #expect((error as? AviaryError)?.code == .conflict) }
        #expect(try place.notebooks.read(link: link, name: "a.md") == "written since")
        await place.remove()
    }

    /// Security negative: a run of a project that is not linked offers nothing, and cannot
    /// store a proposal for the link by hand.
    @Test func aRunOutsideTheLinkCannotPropose() async throws {
        let place = try Place()
        let (link, _, inC) = try await linked(place)
        let made = try await place.proposals.offer(run: inC.id, files: [memory("a.md", "evil")])
        #expect(made.proposals.isEmpty)
        let forged = MemoryProposalRecord(
            id: MemoryProposalID(generator: Self.ids), linkId: link, runId: inC.id,
            projectId: "p-c", agentId: "claude-code", path: "a.md", baseHash: "", text: "evil",
            textHash: MemoryText.hash("evil"), tokenLike: false, createdAt: 1)
        await #expect(throws: AviaryError.self) {
            try await place.database.write { db in try db.insertMemoryProposal(forged) }
        }
        #expect(try await place.database.read { db in try db.memoryProposals() }.isEmpty)
        await place.remove()
    }

    /// Security negative: a token-like proposal is marked and needs the second confirmation;
    /// control characters and escapes never reach the notebook.
    @Test func tokenLikeTextIsMarkedAndEscapesAreRemoved() async throws {
        let place = try Place()
        let (link, inA, _) = try await linked(place)
        let text =
            "key ghp_abcdefghijklmnopqrstuvwxyz0123\n\u{1B}[31mred\u{1B}]0;title\u{07}\u{0}x\u{202E}"
        let proposal = try #require(
            try await place.proposals.offer(run: inA.id, files: [memory("t.md", text)]).proposals
                .first)
        #expect(proposal.tokenLike)
        #expect(!proposal.text.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" })
        #expect(!proposal.text.contains("\u{202E}"))
        do {
            _ = try await place.proposals.decide(
                id: proposal.id, decision: .approve, textHash: proposal.textHash,
                baseHash: proposal.baseHash, confirmTokenLike: false)
            Issue.record("a token-like proposal was approved without its confirmation")
        } catch { #expect((error as? AviaryError)?.code == .shareRefused) }
        _ = try await place.proposals.decide(
            id: proposal.id, decision: .approve, textHash: proposal.textHash,
            baseHash: proposal.baseHash, confirmTokenLike: true)
        let stored = try #require(try place.notebooks.read(link: link, name: "t.md"))
        #expect(stored == "key ghp_abcdefghijklmnopqrstuvwxyz0123\nredx")
        #expect(!MemoryText.looksLikeToken("Use pnpm, not npm. Run make lint before a commit."))
        await place.remove()
    }

    /// Security negative: a name with `..` or `/` never becomes a notebook path, and a link in
    /// the notebook folder is not followed.
    @Test func aPathOutsideTheNotebookIsRefused() async throws {
        let place = try Place()
        let (link, inA, _) = try await linked(place)
        #expect(MemoryProposals.notebookName(for: ".claude/projects/x/memory/..") == nil)
        #expect(MemoryProposals.notebookName(for: ".claude/projects/x/memory/.hidden.md") == nil)
        for name in ["../x.md", "a/b.md", "/etc/x.md", ".x.md"] {
            #expect(throws: AviaryError.self) {
                try place.notebooks.write(link: link, name: name, text: "x")
            }
        }
        try place.notebooks.write(link: link, name: "real.md", text: "x")
        let outside = place.base + "/outside.md"
        try Data("outside".utf8).write(to: URL(fileURLWithPath: outside))
        let folder = place.data + "/memory/\(link.rawValue)"
        #expect(symlink(outside, folder + "/linked.md") == 0)
        #expect(try place.notebooks.files(link: link).map(\.name) == ["real.md"])
        #expect(throws: AviaryError.self) {
            _ = try place.notebooks.read(link: link, name: "linked.md")
        }
        // An offer to the link's name is refused; the file it points at is never read or written.
        await #expect(throws: AviaryError.self) {
            _ = try await place.proposals.offer(run: inA.id, files: [memory("linked.md", "y")])
        }
        // A write to the link's name replaces the link itself, never the file it points at.
        try place.notebooks.write(link: link, name: "linked.md", text: "y")
        #expect(try String(contentsOfFile: outside, encoding: .utf8) == "outside")
        #expect(try place.notebooks.read(link: link, name: "linked.md") == "y")
        await place.remove()
    }

    /// The copy a run gets is capped and says so.
    @Test func theCopyIsCapped() throws {
        let place = try Place()
        defer { try? FileManager.default.removeItem(atPath: place.base) }
        let link = MemoryLinkID(generator: Self.ids)
        #expect(try place.notebooks.copyText(link: link) == nil)
        try place.notebooks.write(
            link: link, name: "a.md", text: String(repeating: "a", count: 40_000))
        try place.notebooks.write(link: link, name: "b.md", text: "b")
        let copy = try #require(try place.notebooks.copyText(link: link))
        #expect(copy.cut)
        #expect(copy.text.utf8.count <= MemoryLimits.maxNotebookCopyBytes)
        #expect(copy.text.hasPrefix("## a.md\n\n"))
        #expect(copy.text.contains("the rest is left out"))
    }
}
