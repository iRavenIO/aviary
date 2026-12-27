import AviaryKit
import Foundation
import Observation

/// The six memory calls of the Memory page (protocol 35). Tests use a
/// fake.
public protocol MemoryClient: Sendable {
    func memoryOverview(_ request: MemoryOverviewRequest) async throws -> MemoryOverviewReply
    func readMemoryFile(_ request: ReadMemoryFileRequest) async throws -> MemoryFileReply
    func memoryLinks(_ request: MemoryLinksRequest) async throws -> MemoryLinksReply
    func setMemoryLink(_ request: SetMemoryLinkRequest) async throws -> MemoryLinkDone
    func memoryProposals(_ request: MemoryProposalsRequest) async throws -> MemoryProposalsReply
    func decideMemoryProposal(_ request: DecideMemoryProposalRequest) async throws
        -> MemoryProposalDone
}

/// One project and agent with its memory files. The text of a file is written by an agent and
/// is shown as plain text only.
public struct MemoryAgentLine: Identifiable, Equatable, Sendable {
    public var id: String { projectRoot + "\u{0}" + agentId }
    public let projectRoot: String
    public let projectName: String
    public let agentId: String
    public let files: [MemoryFileRow]
    /// "Saved 6 Dec 2026 at 10:00", or "No saved state yet."
    public let savedText: String
    public let linkIds: [String]
    /// The daemon's notes on this pair: a state it could not read, files it left out.
    public let notes: [String]

    public var member: MemoryLinkMemberRow {
        MemoryLinkMemberRow(projectRoot: projectRoot, agentId: agentId)
    }
}

/// The agents of one project, in the daemon's order.
public struct MemoryProjectGroup: Identifiable, Equatable, Sendable {
    public var id: String { projectRoot }
    public let projectRoot: String
    public let projectName: String
    public let agents: [MemoryAgentLine]

    /// The member that stands for every agent of the project, also agents that never ran here.
    public var everyAgent: MemoryLinkMemberRow {
        MemoryLinkMemberRow(projectRoot: projectRoot, agentId: MemoryLinkMemberRow.allAgents)
    }
}

/// One link: its members in plain words and its notebook's files.
public struct MemoryLinkLine: Identifiable, Equatable, Sendable {
    public let id: String
    public let members: [MemoryLinkMemberRow]
    /// "claude-code in web", "Every agent in api", one per member.
    public let memberTexts: [String]
    public let notebook: [MemoryFileRow]
    /// The project folders the link joins, in member order.
    public var projects: [String] { MemoryPageModel.projects(of: members) }
}

/// One line of the diff of a proposal.
public struct MemoryDiffLine: Equatable, Sendable {
    public enum Kind: String, Sendable { case same, added, removed }
    public let kind: Kind
    public let text: String
}

/// One proposal: where it comes from, the notebook file it changes, the diff, and the hashes of
/// what the person sees, sent back with a decision.
public struct MemoryProposalLine: Identifiable, Equatable, Sendable {
    public var id: String { row.id }
    public let row: MemoryProposalRow
    /// "From run run_1 of claude-code in web."
    public let originText: String
    public let diff: [MemoryDiffLine]

    /// "Open", "Accepted", "Refused" or "Not known".
    public var stateText: String {
        switch row.state {
        case .open: "Open"
        case .approved: "Accepted"
        case .discarded: "Refused"
        case nil: "Not known"
        }
    }

    public var tokenText: String? {
        row.tokenLike
            ? "This text looks like it holds a token or key. Accepting it needs a second confirmation."
            : nil
    }
}

/// A file shown in full: an agent's memory file or a notebook file.
public struct MemoryPreview: Equatable, Sendable {
    public let title: String
    public let path: String
    public let text: String
    public let sizeText: String
    public let truncated: Bool
}

/// A link between projects waiting for the person to confirm each project it names.
public struct PendingMemoryLink: Equatable, Sendable {
    public let linkId: String?
    public let members: [MemoryLinkMemberRow]
    /// The project folders, in member order, each with its name.
    public let projects: [String]
    public let projectNames: [String: String]
    public var confirmed: Set<String> = []

    public var allConfirmed: Bool { Set(projects) == confirmed }
}

/// The Memory page: per project and agent the memory files
/// read from the sealed state, the links between projects with their notebooks, and the
/// proposals an ended run offers to a notebook. Nothing enters a notebook without an accept,
/// and an accept sends the hashes of the text the person saw. It holds no view code.
@MainActor @Observable
public final class MemoryPageModel {
    public private(set) var groups: [MemoryProjectGroup] = []
    /// The notes that name no listed project and agent.
    public private(set) var generalNotes: [String] = []
    public private(set) var links: [MemoryLinkLine] = []
    /// Open proposals, oldest first.
    public private(set) var openProposals: [MemoryProposalLine] = []
    /// Accepted and refused proposals, for Undo.
    public private(set) var decidedProposals: [MemoryProposalLine] = []
    public private(set) var isLoading = false
    public private(set) var hasLoaded = false
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "MemoryPageModel") }
    }
    /// The plain sentence after an accept was refused because the proposal or its notebook
    /// changed since it was shown.
    public private(set) var staleText: String?
    /// The proposal or link being saved.
    public private(set) var busyId: String?
    /// The proposal whose token-like text waits for the second confirmation.
    public private(set) var tokenConfirmId: String?
    public private(set) var preview: MemoryPreview?
    /// The members chosen for a new link, or for the link being changed.
    public private(set) var selection: [MemoryLinkMemberRow] = []
    /// The link whose members are being changed; nil for a new link.
    public private(set) var editingLinkId: String?
    public var pendingLink: PendingMemoryLink?

    @ObservationIgnored private let client: (any MemoryClient)?
    @ObservationIgnored private var generation = 0

    public static let staleSentence =
        "This proposal or its notebook changed since it was shown, so nothing was written. "
        + "The list was loaded again: look at the proposal once more."
    public static let tooFewMembers = "A link needs at least two members."

    /// The name of an agent for people; the catalogue of the app knows it.
    @ObservationIgnored private let agentName: (String) -> String

    public init(
        client: (any MemoryClient)?, agentName: @escaping (String) -> String = { $0 }
    ) {
        self.client = client
        self.agentName = agentName
    }

    /// True when there is no memory row, no link and no proposal.
    public var isEmpty: Bool {
        groups.isEmpty && links.isEmpty && openProposals.isEmpty && decidedProposals.isEmpty
    }

    public var isEditingLink: Bool { !selection.isEmpty || editingLinkId != nil }

    // MARK: Loading

    public func refresh() async {
        guard let client else {
            errorText = "Aviary's background service is not connected."
            hasLoaded = true
            return
        }
        generation += 1
        let mine = generation
        isLoading = true
        defer { if mine == generation { isLoading = false } }
        do {
            let overview = try await client.memoryOverview(MemoryOverviewRequest())
            let linkReply = try await client.memoryLinks(MemoryLinksRequest())
            let proposalReply = try await client.memoryProposals(
                MemoryProposalsRequest(includeDecided: true))
            guard mine == generation else { return }
            apply(overview, linkReply, proposalReply)
            errorText = nil
        } catch {
            guard mine == generation else { return }
            groups = []
            generalNotes = []
            links = []
            openProposals = []
            decidedProposals = []
            errorText = AppModel.describe(error)
        }
        hasLoaded = true
    }

    /// Reads one memory file of `line` and shows it.
    public func open(_ file: MemoryFileRow, of line: MemoryAgentLine) async {
        await show(
            ReadMemoryFileRequest(
                projectRoot: line.projectRoot, agentId: line.agentId, path: file.path),
            title: "\(agentName(line.agentId)) in \(line.projectName)")
    }

    /// Reads one notebook file of `link` and shows it.
    public func open(_ file: MemoryFileRow, of link: MemoryLinkLine) async {
        await show(
            ReadMemoryFileRequest(linkId: link.id, path: file.path), title: "Shared notebook")
    }

    public func closePreview() { preview = nil }

    private func show(_ request: ReadMemoryFileRequest, title: String) async {
        guard let client else { return }
        do {
            let reply = try await client.readMemoryFile(request)
            preview = MemoryPreview(
                title: title, path: request.path, text: reply.text,
                sizeText: Self.size(reply.sizeBytes), truncated: reply.truncated)
        } catch {
            errorText = AppModel.describe(error)
        }
    }

    // MARK: Links

    public func isSelected(_ member: MemoryLinkMemberRow) -> Bool { selection.contains(member) }

    /// Adds `member` to the link being made or changed, or takes it out.
    public func toggle(_ member: MemoryLinkMemberRow) {
        if let index = selection.firstIndex(of: member) {
            selection.remove(at: index)
        } else if selection.count < MemoryLimits.maxMembers {
            selection.append(member)
        }
        pendingLink = nil
    }

    /// Starts changing the members of `link`.
    public func edit(_ link: MemoryLinkLine) {
        editingLinkId = link.id
        selection = link.members
        pendingLink = nil
    }

    public func cancelLinkEdit() {
        editingLinkId = nil
        selection = []
        pendingLink = nil
    }

    /// Saves the chosen members as a new link or as the members of the link being changed. A
    /// link that joins more than one project waits in `pendingLink` until the person confirms
    /// each project.
    public func saveLink() async {
        await save(linkId: editingLinkId, members: selection)
    }

    /// Takes `member` out of `link`. A link keeps at least two members.
    public func remove(_ member: MemoryLinkMemberRow, from link: MemoryLinkLine) async {
        await save(linkId: link.id, members: link.members.filter { $0 != member })
    }

    /// Ticks or clears the confirmation of one project of the pending link.
    public func confirm(project root: String, _ on: Bool) {
        guard var pending = pendingLink, pending.projects.contains(root) else { return }
        if on { pending.confirmed.insert(root) } else { pending.confirmed.remove(root) }
        pendingLink = pending
    }

    /// Sends the pending link once every project it names is confirmed.
    public func sendPendingLink() async {
        guard let pending = pendingLink, pending.allConfirmed else { return }
        await send(
            SetMemoryLinkRequest(
                linkId: pending.linkId, members: pending.members,
                confirmedProjects: pending.projects))
    }

    /// Deletes `link` and its notebook.
    public func removeLink(_ link: MemoryLinkLine) async {
        await send(SetMemoryLinkRequest(linkId: link.id, members: []))
    }

    private func save(linkId: String?, members: [MemoryLinkMemberRow]) async {
        guard members.count >= 2 else {
            errorText = Self.tooFewMembers
            return
        }
        let projects = Self.projects(of: members)
        if projects.count > 1 {
            pendingLink = PendingMemoryLink(
                linkId: linkId, members: members, projects: projects,
                projectNames: Dictionary(
                    projects.map { ($0, projectName(of: $0)) }, uniquingKeysWith: { a, _ in a }))
            return
        }
        await send(SetMemoryLinkRequest(linkId: linkId, members: members))
    }

    private func send(_ request: SetMemoryLinkRequest) async {
        guard let client, busyId == nil else { return }
        busyId = request.linkId ?? "new-link"
        defer { busyId = nil }
        do {
            _ = try await client.setMemoryLink(request)
        } catch {
            errorText = AppModel.describe(error)
            return
        }
        cancelLinkEdit()
        await refresh()
    }

    // MARK: Proposals

    /// Accepts `line` with the hashes of the text shown. A token-like text first asks for the
    /// second confirmation; call again with `confirmTokenLike` true. A refusal because the
    /// proposal or its notebook changed shows `staleSentence` and loads the list again.
    public func accept(_ line: MemoryProposalLine, confirmTokenLike: Bool = false) async {
        if line.row.tokenLike && !confirmTokenLike {
            tokenConfirmId = line.id
            return
        }
        await decide(line, .approve, confirmTokenLike: confirmTokenLike)
    }

    public func cancelTokenConfirm() { tokenConfirmId = nil }

    /// Refuses `line`: the notebook stays as it is.
    public func refuse(_ line: MemoryProposalLine) async {
        await decide(line, .discard, confirmTokenLike: false)
    }

    /// Takes back an accept or a refusal: the proposal is open again.
    public func undo(_ line: MemoryProposalLine) async {
        await decide(line, .undo, confirmTokenLike: false)
    }

    private func decide(
        _ line: MemoryProposalLine, _ decision: MemoryProposalDecision, confirmTokenLike: Bool
    ) async {
        guard let client, busyId == nil else { return }
        busyId = line.id
        tokenConfirmId = nil
        staleText = nil
        defer { busyId = nil }
        do {
            _ = try await client.decideMemoryProposal(
                DecideMemoryProposalRequest(
                    proposalId: line.row.id, decision: decision, textHash: line.row.textHash,
                    baseHash: line.row.baseHash, confirmTokenLike: confirmTokenLike))
        } catch let error as AviaryError where error.code == .conflict {
            busyId = nil
            await refresh()
            staleText = Self.staleSentence
            return
        } catch {
            errorText = AppModel.describe(error)
            return
        }
        busyId = nil
        await refresh()
    }

    // MARK: Building the rows

    private func apply(
        _ overview: MemoryOverviewReply, _ linkReply: MemoryLinksReply,
        _ proposalReply: MemoryProposalsReply
    ) {
        var left = overview.notes
        var built: [MemoryProjectGroup] = []
        var order: [String] = []
        var byProject: [String: [MemoryAgentRow]] = [:]
        for row in overview.rows {
            if byProject[row.projectRoot] == nil { order.append(row.projectRoot) }
            byProject[row.projectRoot, default: []].append(row)
        }
        for root in order {
            let rows = byProject[root] ?? []
            let agents = rows.map { row in
                let key = "of \(row.agentId) in \(row.projectName)"
                let mine = left.filter { $0.contains(key) }
                left.removeAll { $0.contains(key) }
                return MemoryAgentLine(
                    projectRoot: row.projectRoot, projectName: Self.name(row), agentId: row.agentId,
                    files: row.files, savedText: Self.saved(row.savedAt), linkIds: row.linkIds,
                    notes: mine)
            }
            built.append(
                MemoryProjectGroup(
                    projectRoot: root, projectName: agents.first?.projectName ?? root,
                    agents: agents))
        }
        groups = built
        generalNotes = left
        links = linkReply.links.map { link in
            MemoryLinkLine(
                id: link.id, members: link.members,
                memberTexts: link.members.map(memberText), notebook: link.notebook)
        }
        let lines = proposalReply.proposals.sorted { $0.createdAt < $1.createdAt }.map { row in
            MemoryProposalLine(
                row: row,
                originText:
                    "From run \(row.runId) of \(agentName(row.agentId)) in \(projectName(of: row.projectRoot)).",
                diff: Self.diff(old: row.currentText, new: row.text))
        }
        openProposals = lines.filter { $0.row.state == .open }
        decidedProposals = lines.filter { $0.row.state != .open }
    }

    /// "claude-code in web" or "Every agent in web".
    public func memberText(_ member: MemoryLinkMemberRow) -> String {
        let who =
            member.agentId == MemoryLinkMemberRow.allAgents
            ? "Every agent" : agentName(member.agentId)
        return "\(who) in \(projectName(of: member.projectRoot))"
    }

    /// The name the overview gives the project, or the folder's last part.
    public func projectName(of root: String) -> String {
        groups.first { $0.projectRoot == root }?.projectName
            ?? URL(fileURLWithPath: root).lastPathComponent
    }

    nonisolated static func name(_ row: MemoryAgentRow) -> String {
        row.projectName.isEmpty
            ? URL(fileURLWithPath: row.projectRoot).lastPathComponent : row.projectName
    }

    /// The project folders of `members`, each once, in member order.
    nonisolated public static func projects(of members: [MemoryLinkMemberRow]) -> [String] {
        var seen = Set<String>()
        return members.map(\.projectRoot).filter { seen.insert($0).inserted }
    }

    nonisolated public static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    nonisolated static func saved(_ micros: Int64?) -> String {
        guard let micros else { return "No saved state yet." }
        let date = Date(timeIntervalSince1970: Double(micros) / 1_000_000)
        return "Saved " + date.formatted(date: .abbreviated, time: .shortened)
    }

    /// The lines of `new` against `old`: removed lines, added lines and lines both have, in
    /// order.
    nonisolated public static func diff(old: String, new: String) -> [MemoryDiffLine] {
        let a = lines(old)
        let b = lines(new)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in b.difference(from: a) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var out: [MemoryDiffLine] = []
        var i = 0
        var j = 0
        while i < a.count || j < b.count {
            if i < a.count, removed.contains(i) {
                out.append(MemoryDiffLine(kind: .removed, text: a[i]))
                i += 1
            } else if j < b.count, inserted.contains(j) {
                out.append(MemoryDiffLine(kind: .added, text: b[j]))
                j += 1
            } else if i < a.count, j < b.count {
                out.append(MemoryDiffLine(kind: .same, text: b[j]))
                i += 1
                j += 1
            } else {
                break
            }
        }
        return out
    }

    nonisolated private static func lines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var parts = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if parts.last == "" { parts.removeLast() }
        return parts
    }
}
