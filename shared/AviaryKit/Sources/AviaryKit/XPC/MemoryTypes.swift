import Foundation

// The Memory page and memory links (first test fixes, point 20, design C72, protocol 35). Six
// calls: `memoryOverview` lists the memory files of each project and agent, read from the
// sealed agent state without a running run; `readMemoryFile` reads one of them, or one notebook
// file, cut at a bound; `memoryLinks` and `setMemoryLink` list and change the links; and
// `memoryProposals` and `decideMemoryProposal` list and decide the changes an ended run offers to
// a notebook. Memory text is written by an agent and is untrusted: the daemon removes control
// characters before it leaves the daemon, and a client still cleans it before a terminal shows
// it.

/// The bounds of the memory calls.
public enum MemoryLimits {
    /// The most rows of one `memoryOverview` reply. Spec is silent: one row per project and
    /// agent, as many as the projects page can list.
    public static let maxRows = 512
    /// The most files of one row. Spec is silent: a page of memory files.
    public static let maxFilesPerRow = 256
    /// The most bytes of text one reply carries for one file. Spec is silent: 64 KiB, twice the
    /// cap of the notebook copy (32 KiB), so a person sees more than the agent gets.
    public static let maxTextBytes = 65_536
    /// The cap of the notebook copy a run gets (design C72).
    public static let maxNotebookCopyBytes = 32_768
    /// The most links, and the most members of one link.
    public static let maxLinks = 256
    public static let maxMembers = 16
    /// The most proposals of one reply.
    public static let maxProposals = 512
    /// The longest path a reply or request carries.
    public static let maxPathBytes = 1_024
    /// The most notes of one reply, and the most bytes of one.
    public static let maxNotes = 64
    public static let maxNoteBytes = 512

    public static let notValid = AviaryError(
        .invalidState, message: "The memory request is not valid.")

    /// A notebook file name: letters, digits, `.`, `_` and `-`, not starting with a dot, ending
    /// in `.md`. Never a path.
    public static func isNotebookFileName(_ name: String) -> Bool {
        guard (4...128).contains(name.utf8.count), name.hasSuffix(".md"), !name.hasPrefix(".")
        else { return false }
        return name.utf8.allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: "-")
        }
    }

    /// A relative path of an agent's memory file: no empty part, `.`, `..`, NUL, control
    /// character or leading `/`.
    public static func isMemoryPath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maxPathBytes, bytes.first != UInt8(ascii: "/"),
            !bytes.contains(where: { $0 < 0x20 || $0 == 0x7F })
        else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    /// An agent id of a member: `*` (every agent of the project) or an agent id.
    public static func isMemberAgent(_ agent: String) -> Bool {
        agent == MemoryLinkMemberRow.allAgents
            || (try? CustomImageLimits.checkAgentId(agent)) != nil
    }

    static func checkProjectRoot(_ root: String) throws(AviaryError) {
        do { try CustomImageLimits.checkProjectRoot(root) } catch { throw notValid }
    }

    static func checkNotes(_ notes: [String]) -> Bool {
        notes.count <= maxNotes && notes.allSatisfy { $0.utf8.count <= maxNoteBytes }
    }
}

/// One memory file of a row of `memoryOverview`.
public struct MemoryFileRow: Codable, Sendable, Equatable {
    /// Relative to the agent's home in the guest, for example
    /// `.claude/projects/-work-p/memory/MEMORY.md`.
    public var path: String
    public var sizeBytes: Int64

    public init(path: String, sizeBytes: Int64) {
        self.path = path
        self.sizeBytes = sizeBytes
    }
}

/// One project and agent of `memoryOverview`.
public struct MemoryAgentRow: Codable, Sendable, Equatable {
    public var projectRoot: String
    public var projectName: String
    public var agentId: String
    public var files: [MemoryFileRow]
    /// When the sealed state was saved, microseconds since 1970. Nil when it has none.
    public var savedAt: Int64?
    /// The links this pair belongs to.
    public var linkIds: [String]

    public init(
        projectRoot: String, projectName: String, agentId: String, files: [MemoryFileRow],
        savedAt: Int64? = nil, linkIds: [String] = []
    ) {
        self.projectRoot = projectRoot
        self.projectName = projectName
        self.agentId = agentId
        self.files = files
        self.savedAt = savedAt
        self.linkIds = linkIds
    }

    private enum CodingKeys: String, CodingKey {
        case projectRoot, projectName, agentId, files, savedAt, linkIds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectRoot = try c.decode(String.self, forKey: .projectRoot)
        projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? ""
        agentId = try c.decode(String.self, forKey: .agentId)
        files = try c.decodeIfPresent([MemoryFileRow].self, forKey: .files) ?? []
        savedAt = try c.decodeIfPresent(Int64.self, forKey: .savedAt)
        linkIds = try c.decodeIfPresent([String].self, forKey: .linkIds) ?? []
        guard files.count <= MemoryLimits.maxFilesPerRow,
            files.allSatisfy({ MemoryLimits.isMemoryPath($0.path) && $0.sizeBytes >= 0 }),
            linkIds.count <= MemoryLimits.maxLinks
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .files, in: c, debugDescription: "The memory row is not valid.")
        }
    }
}

/// `memoryOverview(MemoryOverviewRequest) -> MemoryOverviewReply`.
public struct MemoryOverviewRequest: Codable, Sendable, Equatable {
    /// One project only, or every project when nil.
    public var projectRoot: String?

    public init(projectRoot: String? = nil) {
        self.projectRoot = projectRoot
    }

    public func validate() throws(AviaryError) {
        if let projectRoot { try MemoryLimits.checkProjectRoot(projectRoot) }
    }
}

public struct MemoryOverviewReply: Codable, Sendable, Equatable {
    public var rows: [MemoryAgentRow]
    /// One plain note per state that could not be read, in the daemon's words.
    public var notes: [String]

    public init(rows: [MemoryAgentRow], notes: [String] = []) {
        self.rows = rows
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey { case rows, notes }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rows = try c.decodeIfPresent([MemoryAgentRow].self, forKey: .rows) ?? []
        notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
        guard rows.count <= MemoryLimits.maxRows, MemoryLimits.checkNotes(notes) else {
            throw DecodingError.dataCorruptedError(
                forKey: .rows, in: c, debugDescription: "Too many memory rows.")
        }
    }
}

/// `readMemoryFile(ReadMemoryFileRequest) -> MemoryFileReply`. Either an agent's memory file
/// (`projectRoot` and `agentId`) or a notebook file (`linkId`), never both.
public struct ReadMemoryFileRequest: Codable, Sendable, Equatable {
    public var projectRoot: String?
    public var agentId: String?
    public var linkId: String?
    public var path: String

    public init(projectRoot: String, agentId: String, path: String) {
        self.projectRoot = projectRoot
        self.agentId = agentId
        self.linkId = nil
        self.path = path
    }

    public init(linkId: String, path: String) {
        self.projectRoot = nil
        self.agentId = nil
        self.linkId = linkId
        self.path = path
    }

    public func validate() throws(AviaryError) {
        switch (projectRoot, agentId, linkId) {
        case (let root?, let agent?, nil):
            try MemoryLimits.checkProjectRoot(root)
            guard (try? CustomImageLimits.checkAgentId(agent)) != nil,
                MemoryLimits.isMemoryPath(path)
            else {
                throw MemoryLimits.notValid
            }
        case (nil, nil, let link?):
            guard MemoryLinkID(rawValue: link) != nil, MemoryLimits.isNotebookFileName(path)
            else { throw MemoryLimits.notValid }
        default:
            throw MemoryLimits.notValid
        }
    }
}

public struct MemoryFileReply: Codable, Sendable, Equatable {
    /// The text, with control characters other than line break and tab removed, cut at
    /// `MemoryLimits.maxTextBytes`.
    public var text: String
    /// The size of the whole file.
    public var sizeBytes: Int64
    /// True when `text` is cut.
    public var truncated: Bool

    public init(text: String, sizeBytes: Int64, truncated: Bool) {
        self.text = text
        self.sizeBytes = sizeBytes
        self.truncated = truncated
    }

    private enum CodingKeys: String, CodingKey { case text, sizeBytes, truncated }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        sizeBytes = try c.decodeIfPresent(Int64.self, forKey: .sizeBytes) ?? 0
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        guard text.utf8.count <= MemoryLimits.maxTextBytes else {
            throw DecodingError.dataCorruptedError(
                forKey: .text, in: c, debugDescription: "The memory text is too long.")
        }
    }
}

/// One member of a link: a project and an agent, or a project and every agent (`*`).
public struct MemoryLinkMemberRow: Codable, Sendable, Hashable {
    public static let allAgents = "*"

    public var projectRoot: String
    public var agentId: String

    public init(projectRoot: String, agentId: String) {
        self.projectRoot = projectRoot
        self.agentId = agentId
    }
}

/// One link of `memoryLinks`.
public struct MemoryLinkRow: Codable, Sendable, Equatable {
    public var id: String
    public var members: [MemoryLinkMemberRow]
    /// The notebook's files.
    public var notebook: [MemoryFileRow]
    public var createdAt: Int64

    public init(
        id: String, members: [MemoryLinkMemberRow], notebook: [MemoryFileRow] = [],
        createdAt: Int64
    ) {
        self.id = id
        self.members = members
        self.notebook = notebook
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey { case id, members, notebook, createdAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        members = try c.decodeIfPresent([MemoryLinkMemberRow].self, forKey: .members) ?? []
        notebook = try c.decodeIfPresent([MemoryFileRow].self, forKey: .notebook) ?? []
        createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        guard MemoryLinkID(rawValue: id) != nil, members.count <= MemoryLimits.maxMembers,
            notebook.count <= MemoryLimits.maxFilesPerRow,
            notebook.allSatisfy({ MemoryLimits.isNotebookFileName($0.path) })
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .id, in: c, debugDescription: "The memory link is not valid.")
        }
    }
}

/// `memoryLinks(MemoryLinksRequest) -> MemoryLinksReply`.
public struct MemoryLinksRequest: Codable, Sendable, Equatable {
    public init() {}
    public func validate() throws(AviaryError) {}
}

public struct MemoryLinksReply: Codable, Sendable, Equatable {
    public var links: [MemoryLinkRow]

    public init(links: [MemoryLinkRow]) {
        self.links = links
    }

    private enum CodingKeys: String, CodingKey { case links }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        links = try c.decodeIfPresent([MemoryLinkRow].self, forKey: .links) ?? []
        guard links.count <= MemoryLimits.maxLinks else {
            throw DecodingError.dataCorruptedError(
                forKey: .links, in: c, debugDescription: "Too many memory links.")
        }
    }
}

/// `setMemoryLink(SetMemoryLinkRequest) -> MemoryLinkDone`. Makes a link (`linkId` nil),
/// changes its members, or deletes it (`members` empty).
public struct SetMemoryLinkRequest: Codable, Sendable, Equatable {
    public var linkId: String?
    public var members: [MemoryLinkMemberRow]
    /// A link that joins more than one project needs its own confirmation that names every
    /// project it joins (design C72): the project folders the person confirmed.
    public var confirmedProjects: [String]

    public init(
        linkId: String? = nil, members: [MemoryLinkMemberRow], confirmedProjects: [String] = []
    ) {
        self.linkId = linkId
        self.members = members
        self.confirmedProjects = confirmedProjects
    }

    public func validate() throws(AviaryError) {
        if let linkId, MemoryLinkID(rawValue: linkId) == nil { throw MemoryLimits.notValid }
        if members.isEmpty, linkId == nil { throw MemoryLimits.notValid }
        guard members.count != 1, members.count <= MemoryLimits.maxMembers,
            Set(members).count == members.count,
            members.allSatisfy({ MemoryLimits.isMemberAgent($0.agentId) }),
            confirmedProjects.count <= MemoryLimits.maxMembers
        else { throw MemoryLimits.notValid }
        for member in members { try MemoryLimits.checkProjectRoot(member.projectRoot) }
        let projects = Set(members.map(\.projectRoot))
        if projects.count > 1, Set(confirmedProjects) != projects {
            throw AviaryError(
                .shareRefused,
                message:
                    "A link between projects shares memory between them. Confirm every project it names."
            )
        }
    }
}

public struct MemoryLinkDone: Codable, Sendable, Equatable {
    /// The link's id; nil when it was deleted.
    public var linkId: String?

    public init(linkId: String?) {
        self.linkId = linkId
    }
}

/// The state of a proposal.
public enum MemoryProposalStateName: String, Codable, Sendable, Equatable, CaseIterable {
    case open, approved, discarded
}

/// One proposal of `memoryProposals`.
public struct MemoryProposalRow: Codable, Sendable, Equatable {
    public var id: String
    public var linkId: String
    public var runId: String
    public var projectRoot: String
    public var agentId: String
    /// The notebook file it changes.
    public var path: String
    /// The notebook file now, for the diff; empty when it does not exist. Cut at the bound.
    public var currentText: String
    /// The text the run offers. Cut at the bound.
    public var text: String
    /// The sha256 (hex) of the full offered text and of the notebook file it was made against.
    /// `decideMemoryProposal` sends both back, so a change since they were shown is refused.
    public var textHash: String
    public var baseHash: String
    /// True when the text holds a string that looks like a token; an approval then needs
    /// `confirmTokenLike`.
    public var tokenLike: Bool
    /// Nil when the reply names a state this build does not know.
    public var state: MemoryProposalStateName?
    public var createdAt: Int64

    public init(
        id: String, linkId: String, runId: String, projectRoot: String, agentId: String,
        path: String, currentText: String, text: String, textHash: String, baseHash: String,
        tokenLike: Bool, state: MemoryProposalStateName?, createdAt: Int64
    ) {
        self.id = id
        self.linkId = linkId
        self.runId = runId
        self.projectRoot = projectRoot
        self.agentId = agentId
        self.path = path
        self.currentText = currentText
        self.text = text
        self.textHash = textHash
        self.baseHash = baseHash
        self.tokenLike = tokenLike
        self.state = state
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, linkId, runId, projectRoot, agentId, path, currentText, text, textHash, baseHash,
            tokenLike, state, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        linkId = try c.decode(String.self, forKey: .linkId)
        runId = try c.decodeIfPresent(String.self, forKey: .runId) ?? ""
        projectRoot = try c.decodeIfPresent(String.self, forKey: .projectRoot) ?? ""
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId) ?? ""
        path = try c.decode(String.self, forKey: .path)
        currentText = try c.decodeIfPresent(String.self, forKey: .currentText) ?? ""
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        textHash = try c.decodeIfPresent(String.self, forKey: .textHash) ?? ""
        baseHash = try c.decodeIfPresent(String.self, forKey: .baseHash) ?? ""
        tokenLike = try c.decodeIfPresent(Bool.self, forKey: .tokenLike) ?? false
        state = try c.decodeIfPresent(String.self, forKey: .state)
            .flatMap(MemoryProposalStateName.init(rawValue:))
        createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        guard MemoryProposalID(rawValue: id) != nil, MemoryLinkID(rawValue: linkId) != nil,
            MemoryLimits.isNotebookFileName(path),
            text.utf8.count <= MemoryLimits.maxTextBytes,
            currentText.utf8.count <= MemoryLimits.maxTextBytes
        else {
            throw DecodingError.dataCorruptedError(
                forKey: .id, in: c, debugDescription: "The memory proposal is not valid.")
        }
    }
}

/// `memoryProposals(MemoryProposalsRequest) -> MemoryProposalsReply`.
public struct MemoryProposalsRequest: Codable, Sendable, Equatable {
    /// One link only, or every link when nil.
    public var linkId: String?
    /// True to list decided proposals too, for Undo.
    public var includeDecided: Bool

    public init(linkId: String? = nil, includeDecided: Bool = false) {
        self.linkId = linkId
        self.includeDecided = includeDecided
    }

    public func validate() throws(AviaryError) {
        if let linkId, MemoryLinkID(rawValue: linkId) == nil { throw MemoryLimits.notValid }
    }
}

public struct MemoryProposalsReply: Codable, Sendable, Equatable {
    public var proposals: [MemoryProposalRow]

    public init(proposals: [MemoryProposalRow]) {
        self.proposals = proposals
    }

    private enum CodingKeys: String, CodingKey { case proposals }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        proposals = try c.decodeIfPresent([MemoryProposalRow].self, forKey: .proposals) ?? []
        guard proposals.count <= MemoryLimits.maxProposals else {
            throw DecodingError.dataCorruptedError(
                forKey: .proposals, in: c, debugDescription: "Too many memory proposals.")
        }
    }
}

/// What a person decides about a proposal.
public enum MemoryProposalDecision: String, Codable, Sendable, Equatable, CaseIterable {
    /// Writes the offered text to the notebook file.
    case approve
    /// Leaves the notebook as it is.
    case discard
    /// Takes back an approval or a discard: the notebook file returns to what it was, and the
    /// proposal is open again.
    case undo
}

/// `decideMemoryProposal(DecideMemoryProposalRequest) -> MemoryProposalDone`.
public struct DecideMemoryProposalRequest: Codable, Sendable, Equatable {
    public var proposalId: String
    public var decision: MemoryProposalDecision
    /// The `textHash` and `baseHash` the person saw. An approval of a proposal or a notebook
    /// that changed since is refused.
    public var textHash: String
    public var baseHash: String
    /// The second confirmation of a token-like proposal.
    public var confirmTokenLike: Bool

    public init(
        proposalId: String, decision: MemoryProposalDecision, textHash: String,
        baseHash: String, confirmTokenLike: Bool = false
    ) {
        self.proposalId = proposalId
        self.decision = decision
        self.textHash = textHash
        self.baseHash = baseHash
        self.confirmTokenLike = confirmTokenLike
    }

    public func validate() throws(AviaryError) {
        guard MemoryProposalID(rawValue: proposalId) != nil, textHash.utf8.count <= 64,
            baseHash.utf8.count <= 64
        else { throw MemoryLimits.notValid }
    }
}

public struct MemoryProposalDone: Codable, Sendable, Equatable {
    public var state: MemoryProposalStateName?

    public init(state: MemoryProposalStateName?) {
        self.state = state
    }

    private enum CodingKeys: String, CodingKey { case state }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decodeIfPresent(String.self, forKey: .state)
            .flatMap(MemoryProposalStateName.init(rawValue:))
    }
}
