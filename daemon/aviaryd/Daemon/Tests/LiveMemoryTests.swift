import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation
import Testing

@testable import aviaryd

/// The memory calls of design C72 (task K4). Every test works in a temporary folder; nothing
/// here touches the real `~/.aviary`, Application Support or an agent's own files.
@Suite struct LiveMemoryTests {
    static let ids = ULIDGenerator()

    private final class Place: @unchecked Sendable {
        let base: String
        let database: AviaryDatabase
        let memory: LiveMemory

        init() throws {
            let raw = NSTemporaryDirectory() + "aviary-live-memory-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
            base = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
            try FileManager.default.createDirectory(
                atPath: base + "/data", withIntermediateDirectories: true)
            database = try AviaryDatabase(
                folder: try DataFolder.open(home: URL(fileURLWithPath: base + "/home")))
            memory = LiveMemory(
                database: database, dataRoot: base + "/data", agentIds: ["claude-code"],
                places: { _ in
                    MemoryAgentPlaces(
                        persist: ["~/.claude/projects"], memoryPaths: [".claude/projects"])
                }, now: { 5 })
        }

        func remove() async {
            try? await database.close()
            try? FileManager.default.removeItem(atPath: base)
        }
    }

    private func projects(_ place: Place) async throws {
        try await place.database.write { db in
            for id in ["p-a", "p-b"] {
                try db.insertProject(
                    Project(id: id, path: "/work/\(id)", name: id, configValid: true, createdAt: 1))
            }
        }
    }

    private let pair = [
        MemoryLinkMemberRow(projectRoot: "/work/p-a", agentId: "claude-code"),
        MemoryLinkMemberRow(projectRoot: "/work/p-b", agentId: "claude-code"),
    ]

    @Test func aLinkIsMadeListedAndDeletedWithItsNotebook() async throws {
        let place = try Place()
        try await projects(place)
        let done = try await place.memory.setLink(
            SetMemoryLinkRequest(members: pair, confirmedProjects: ["/work/p-a", "/work/p-b"]))
        let raw = try #require(done.linkId)
        let link = try #require(MemoryLinkID(rawValue: raw))
        try place.memory.notebooks.write(link: link, name: "a.md", text: "use pnpm\n")

        let listed = try await place.memory.links(MemoryLinksRequest())
        #expect(listed.links.map(\.id) == [raw])
        #expect(Set(listed.links[0].members) == Set(pair))
        #expect(listed.links[0].notebook.map(\.path) == ["a.md"])
        let file = try await place.memory.readFile(ReadMemoryFileRequest(linkId: raw, path: "a.md"))
        #expect(file.text == "use pnpm\n")

        // The run start gets the notebook of a linked pair, and nothing for another pair.
        let copy = await LiveMemory.notebook(
            database: place.database, notebooks: place.memory.notebooks, projectId: "p-a",
            agentId: "claude-code")
        #expect(copy.notebook?.text.contains("use pnpm") == true)
        let none = await LiveMemory.notebook(
            database: place.database, notebooks: place.memory.notebooks, projectId: "p-a",
            agentId: "codex")
        #expect(none.notebook == nil && none.note == nil)

        _ = try await place.memory.setLink(SetMemoryLinkRequest(linkId: raw, members: []))
        #expect(try await place.memory.links(MemoryLinksRequest()).links.isEmpty)
        #expect(try place.memory.notebooks.files(link: link).isEmpty)
        await place.remove()
    }

    /// Security negative: a link that names a project Aviary does not know is refused and
    /// nothing is stored.
    @Test func aLinkToAnUnknownProjectIsRefused() async throws {
        let place = try Place()
        try await projects(place)
        let members = [pair[0], MemoryLinkMemberRow(projectRoot: "/work/unknown", agentId: "*")]
        do {
            _ = try await place.memory.setLink(
                SetMemoryLinkRequest(
                    members: members, confirmedProjects: ["/work/p-a", "/work/unknown"]))
            Issue.record("a link to an unknown project was stored")
        } catch { #expect(error.code == .notFound) }
        #expect(try await place.memory.links(MemoryLinksRequest()).links.isEmpty)
        // The overview of an unknown project is refused too.
        await #expect(throws: AviaryError.self) {
            _ = try await place.memory.overview(MemoryOverviewRequest(projectRoot: "/work/unknown"))
        }
        await place.remove()
    }

    /// Security negative: a cross-project link without the confirmation of every project is
    /// refused by the request check before it reaches the store.
    @Test func aCrossProjectLinkNeedsEveryConfirmation() {
        let request = SetMemoryLinkRequest(members: pair, confirmedProjects: ["/work/p-a"])
        do {
            try request.validate()
            Issue.record("a cross-project link passed without its confirmation")
        } catch { #expect(error.code == .shareRefused) }
    }

    /// Security negative: a sealed state with an ESC in a memory path does not break the
    /// overview; the client decodes the reply, the good file is listed and a note counts the
    /// one left out.
    @Test func aControlCharacterInAStatePathKeepsTheOverviewReadable() async throws {
        let place = try Place()
        try await projects(place)
        let save = try AgentStateStore(storageRoot: place.base + "/data").beginSave(
            projectID: "p-a", agentID: "claude-code", persist: ["~/.claude/projects"],
            now: Date(timeIntervalSince1970: 1_790_000_000))
        let files = [".claude/projects/x/memory/a.md", ".claude/projects/x/memory/\u{1B}[2J.md"]
        for path in files {
            try save.file(AgentStateFileHeader(path: path, mode: 0o600, byteCount: 1))
            try save.bytes(Data("a".utf8))
        }
        _ = try save.finish(count: 2, totalBytes: 2)

        let reply = try await place.memory.overview(MemoryOverviewRequest())
        let decoded = try XPCEnvelope.decodeReply(
            MemoryOverviewReply.self, payload: try XPCEnvelope.encode(reply), error: nil)
        #expect(decoded.rows.first?.files.map(\.path) == [files[0]])
        #expect(decoded.notes.count == 1)
        #expect(decoded.notes.first?.hasPrefix("1 memory files") == true)
        await place.remove()
    }

    /// Security negative: the notes stay within the reply's bound, and the last one says more
    /// were left out, so the client's decode never refuses the reply for its notes.
    @Test func theNotesStayWithinTheirBound() throws {
        var notes: [String] = []
        for index in 0..<(MemoryLimits.maxNotes + 10) {
            LiveMemory.add("note \(index) " + String(repeating: "x", count: 600), to: &notes)
        }
        #expect(notes.count == MemoryLimits.maxNotes)
        #expect(notes.last == LiveMemory.moreNotes)
        #expect(notes.allSatisfy { $0.utf8.count <= MemoryLimits.maxNoteBytes })
        let data = try XPCEnvelope.encode(MemoryOverviewReply(rows: [], notes: notes))
        #expect(throws: Never.self) {
            _ = try XPCEnvelope.decode(MemoryOverviewReply.self, from: data)
        }
    }

    /// Security negative: the run end of a linked pair stores open proposals and leaves the
    /// notebook as it was; an unlinked pair offers nothing; a damaged state is a note, not a
    /// failure.
    @Test func theRunEndOffersProposalsOnly() async throws {
        let place = try Place()
        try await projects(place)
        let inA = Run(
            id: RunID(generator: Self.ids), projectId: "p-a", agentId: "claude-code",
            state: .completed, cwd: "/work", profile: "default", filesystemMode: .isolated,
            guestUser: .agent, networkMode: .allowlist, changeApply: .manual)
        try await place.database.write { db in try db.insertRun(inA) }
        let store = AgentStateStore(storageRoot: place.base + "/data")
        let save = try store.beginSave(
            projectID: "p-a", agentID: "claude-code", persist: ["~/.claude/projects"],
            now: Date(timeIntervalSince1970: 1_790_000_000))
        let text = Data("use pnpm\n".utf8)
        try save.file(
            AgentStateFileHeader(
                path: ".claude/projects/x/memory/MEMORY.md", mode: 0o600,
                byteCount: UInt64(text.count)))
        try save.bytes(text)
        _ = try save.finish(count: 1, totalBytes: UInt64(text.count))
        let places = MemoryAgentPlaces(
            persist: ["~/.claude/projects"], memoryPaths: [".claude/projects"])
        func offer() async -> [String] {
            await LiveMemory.offer(
                database: place.database, reader: place.memory.reader,
                proposals: place.memory.proposalStore, places: places, runId: inA.id,
                projectId: "p-a", agentId: "claude-code")
        }

        // No link: nothing is offered.
        #expect(await offer().isEmpty)
        #expect(try await place.memory.proposals(MemoryProposalsRequest()).proposals.isEmpty)

        let done = try await place.memory.setLink(
            SetMemoryLinkRequest(members: pair, confirmedProjects: ["/work/p-a", "/work/p-b"]))
        let link = try #require(done.linkId.flatMap(MemoryLinkID.init(rawValue:)))
        #expect(await offer().count == 1)
        let open = try await place.memory.proposals(MemoryProposalsRequest()).proposals
        #expect(open.map(\.path) == ["MEMORY.md"])
        #expect(open.first?.state == MemoryProposalStateName(rawValue: "open"))
        #expect(try place.memory.notebooks.read(link: link, name: "MEMORY.md") == nil)

        // A damaged state: a note, no throw.
        try Data("not a state".utf8).write(
            to: URL(
                fileURLWithPath: place.base
                    + "/data/projects/p-a/agent-state/claude-code/state.bin"))
        #expect(
            await offer() == ["The memory of this run could not be offered to its memory links."])
        await place.remove()
    }

    @Test func noProposalsAndNoStateGiveEmptyReplies() async throws {
        let place = try Place()
        try await projects(place)
        #expect(try await place.memory.proposals(MemoryProposalsRequest()).proposals.isEmpty)
        #expect(try await place.memory.overview(MemoryOverviewRequest()).rows.isEmpty)
        await #expect(throws: AviaryError.self) {
            _ = try await place.memory.decide(
                DecideMemoryProposalRequest(
                    proposalId: MemoryProposalID(generator: Self.ids).rawValue, decision: .approve,
                    textHash: "a", baseHash: "", confirmTokenLike: false))
        }
        await place.remove()
    }
}
