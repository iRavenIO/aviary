import AviaryKit
import AviaryStorage
import Foundation

// Proposals (design C72): after a run ends, the memory files of its sealed state are offered to
// the notebooks of its links. Nothing changes a notebook without the person's approval: `offer`
// only stores rows, and only `decide` with `approve` or `undo` writes a notebook file. A run can
// only offer to the links its own project and agent belong to; the store checks it again.

public actor MemoryProposals {
    let database: AviaryDatabase
    let notebooks: MemoryNotebookStore
    let now: @Sendable () -> EpochMicroseconds
    let ids = ULIDGenerator()

    public init(
        database: AviaryDatabase, notebooks: MemoryNotebookStore,
        now: @escaping @Sendable () -> EpochMicroseconds
    ) {
        self.database = database
        self.notebooks = notebooks
        self.now = now
    }

    /// The notebook file a memory file is offered to: its last path part. Spec is silent: the
    /// notebook keeps one flat folder of Markdown files, so `.../memory/MEMORY.md` of any
    /// project becomes `MEMORY.md`. Nil when that part is not a plain notebook name.
    public static func notebookName(for path: String) -> String? {
        guard let last = path.split(separator: "/").last.map(String.init),
            MemoryLimits.isNotebookFileName(last)
        else { return nil }
        return last
    }

    /// Stores one open proposal per link of the run and per memory file whose cleaned text
    /// differs from the notebook file. A file that was cut is not offered. Returns the stored
    /// proposals and one note per file left out.
    public func offer(run runId: RunID, files: [AgentStateMemoryFile]) async throws
        -> (proposals: [MemoryProposalRecord], notes: [String])
    {
        guard let run = try await database.read({ db in try db.run(id: runId) }) else {
            throw AviaryError(.notFound, message: "The run \(runId) does not exist.")
        }
        let links = try await database.read { db in
            try db.memoryLinks(projectId: run.projectId, agentId: run.agentId)
        }
        var made: [MemoryProposalRecord] = []
        var notes: [String] = []
        for file in files {
            guard let name = Self.notebookName(for: file.path) else {
                notes.append("A memory file has a name a notebook cannot hold; it is not offered.")
                continue
            }
            guard !file.truncated else {
                notes.append("The memory file \(name) is larger than 64 KiB; it is not offered.")
                continue
            }
            let text = MemoryText.clean(String(decoding: file.bytes, as: UTF8.self))
            for link in links {
                let current = try notebooks.read(link: link.id, name: name)
                if current == text { continue }
                let pending = try await database.read { db in
                    try db.memoryProposals(linkId: link.id, state: .open)
                }
                let textHash = MemoryText.hash(text)
                if pending.contains(where: { $0.path == name && $0.textHash == textHash }) {
                    continue
                }
                let proposal = MemoryProposalRecord(
                    id: MemoryProposalID(generator: ids), linkId: link.id, runId: run.id,
                    projectId: run.projectId, agentId: run.agentId, path: name,
                    baseHash: current.map(MemoryText.hash) ?? "", text: text, textHash: textHash,
                    tokenLike: MemoryText.looksLikeToken(text), createdAt: now())
                try await database.write { db in try db.insertMemoryProposal(proposal) }
                made.append(proposal)
            }
        }
        return (made, notes)
    }

    /// Decides one proposal. `textHash` and `baseHash` are what the person saw: an approval of
    /// a proposal or a notebook file that changed since is refused with `.conflict`, as is an
    /// undo of a file changed since the approval. A token-like proposal needs
    /// `confirmTokenLike`. Returns the new state.
    public func decide(
        id: MemoryProposalID, decision: MemoryProposalDecision, textHash: String,
        baseHash: String, confirmTokenLike: Bool
    ) async throws -> MemoryProposalState {
        guard let proposal = try await database.read({ db in try db.memoryProposal(id: id) })
        else {
            throw AviaryError(.notFound, message: "The memory proposal \(id) does not exist.")
        }
        let changed = AviaryError(
            .conflict,
            message: "The proposal or its notebook changed since it was shown. Look at it again.")
        // Security: a proposal of a pair the link no longer covers is never approved or opened
        // again; leaving the link discarded it (`setMemoryLink`).
        if decision != .discard {
            let covered = try await database.read { db in
                try db.memoryLink(id: proposal.linkId)?.members.contains {
                    $0.covers(projectId: proposal.projectId, agentId: proposal.agentId)
                } ?? false
            }
            guard covered else {
                throw AviaryError(
                    .shareRefused,
                    message: "The proposal's project and agent are no longer in the memory link.")
            }
        }
        let current = try notebooks.read(link: proposal.linkId, name: proposal.path)
        let currentHash = current.map(MemoryText.hash) ?? ""
        switch (decision, proposal.state) {
        case (.approve, .open):
            guard textHash == proposal.textHash, baseHash == proposal.baseHash,
                MemoryText.hash(proposal.text) == proposal.textHash,
                currentHash == proposal.baseHash
            else { throw changed }
            guard !proposal.tokenLike || confirmTokenLike else {
                throw AviaryError(
                    .shareRefused,
                    message: "The proposal looks like it holds a secret. Confirm it a second time.")
            }
            try notebooks.write(link: proposal.linkId, name: proposal.path, text: proposal.text)
            do {
                try await database.write { db in
                    try db.setMemoryProposalState(
                        id: id, from: .open, to: .approved, previousText: current,
                        decidedAt: self.now())
                }
            } catch {
                try? restore(proposal, to: current)
                throw error
            }
            return .approved
        case (.discard, .open):
            guard textHash == proposal.textHash else { throw changed }
            try await database.write { db in
                try db.setMemoryProposalState(
                    id: id, from: .open, to: .discarded, previousText: nil, decidedAt: self.now())
            }
            return .discarded
        case (.undo, .approved):
            guard currentHash == proposal.textHash else { throw changed }
            try restore(proposal, to: proposal.previousText)
            do {
                try await database.write { db in
                    try db.setMemoryProposalState(
                        id: id, from: .approved, to: .open, previousText: nil, decidedAt: nil)
                }
            } catch {
                try? notebooks.write(
                    link: proposal.linkId, name: proposal.path, text: proposal.text)
                throw error
            }
            return .open
        case (.undo, .discarded):
            try await database.write { db in
                try db.setMemoryProposalState(
                    id: id, from: .discarded, to: .open, previousText: nil, decidedAt: nil)
            }
            return .open
        default:
            throw AviaryError(
                .invalidState,
                message:
                    "The memory proposal \(id) is \(proposal.state.rawValue), so it cannot be changed that way."
            )
        }
    }

    private func restore(_ proposal: MemoryProposalRecord, to text: String?) throws {
        if let text {
            try notebooks.write(link: proposal.linkId, name: proposal.path, text: text)
        } else {
            try notebooks.remove(link: proposal.linkId, name: proposal.path)
        }
    }
}
