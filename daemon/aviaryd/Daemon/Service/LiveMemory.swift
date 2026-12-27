import AviaryImages
import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Foundation

// The memory calls. The daemon reads an agent's memory from the sealed
// state without writing, keeps one notebook per link below the data folder, and changes it
// only when the person approves a proposal. Every text leaves here cleaned.

/// What the memory calls need of an agent definition.
struct MemoryAgentPlaces: Sendable {
    /// The definition's `persist` entries, `~/...`.
    var persist: [String]
    /// The memory paths, relative to the home.
    var memoryPaths: [String]
    /// The context entries of the definition that hold memory, for a read from a running VM.
    var liveEntries: [MemoryLiveEntry] = []

    static func from(_ definition: AgentDefinition) -> MemoryAgentPlaces {
        let files = (definition.context?.files ?? []).map {
            (id: $0.id, homeBased: $0.base == .home, path: $0.path)
        }
        return MemoryAgentPlaces(
            persist: definition.persist,
            memoryPaths: AgentStateMemoryReader.memoryPaths(files),
            liveEntries: (definition.context?.files ?? [])
                .filter { $0.id.split(separator: "-").contains("memory") }
                .map { MemoryLiveEntry(id: $0.id, path: $0.path) })
    }
}

/// One memory entry of an agent definition: its id and its path below its base.
struct MemoryLiveEntry: Sendable, Equatable {
    var id: String
    var path: String
}

struct LiveMemory: MemoryServing {
    let database: AviaryDatabase
    let reader: AgentStateMemoryReader
    let notebooks: MemoryNotebookStore
    let proposalStore: MemoryProposals
    /// The agents whose memory the overview lists.
    let agentIds: [String]
    /// The places of agent `id`, or nil when its definition cannot be read.
    let places: @Sendable (String) -> MemoryAgentPlaces?
    let now: @Sendable () -> EpochMicroseconds
    /// Reads files out of a running run's VM; nil reads the saved memory only.
    let live: (any RunLiveFileReading)?

    init(
        database: AviaryDatabase, dataRoot: String, agentIds: [String],
        places: @escaping @Sendable (String) -> MemoryAgentPlaces?,
        now: @escaping @Sendable () -> EpochMicroseconds,
        live: (any RunLiveFileReading)? = nil
    ) {
        self.live = live
        self.database = database
        reader = AgentStateMemoryReader(
            store: AgentStateStore(storageRoot: dataRoot), cache: AgentStateMemoryCache())
        notebooks = MemoryNotebookStore(storageRoot: dataRoot)
        proposalStore = MemoryProposals(database: database, notebooks: notebooks, now: now)
        self.agentIds = agentIds
        self.places = places
        self.now = now
    }

    // MARK: The run start

    /// The notebook copy for a run of `projectId` and `agentId`: nil when the pair is in no
    /// link. A pair in more than one link gets the oldest link's notebook, and
    /// the note says so. A failure never stops the run; it becomes the note.
    static func notebook(
        database: AviaryDatabase, notebooks: MemoryNotebookStore, projectId: String,
        agentId: String
    ) async -> (notebook: (text: String, cut: Bool)?, note: String?) {
        do {
            let links = try await database.read { db in
                try db.memoryLinks(projectId: projectId, agentId: agentId)
            }
            guard let link = links.first else { return (nil, nil) }
            let copy = try notebooks.copyText(link: link.id)
            let note =
                links.count > 1
                ? "This project and agent are in more than one memory link; the run got the "
                    + "notebook of the oldest." : nil
            return (copy, note)
        } catch {
            return (nil, "The shared memory could not be read; the run starts without it.")
        }
    }

    // MARK: The run end

    /// The most notes one offer gives a run's summary.
    static let maxOfferNotes = 3

    /// Offers the memory files of the state a run of `projectId` and `agentId` just saved to
    /// the notebooks of the pair's links, as open proposals. A pair in no link reads nothing.
    /// Never throws: a failure becomes a note, so the run's end stays as it was.
    static func offer(
        database: AviaryDatabase, reader: AgentStateMemoryReader, proposals: MemoryProposals,
        places: MemoryAgentPlaces?, runId: RunID, projectId: String, agentId: String
    ) async -> [String] {
        let failed = "The memory of this run could not be offered to its memory links."
        do {
            let links = try await database.read { db in
                try db.memoryLinks(projectId: projectId, agentId: agentId)
            }
            guard !links.isEmpty else { return [] }
            guard let places, !places.memoryPaths.isEmpty else { return [] }
            guard
                let memory = try reader.read(
                    projectID: projectId, agentID: agentId, persist: places.persist,
                    memoryPaths: places.memoryPaths)
            else { return [] }
            let offered = try await proposals.offer(run: runId, files: memory.files)
            var notes: [String] = []
            for note in offered.notes where !notes.contains(note) { notes.append(note) }
            if memory.leftOut > 0 {
                notes.append(
                    "\(memory.leftOut) memory files were not offered: their path has a control "
                        + "character or there are too many.")
            }
            if !offered.proposals.isEmpty {
                notes.append(
                    "\(offered.proposals.count) memory changes wait for review on the Memory page.")
            }
            return Array(notes.prefix(maxOfferNotes))
        } catch {
            return [failed]
        }
    }

    // MARK: Calls

    func overview(_ request: MemoryOverviewRequest) async throws(AviaryError) -> MemoryOverviewReply
    {
        let projects: [Project] = try await mapped {
            if let root = request.projectRoot {
                guard let project = try await database.read({ db in try db.project(path: root) })
                else { throw Self.unknownProject(root) }
                return [project]
            }
            return try await database.read { db in
                try db.memoryProjects(limit: MemoryLimits.maxRows)
            }
        }
        var rows: [MemoryAgentRow] = []
        var notes: [String] = []
        for project in projects {
            for agentId in agentIds where rows.count < MemoryLimits.maxRows {
                guard let places = places(agentId), !places.memoryPaths.isEmpty else { continue }
                let linkIds = try await mapped {
                    try await database.read { db in
                        try db.memoryLinks(projectId: project.id, agentId: agentId)
                    }.map(\.id.rawValue)
                }
                var memory: AgentStateMemory?
                do {
                    memory = try reader.read(
                        projectID: project.id, agentID: agentId, persist: places.persist,
                        memoryPaths: places.memoryPaths)
                } catch {
                    Self.add(
                        "The saved state of \(agentId) in \(MemoryText.clean(project.name)) "
                            + "could not be read.", to: &notes)
                }
                if let leftOut = memory?.leftOut, leftOut > 0 {
                    Self.add(
                        "\(leftOut) memory files of \(agentId) in \(MemoryText.clean(project.name)) "
                            + "are not listed: their path has a control character or there are "
                            + "too many.", to: &notes)
                }
                guard memory != nil || !linkIds.isEmpty else { continue }
                rows.append(
                    MemoryAgentRow(
                        projectRoot: project.path, projectName: MemoryText.clean(project.name),
                        agentId: agentId,
                        files: (memory?.files ?? []).map {
                            MemoryFileRow(path: $0.path, sizeBytes: Int64($0.sizeBytes))
                        },
                        savedAt: memory.map { $0.savedAt.epochMicroseconds },
                        linkIds: linkIds))
            }
        }
        return MemoryOverviewReply(rows: rows, notes: notes)
    }

    func readFile(_ request: ReadMemoryFileRequest) async throws(AviaryError) -> MemoryFileReply {
        if let raw = request.linkId {
            guard let link = MemoryLinkID(rawValue: raw) else { throw MemoryLimits.notValid }
            let text = try await mapped { () async throws -> String? in
                guard try await database.read({ db in try db.memoryLink(id: link) }) != nil else {
                    throw AviaryError(.notFound, message: "The memory link \(raw) does not exist.")
                }
                return try notebooks.read(link: link, name: request.path)
            }
            guard let text else {
                throw AviaryError(.notFound, message: "The notebook has no file \(request.path).")
            }
            let clean = MemoryText.clean(text)
            return MemoryFileReply(
                text: clean, sizeBytes: Int64(clean.utf8.count), truncated: false)
        }
        guard let root = request.projectRoot, let agentId = request.agentId,
            let places = places(agentId)
        else { throw MemoryLimits.notValid }
        let file = try await mapped { () async throws -> AgentStateMemoryFile? in
            guard let project = try await database.read({ db in try db.project(path: root) })
            else { throw Self.unknownProject(root) }
            return try reader.read(
                projectID: project.id, agentID: agentId, persist: places.persist,
                memoryPaths: places.memoryPaths, only: request.path)?.files.first
        }
        guard let file else {
            throw AviaryError(.notFound, message: "No memory file \(request.path) is saved.")
        }
        let text = MemoryText.clean(String(decoding: file.bytes, as: UTF8.self))
        return MemoryFileReply(
            text: text, sizeBytes: Int64(file.sizeBytes), truncated: file.truncated)
    }

    func links(_ request: MemoryLinksRequest) async throws(AviaryError) -> MemoryLinksReply {
        try await mapped {
            let found = try await database.read { db in
                try db.memoryLinks().prefix(MemoryLimits.maxLinks).map { link in
                    (
                        link,
                        try link.members.map { member in
                            MemoryLinkMemberRow(
                                projectRoot: try db.project(id: member.projectId)?.path
                                    ?? member.projectId,
                                agentId: member.agentId)
                        }
                    )
                }
            }
            return MemoryLinksReply(
                links: try found.map { link, members in
                    MemoryLinkRow(
                        id: link.id.rawValue, members: members,
                        notebook: try notebooks.files(link: link.id).map {
                            MemoryFileRow(path: $0.name, sizeBytes: $0.sizeBytes)
                        }, createdAt: link.createdAt)
                })
        }
    }

    func setLink(_ request: SetMemoryLinkRequest) async throws(AviaryError) -> MemoryLinkDone {
        if request.members.isEmpty {
            guard let raw = request.linkId, let id = MemoryLinkID(rawValue: raw) else {
                throw MemoryLimits.notValid
            }
            return try await mapped {
                try await database.write { db in try db.deleteMemoryLink(id: id) }
                try notebooks.removeNotebook(link: id)
                return MemoryLinkDone(linkId: nil)
            }
        }
        let id: MemoryLinkID
        if let raw = request.linkId {
            guard let given = MemoryLinkID(rawValue: raw) else { throw MemoryLimits.notValid }
            id = given
        } else {
            id = MemoryLinkID(generator: ULIDGenerator())
        }
        let createdAt = now()
        let isNew = request.linkId == nil
        try await mapped {
            try await database.write { db in
                // Security: a member names a project the daemon knows, or the link is refused.
                let members = try request.members.map { member in
                    guard let project = try db.project(path: member.projectRoot) else {
                        throw Self.unknownProject(member.projectRoot)
                    }
                    return MemoryLinkMember(projectId: project.id, agentId: member.agentId)
                }
                if isNew, try db.memoryLinks().count >= MemoryLimits.maxLinks {
                    throw AviaryError(
                        .configInvalid,
                        message: "There are \(MemoryLimits.maxLinks) memory links already.")
                }
                if !isNew, try db.memoryLink(id: id) == nil {
                    throw AviaryError(.notFound, message: "The memory link \(id) does not exist.")
                }
                try db.setMemoryLink(id: id, members: members, createdAt: createdAt)
            }
        }
        return MemoryLinkDone(linkId: id.rawValue)
    }

    func proposals(_ request: MemoryProposalsRequest) async throws(AviaryError)
        -> MemoryProposalsReply
    {
        var link: MemoryLinkID?
        if let raw = request.linkId {
            guard let given = MemoryLinkID(rawValue: raw) else { throw MemoryLimits.notValid }
            link = given
        }
        let filter = link
        return try await mapped {
            let found = try await database.read { db in
                try db.memoryProposals(
                    linkId: filter, state: request.includeDecided ? nil : .open
                ).prefix(MemoryLimits.maxProposals).map { record in
                    (record, try db.project(id: record.projectId)?.path ?? record.projectId)
                }
            }
            return MemoryProposalsReply(
                proposals: try found.map { record, root in
                    MemoryProposalRow(
                        id: record.id.rawValue, linkId: record.linkId.rawValue,
                        runId: record.runId.rawValue, projectRoot: root,
                        agentId: record.agentId, path: record.path,
                        currentText: MemoryText.clean(
                            try notebooks.read(link: record.linkId, name: record.path) ?? ""),
                        text: MemoryText.clean(record.text), textHash: record.textHash,
                        baseHash: record.baseHash, tokenLike: record.tokenLike,
                        state: MemoryProposalStateName(rawValue: record.state.rawValue),
                        createdAt: record.createdAt)
                })
        }
    }

    func decide(_ request: DecideMemoryProposalRequest) async throws(AviaryError)
        -> MemoryProposalDone
    {
        guard let id = MemoryProposalID(rawValue: request.proposalId) else {
            throw MemoryLimits.notValid
        }
        let state = try await mapped {
            try await proposalStore.decide(
                id: id, decision: request.decision, textHash: request.textHash,
                baseHash: request.baseHash, confirmTokenLike: request.confirmTokenLike)
        }
        return MemoryProposalDone(state: MemoryProposalStateName(rawValue: state.rawValue))
    }

    // MARK: Helpers

    static let moreNotes = "More notes were left out."

    /// Adds a note within the reply's bounds: a note is cut to `MemoryLimits.maxNoteBytes` at a
    /// character, and the last place says that more notes were left out.
    static func add(_ note: String, to notes: inout [String]) {
        if notes.count >= MemoryLimits.maxNotes { return }
        if notes.count == MemoryLimits.maxNotes - 1 {
            notes.append(moreNotes)
            return
        }
        var text = note
        while text.utf8.count > MemoryLimits.maxNoteBytes { text.removeLast() }
        notes.append(text)
    }

    static func unknownProject(_ root: String) -> AviaryError {
        AviaryError(.notFound, message: "Aviary knows no project at \(root).")
    }

    private func mapped<T>(_ body: () async throws -> T) async throws(AviaryError) -> T {
        do {
            return try await body()
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The memory could not be read: \(error)")
        }
    }
}
