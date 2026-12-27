import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// A daemon that answers the memory calls with what the test gives it and records the calls.
final class FakeMemoryClient: MemoryClient, @unchecked Sendable {
    private let lock = NSLock()
    var overview = MemoryOverviewReply(rows: [])
    var links = MemoryLinksReply(links: [])
    var proposals = MemoryProposalsReply(proposals: [])
    var file = MemoryFileReply(text: "", sizeBytes: 0, truncated: false)
    var failOverview: AviaryError?
    var decideError: AviaryError?
    var linkError: AviaryError?
    private var setCalls: [SetMemoryLinkRequest] = []
    private var decideCalls: [DecideMemoryProposalRequest] = []
    private var readCalls: [ReadMemoryFileRequest] = []
    private var overviewCount = 0

    var sets: [SetMemoryLinkRequest] { lock.withLock { setCalls } }
    var decisions: [DecideMemoryProposalRequest] { lock.withLock { decideCalls } }
    var reads: [ReadMemoryFileRequest] { lock.withLock { readCalls } }
    var overviews: Int { lock.withLock { overviewCount } }

    func memoryOverview(_ request: MemoryOverviewRequest) async throws -> MemoryOverviewReply {
        let (reply, error) = lock.withLock {
            overviewCount += 1
            return (overview, failOverview)
        }
        if let error { throw error }
        return reply
    }

    func readMemoryFile(_ request: ReadMemoryFileRequest) async throws -> MemoryFileReply {
        lock.withLock {
            readCalls.append(request)
            return file
        }
    }

    func memoryLinks(_ request: MemoryLinksRequest) async throws -> MemoryLinksReply {
        lock.withLock { links }
    }

    func setMemoryLink(_ request: SetMemoryLinkRequest) async throws -> MemoryLinkDone {
        try request.validate()
        let error: AviaryError? = lock.withLock {
            setCalls.append(request)
            return linkError
        }
        if let error { throw error }
        return MemoryLinkDone(linkId: request.members.isEmpty ? nil : Self.linkId)
    }

    func memoryProposals(_ request: MemoryProposalsRequest) async throws -> MemoryProposalsReply {
        lock.withLock { proposals }
    }

    func decideMemoryProposal(_ request: DecideMemoryProposalRequest) async throws
        -> MemoryProposalDone
    {
        let error: AviaryError? = lock.withLock {
            decideCalls.append(request)
            return decideError
        }
        if let error { throw error }
        return MemoryProposalDone(state: .approved)
    }

    static let linkId = MemoryLinkID(ulid: ULID(value: 1)).rawValue
}

@MainActor
struct MemoryPageModelTests {
    static let web = "/Users/x/web"
    static let api = "/Users/x/api"
    static let linkId = FakeMemoryClient.linkId
    static let proposalId = MemoryProposalID(ulid: ULID(value: 2)).rawValue

    static let overview = MemoryOverviewReply(
        rows: [
            MemoryAgentRow(
                projectRoot: web, projectName: "web", agentId: "claude-code",
                files: [
                    MemoryFileRow(path: ".claude/projects/-work/memory/MEMORY.md", sizeBytes: 120)
                ],
                savedAt: 1_765_000_000_000_000, linkIds: [linkId]),
            MemoryAgentRow(
                projectRoot: api, projectName: "api", agentId: "claude-code", files: []),
            MemoryAgentRow(projectRoot: web, projectName: "web", agentId: "codex", files: []),
        ],
        notes: [
            "2 memory files of codex in web are not listed: their path has a control character or there are too many.",
            "A note about nothing listed.",
        ])

    static func proposal(
        state: MemoryProposalStateName? = .open, tokenLike: Bool = false, id: String = proposalId
    ) -> MemoryProposalRow {
        MemoryProposalRow(
            id: id, linkId: linkId, runId: "run_1", projectRoot: web, agentId: "claude-code",
            path: "notes.md", currentText: "a\nb\n", text: "a\nc\n", textHash: "t1",
            baseHash: "b1", tokenLike: tokenLike, state: state, createdAt: 1)
    }

    static func client() -> FakeMemoryClient {
        let client = FakeMemoryClient()
        client.overview = overview
        client.links = MemoryLinksReply(links: [
            MemoryLinkRow(
                id: linkId,
                members: [
                    MemoryLinkMemberRow(projectRoot: web, agentId: "claude-code"),
                    MemoryLinkMemberRow(projectRoot: api, agentId: "*"),
                ], notebook: [MemoryFileRow(path: "notes.md", sizeBytes: 4)], createdAt: 1)
        ])
        client.proposals = MemoryProposalsReply(proposals: [
            proposal(),
            proposal(state: .discarded, id: MemoryProposalID(ulid: ULID(value: 3)).rawValue),
        ])
        return client
    }

    @Test func rowsAreGroupedPerProjectWithTheirNotes() async {
        let model = MemoryPageModel(client: Self.client())
        await model.refresh()
        #expect(model.groups.map(\.projectName) == ["web", "api"])
        #expect(model.groups[0].agents.map(\.agentId) == ["claude-code", "codex"])
        #expect(model.groups[0].agents[1].notes.count == 1)
        #expect(model.generalNotes == ["A note about nothing listed."])
        #expect(model.groups[0].agents[0].savedText.hasPrefix("Saved "))
        #expect(model.groups[1].agents[0].savedText == "No saved state yet.")
        #expect(model.links[0].memberTexts == ["claude-code in web", "Every agent in api"])
        #expect(model.openProposals.count == 1)
        #expect(model.decidedProposals.map(\.stateText) == ["Refused"])
        #expect(model.openProposals[0].originText == "From run run_1 of claude-code in web.")
        #expect(!model.isEmpty)
    }

    @Test func diffMarksRemovedAndAddedLines() {
        let lines = MemoryPageModel.diff(old: "a\nb\nd\n", new: "a\nc\nd\n")
        #expect(lines.map(\.kind) == [.same, .removed, .added, .same])
        #expect(lines.map(\.text) == ["a", "b", "c", "d"])
        #expect(MemoryPageModel.diff(old: "", new: "x").map(\.kind) == [.added])
    }

    @Test func acceptSendsTheHashesThatWereShown() async {
        let client = Self.client()
        let model = MemoryPageModel(client: client)
        await model.refresh()
        await model.accept(model.openProposals[0])
        let sent = client.decisions
        #expect(sent.count == 1)
        #expect(sent[0].decision == .approve)
        #expect(sent[0].textHash == "t1")
        #expect(sent[0].baseHash == "b1")
        #expect(!sent[0].confirmTokenLike)
    }

    @Test func aChangedProposalIsRefusedPlainlyAndReloaded() async {
        let client = Self.client()
        client.decideError = AviaryError(.conflict, message: "changed")
        let model = MemoryPageModel(client: client)
        await model.refresh()
        let before = client.overviews
        await model.accept(model.openProposals[0])
        #expect(model.staleText == MemoryPageModel.staleSentence)
        #expect(client.overviews == before + 1)
        #expect(model.errorText == nil)
    }

    @Test func aTokenLikeProposalNeedsASecondConfirmation() async {
        let client = Self.client()
        client.proposals = MemoryProposalsReply(proposals: [Self.proposal(tokenLike: true)])
        let model = MemoryPageModel(client: client)
        await model.refresh()
        let line = model.openProposals[0]
        #expect(line.tokenText != nil)
        await model.accept(line)
        #expect(client.decisions.isEmpty)
        #expect(model.tokenConfirmId == line.id)
        await model.accept(line, confirmTokenLike: true)
        #expect(client.decisions.map(\.confirmTokenLike) == [true])
        #expect(model.tokenConfirmId == nil)
    }

    @Test func refuseAndUndoSendTheirDecisions() async {
        let client = Self.client()
        let model = MemoryPageModel(client: client)
        await model.refresh()
        await model.refuse(model.openProposals[0])
        await model.undo(model.decidedProposals[0])
        #expect(client.decisions.map(\.decision) == [.discard, .undo])
    }

    @Test func aLinkInOneProjectIsSentAtOnce() async {
        let client = Self.client()
        let model = MemoryPageModel(client: client)
        await model.refresh()
        model.toggle(model.groups[0].agents[0].member)
        model.toggle(model.groups[0].agents[1].member)
        await model.saveLink()
        #expect(client.sets.count == 1)
        #expect(client.sets[0].linkId == nil)
        #expect(client.sets[0].confirmedProjects.isEmpty)
        #expect(model.selection.isEmpty)
    }

    @Test func aLinkBetweenProjectsWaitsForEveryProject() async {
        let client = Self.client()
        let model = MemoryPageModel(client: client)
        await model.refresh()
        model.toggle(model.groups[0].agents[0].member)
        model.toggle(model.groups[1].everyAgent)
        await model.saveLink()
        #expect(client.sets.isEmpty)
        #expect(model.pendingLink?.projects == [Self.web, Self.api])
        await model.sendPendingLink()
        #expect(client.sets.isEmpty)
        model.confirm(project: Self.web, true)
        await model.sendPendingLink()
        #expect(client.sets.isEmpty)
        model.confirm(project: Self.api, true)
        await model.sendPendingLink()
        #expect(client.sets.map(\.confirmedProjects) == [[Self.web, Self.api]])
        #expect(model.pendingLink == nil)
    }

    @Test func oneMemberIsNotALink() async {
        let client = Self.client()
        let model = MemoryPageModel(client: client)
        await model.refresh()
        model.toggle(model.groups[0].agents[0].member)
        await model.saveLink()
        #expect(model.errorText == MemoryPageModel.tooFewMembers)
        #expect(client.sets.isEmpty)
    }

    @Test func removeLinkSendsNoMembers() async {
        let client = Self.client()
        let model = MemoryPageModel(client: client)
        await model.refresh()
        await model.removeLink(model.links[0])
        #expect(client.sets.map(\.members) == [[]])
        #expect(client.sets.map(\.linkId) == [Self.linkId])
    }

    @Test func editingALinkStartsFromItsMembers() async {
        let client = Self.client()
        let model = MemoryPageModel(client: client)
        await model.refresh()
        model.edit(model.links[0])
        #expect(model.editingLinkId == Self.linkId)
        #expect(model.selection == model.links[0].members)
        model.cancelLinkEdit()
        #expect(!model.isEditingLink)
    }

    @Test func openReadsAnAgentFileOrANotebookFile() async {
        let client = Self.client()
        client.file = MemoryFileReply(text: "# [x](https://e.com)", sizeBytes: 999, truncated: true)
        let model = MemoryPageModel(client: client)
        await model.refresh()
        let line = model.groups[0].agents[0]
        await model.open(line.files[0], of: line)
        #expect(model.preview?.text == "# [x](https://e.com)")
        #expect(model.preview?.truncated == true)
        await model.open(model.links[0].notebook[0], of: model.links[0])
        #expect(client.reads.map(\.linkId) == [nil, Self.linkId])
        model.closePreview()
        #expect(model.preview == nil)
    }

    @Test func aFailureShowsTheErrorAndNoRows() async {
        let client = Self.client()
        client.failOverview = AviaryError(.internal, message: "The memory could not be read.")
        let model = MemoryPageModel(client: client)
        await model.refresh()
        #expect(model.errorText != nil)
        #expect(model.isEmpty)
        #expect(model.hasLoaded)
    }

    @Test func noClientSaysTheServiceIsAway() async {
        let model = MemoryPageModel(client: nil)
        await model.refresh()
        #expect(model.errorText == "Aviary's background service is not connected.")
    }
}
