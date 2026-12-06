import AviaryKit
import Foundation
import GRDB

// The `memory_links` and `memory_proposals` tables of migration 10 (design C72). Every function
// runs in the caller's transaction: call it inside `AviaryDatabase.write` or `read`. Every value
// is bound, never spliced into SQL. The daemon trusts no client: every member, path and state is
// checked here again before any SQL runs.

/// One member of a memory link: a project and one agent, or a project and all its agents.
public struct MemoryLinkMember: Sendable, Hashable, Codable {
    /// The agent id that stands for every agent of the project, also agents that have not run
    /// there yet.
    public static let allAgents = "*"

    public var projectId: String
    public var agentId: String

    public init(projectId: String, agentId: String) {
        self.projectId = projectId
        self.agentId = agentId
    }

    /// True when a run of `projectId` and `agentId` belongs to this member.
    public func covers(projectId: String, agentId: String) -> Bool {
        self.projectId == projectId && (self.agentId == Self.allAgents || self.agentId == agentId)
    }
}

/// A memory link: two or more members that share one notebook.
public struct MemoryLink: Sendable, Equatable {
    public var id: MemoryLinkID
    /// Sorted by project, then agent.
    public var members: [MemoryLinkMember]
    public var createdAt: EpochMicroseconds

    public init(id: MemoryLinkID, members: [MemoryLinkMember], createdAt: EpochMicroseconds) {
        self.id = id
        self.members = members
        self.createdAt = createdAt
    }

    /// True when the link joins more than one project.
    public var crossesProjects: Bool { Set(members.map(\.projectId)).count > 1 }
}

/// The state of a memory proposal.
public enum MemoryProposalState: String, Sendable, Codable, CaseIterable {
    case open, approved, discarded
}

/// One row of `memory_proposals`.
public struct MemoryProposalRecord: Sendable, Equatable {
    public var id: MemoryProposalID
    public var linkId: MemoryLinkID
    public var runId: RunID
    public var projectId: String
    public var agentId: String
    /// A file name inside the notebook folder, never a path.
    public var path: String
    /// The sha256 (hex) of the notebook file when the proposal was made; empty when the file did
    /// not exist.
    public var baseHash: String
    public var text: String
    public var textHash: String
    public var tokenLike: Bool
    public var state: MemoryProposalState
    /// The notebook file before an approval, for Undo; nil when it did not exist.
    public var previousText: String?
    public var createdAt: EpochMicroseconds
    public var decidedAt: EpochMicroseconds?

    public init(
        id: MemoryProposalID, linkId: MemoryLinkID, runId: RunID, projectId: String,
        agentId: String, path: String, baseHash: String, text: String, textHash: String,
        tokenLike: Bool, state: MemoryProposalState = .open, previousText: String? = nil,
        createdAt: EpochMicroseconds, decidedAt: EpochMicroseconds? = nil
    ) {
        self.id = id
        self.linkId = linkId
        self.runId = runId
        self.projectId = projectId
        self.agentId = agentId
        self.path = path
        self.baseHash = baseHash
        self.text = text
        self.textHash = textHash
        self.tokenLike = tokenLike
        self.state = state
        self.previousText = previousText
        self.createdAt = createdAt
        self.decidedAt = decidedAt
    }
}

/// The limits of the memory tables.
public enum MemoryLinkLimits {
    /// The most members of one link.
    public static let maxMembers = 16
    /// The longest proposal text, in UTF-8 bytes (the CHECK of migration 10).
    public static let maxProposalBytes = 65_536
    /// The longest notebook file name.
    public static let maxPathLength = 128

    /// A notebook file name: letters, digits, `.`, `_` and `-`, not starting with a dot, ending
    /// in `.md`. Never a path.
    public static func isValidPath(_ path: String) -> Bool {
        guard (4...maxPathLength).contains(path.utf8.count), path.hasSuffix(".md"),
            !path.hasPrefix(".")
        else { return false }
        return path.unicodeScalars.allSatisfy {
            ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0)))
                || $0 == "." || $0 == "_" || $0 == "-"
        }
    }

    /// An agent id of a member: `*` or the shape of an agent id.
    static func isValidAgent(_ agent: String) -> Bool {
        if agent == MemoryLinkMember.allAgents { return true }
        guard (1...64).contains(agent.utf8.count) else { return false }
        return agent.unicodeScalars.allSatisfy {
            ($0.isASCII && ($0.properties.isLowercase || ("0"..."9").contains($0))) || $0 == "-"
                || $0 == "_" || $0 == "."
        }
    }
}

extension GRDB.Database {
    /// The known projects by path, at most `limit`, for the memory overview.
    public func memoryProjects(limit: Int) throws -> [Project] {
        try Project.fetchAll(
            self, sql: "SELECT * FROM projects ORDER BY path LIMIT ?", arguments: [limit])
    }

    // MARK: Links

    /// Every link, oldest first.
    public func memoryLinks() throws -> [MemoryLink] {
        let rows = try Row.fetchAll(
            self,
            sql: """
                SELECT linkId, projectId, agentId, createdAt FROM memory_links
                ORDER BY linkId, projectId, agentId
                """)
        var order: [MemoryLinkID] = []
        var byId: [MemoryLinkID: MemoryLink] = [:]
        for row in rows {
            let text: String = try row.decode(forColumn: "linkId")
            guard let id = MemoryLinkID(rawValue: text) else {
                throw AviaryError(
                    .internal, message: "A database row is damaged: column linkId is not an id.")
            }
            let member = MemoryLinkMember(
                projectId: try row.decode(forColumn: "projectId"),
                agentId: try row.decode(forColumn: "agentId"))
            let createdAt: EpochMicroseconds = try row.decode(forColumn: "createdAt")
            var link = byId[id] ?? MemoryLink(id: id, members: [], createdAt: createdAt)
            if byId[id] == nil { order.append(id) }
            link.members.append(member)
            link.createdAt = min(link.createdAt, createdAt)
            byId[id] = link
        }
        return order.compactMap { byId[$0] }.sorted {
            ($0.createdAt, $0.id) < ($1.createdAt, $1.id)
        }
    }

    public func memoryLink(id: MemoryLinkID) throws -> MemoryLink? {
        try memoryLinks().first { $0.id == id }
    }

    /// The links a run of `projectId` and `agentId` belongs to.
    public func memoryLinks(projectId: String, agentId: String) throws -> [MemoryLink] {
        try memoryLinks().filter { link in
            link.members.contains { $0.covers(projectId: projectId, agentId: agentId) }
        }
    }

    /// Stores the members of a link, replacing the members it had. Throws `.configInvalid` for
    /// fewer than two members, a member twice, too many members or a bad agent id, and
    /// `.notFound` for a project that does not exist.
    public func setMemoryLink(
        id: MemoryLinkID, members: [MemoryLinkMember], createdAt: EpochMicroseconds
    ) throws {
        guard members.count >= 2, members.count <= MemoryLinkLimits.maxMembers else {
            throw AviaryError(
                .configInvalid,
                message:
                    "A memory link joins 2 to \(MemoryLinkLimits.maxMembers) pairs of project and agent."
            )
        }
        guard Set(members).count == members.count else {
            throw AviaryError(.configInvalid, message: "A memory link names a pair twice.")
        }
        for member in members {
            guard MemoryLinkLimits.isValidAgent(member.agentId) else {
                throw AviaryError(
                    .configInvalid, message: "A memory link names an agent id that is not valid.")
            }
            guard try project(id: member.projectId) != nil else {
                throw AviaryError(
                    .notFound, message: "A memory link names a project that does not exist.")
            }
        }
        let existing = try memoryLink(id: id)
        let since = existing?.createdAt ?? createdAt
        // Keep the proposals: remove the old members without letting the last-member trigger
        // run, by inserting the new members first.
        for member in members {
            try execute(
                sql: """
                    INSERT OR IGNORE INTO memory_links (linkId, projectId, agentId, createdAt)
                    VALUES (?, ?, ?, ?)
                    """,
                arguments: [id.rawValue, member.projectId, member.agentId, since])
        }
        for old in existing?.members ?? [] where !members.contains(old) {
            try execute(
                sql: "DELETE FROM memory_links WHERE linkId = ? AND projectId = ? AND agentId = ?",
                arguments: [id.rawValue, old.projectId, old.agentId])
        }
        // Security: an open proposal of a pair the link no longer covers is discarded, so a
        // removed member's memory cannot reach the notebook by a later approval.
        for proposal in try memoryProposals(linkId: id, state: .open)
        where !members.contains(where: {
            $0.covers(projectId: proposal.projectId, agentId: proposal.agentId)
        }) {
            try execute(
                sql: """
                    UPDATE memory_proposals SET state = 'discarded', decidedAt = ?
                    WHERE id = ? AND state = 'open'
                    """,
                arguments: [createdAt, proposal.id.rawValue])
        }
    }

    /// Deletes a link and, by the trigger of migration 10, its proposals. Throws `.notFound`.
    public func deleteMemoryLink(id: MemoryLinkID) throws {
        try execute(sql: "DELETE FROM memory_links WHERE linkId = ?", arguments: [id.rawValue])
        guard changesCount > 0 else {
            throw AviaryError(.notFound, message: "The memory link \(id) does not exist.")
        }
    }

    // MARK: Proposals

    /// Stores a new open proposal. Throws `.notFound` for an unknown link or run, and
    /// `.shareRefused` when the run's project and agent are not a member of the link: a run can
    /// only offer to the notebooks of its own links.
    public func insertMemoryProposal(_ proposal: MemoryProposalRecord) throws {
        guard MemoryLinkLimits.isValidPath(proposal.path) else {
            throw AviaryError(
                .configInvalid, message: "A memory proposal names a file that is not valid.")
        }
        guard proposal.text.utf8.count <= MemoryLinkLimits.maxProposalBytes else {
            throw AviaryError(.capacity, message: "A memory proposal is larger than 64 KiB.")
        }
        guard let link = try memoryLink(id: proposal.linkId) else {
            throw AviaryError(
                .notFound, message: "The memory link \(proposal.linkId) does not exist.")
        }
        guard let run = try run(id: proposal.runId) else {
            throw AviaryError(.notFound, message: "The run \(proposal.runId) does not exist.")
        }
        guard run.projectId == proposal.projectId, run.agentId == proposal.agentId,
            link.members.contains(where: {
                $0.covers(projectId: run.projectId, agentId: run.agentId)
            })
        else {
            throw AviaryError(
                .shareRefused, message: "The run is not a member of the memory link \(link.id).")
        }
        try execute(
            sql: """
                INSERT INTO memory_proposals (id, linkId, runId, projectId, agentId, path, baseHash,
                    text, textHash, tokenLike, state, previousText, createdAt, decidedAt)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'open', NULL, ?, NULL)
                """,
            arguments: [
                proposal.id.rawValue, proposal.linkId.rawValue, proposal.runId.rawValue,
                proposal.projectId, proposal.agentId, proposal.path, proposal.baseHash,
                proposal.text, proposal.textHash, proposal.tokenLike ? 1 : 0, proposal.createdAt,
            ])
    }

    public func memoryProposal(id: MemoryProposalID) throws -> MemoryProposalRecord? {
        try Row.fetchOne(
            self, sql: "SELECT * FROM memory_proposals WHERE id = ?", arguments: [id.rawValue]
        ).map(Self.memoryProposal(from:))
    }

    /// The proposals of a link, or of every link when `linkId` is nil, oldest first.
    public func memoryProposals(linkId: MemoryLinkID? = nil, state: MemoryProposalState? = nil)
        throws -> [MemoryProposalRecord]
    {
        try Row.fetchAll(
            self,
            sql: """
                SELECT * FROM memory_proposals
                WHERE (?1 IS NULL OR linkId = ?1) AND (?2 IS NULL OR state = ?2)
                ORDER BY createdAt, id
                """,
            arguments: [linkId?.rawValue, state?.rawValue]
        ).map(Self.memoryProposal(from:))
    }

    /// Moves a proposal from `from` to `to`. Throws `.notFound`, or `.invalidState` when the
    /// proposal is not in state `from`.
    public func setMemoryProposalState(
        id: MemoryProposalID, from: MemoryProposalState, to: MemoryProposalState,
        previousText: String?, decidedAt: EpochMicroseconds?
    ) throws {
        guard try memoryProposal(id: id) != nil else {
            throw AviaryError(.notFound, message: "The memory proposal \(id) does not exist.")
        }
        try execute(
            sql: """
                UPDATE memory_proposals SET state = ?, previousText = ?, decidedAt = ?
                WHERE id = ? AND state = ?
                """,
            arguments: [to.rawValue, previousText, decidedAt, id.rawValue, from.rawValue])
        guard changesCount == 1 else {
            throw AviaryError(
                .invalidState, message: "The memory proposal \(id) is not \(from.rawValue).")
        }
    }

    private static func memoryProposal(from row: Row) throws -> MemoryProposalRecord {
        func id<P>(_ type: PrefixedID<P>.Type, _ column: String) throws -> PrefixedID<P> {
            let text: String = try row.decode(forColumn: column)
            guard let value = PrefixedID<P>(rawValue: text) else {
                throw AviaryError(
                    .internal, message: "A database row is damaged: column \(column) is not an id.")
            }
            return value
        }
        let stateText: String = try row.decode(forColumn: "state")
        guard let state = MemoryProposalState(rawValue: stateText) else {
            throw AviaryError(
                .internal, message: "A database row is damaged: column state is not a state.")
        }
        let tokenLike: Int = try row.decode(forColumn: "tokenLike")
        return MemoryProposalRecord(
            id: try id(MemoryProposalID.self, "id"), linkId: try id(MemoryLinkID.self, "linkId"),
            runId: try id(RunID.self, "runId"), projectId: try row.decode(forColumn: "projectId"),
            agentId: try row.decode(forColumn: "agentId"), path: try row.decode(forColumn: "path"),
            baseHash: try row.decode(forColumn: "baseHash"),
            text: try row.decode(forColumn: "text"),
            textHash: try row.decode(forColumn: "textHash"), tokenLike: tokenLike != 0,
            state: state, previousText: try row.decode(forColumn: "previousText"),
            createdAt: try row.decode(forColumn: "createdAt"),
            decidedAt: try row.decode(forColumn: "decidedAt"))
    }
}
