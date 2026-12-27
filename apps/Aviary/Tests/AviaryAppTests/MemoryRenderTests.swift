import AviaryAppCore
import AviaryDesignSystem
import AviaryKit
import Foundation
import SwiftUI
import Testing

/// Answers the memory calls with fixed replies and takes every change.
final class FixedMemoryClient: MemoryClient, @unchecked Sendable {
    let overview: MemoryOverviewReply
    let links: MemoryLinksReply
    let proposals: MemoryProposalsReply

    init(
        overview: MemoryOverviewReply, links: MemoryLinksReply = MemoryLinksReply(links: []),
        proposals: MemoryProposalsReply = MemoryProposalsReply(proposals: [])
    ) {
        self.overview = overview
        self.links = links
        self.proposals = proposals
    }

    func memoryOverview(_ request: MemoryOverviewRequest) async throws -> MemoryOverviewReply {
        overview
    }
    func readMemoryFile(_ request: ReadMemoryFileRequest) async throws -> MemoryFileReply {
        MemoryFileReply(
            text: "# Notes\n[a link](https://example.com) **bold** stays plain.\n",
            sizeBytes: 60, truncated: false)
    }
    func memoryLinks(_ request: MemoryLinksRequest) async throws -> MemoryLinksReply { links }
    func setMemoryLink(_ request: SetMemoryLinkRequest) async throws -> MemoryLinkDone {
        MemoryLinkDone(linkId: nil)
    }
    func memoryProposals(_ request: MemoryProposalsRequest) async throws -> MemoryProposalsReply {
        proposals
    }
    func decideMemoryProposal(_ request: DecideMemoryProposalRequest) async throws
        -> MemoryProposalDone
    {
        MemoryProposalDone(state: .approved)
    }
}

/// Renders the Memory page in both colour schemes to `.build/render/`:
/// a proposal with its diff and token warning, a link, the projects with their agents, the
/// confirmation of a link between projects, a file shown as plain text, and the empty page.
@MainActor @Suite struct MemoryRenderTests {
    static let web = "/Users/x/web"
    static let api = "/Users/x/api"
    static let linkId = MemoryLinkID(ulid: ULID(value: 1)).rawValue

    static func client() -> FixedMemoryClient {
        FixedMemoryClient(
            overview: MemoryOverviewReply(
                rows: [
                    MemoryAgentRow(
                        projectRoot: web, projectName: "web", agentId: "claude-code",
                        files: [
                            MemoryFileRow(
                                path: ".claude/projects/-work/memory/MEMORY.md", sizeBytes: 2_048)
                        ], savedAt: 1_765_000_000_000_000, linkIds: [linkId]),
                    MemoryAgentRow(
                        projectRoot: web, projectName: "web", agentId: "codex", files: []),
                    MemoryAgentRow(
                        projectRoot: api, projectName: "api", agentId: "claude-code", files: []),
                ],
                notes: [
                    "2 memory files of codex in web are not listed: their path has a control "
                        + "character or there are too many."
                ]),
            links: MemoryLinksReply(links: [
                MemoryLinkRow(
                    id: linkId,
                    members: [
                        MemoryLinkMemberRow(projectRoot: web, agentId: "claude-code"),
                        MemoryLinkMemberRow(projectRoot: api, agentId: "*"),
                    ], notebook: [MemoryFileRow(path: "notes.md", sizeBytes: 40)], createdAt: 1)
            ]),
            proposals: MemoryProposalsReply(proposals: [
                MemoryProposalRow(
                    id: MemoryProposalID(ulid: ULID(value: 2)).rawValue, linkId: linkId,
                    runId: "run_01", projectRoot: web, agentId: "claude-code", path: "notes.md",
                    currentText: "Use pnpm.\nTests run with make test.\n",
                    text: "Use pnpm.\nTests run with make check.\n[click](https://e.com)\n",
                    textHash: "t", baseHash: "b", tokenLike: true, state: .open, createdAt: 2),
                MemoryProposalRow(
                    id: MemoryProposalID(ulid: ULID(value: 3)).rawValue, linkId: linkId,
                    runId: "run_00", projectRoot: api, agentId: "codex", path: "api.md",
                    currentText: "", text: "x", textHash: "t", baseHash: "b", tokenLike: false,
                    state: .discarded, createdAt: 1),
            ]))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func full(scheme: ColorScheme) async throws {
        let model = MemoryPageModel(
            client: Self.client(), agentName: RunsRowMapper.agentName)
        await model.refresh()
        await model.accept(model.openProposals[0])
        let line = model.groups[0].agents[0]
        await model.open(line.files[0], of: line)
        model.toggle(line.member)
        model.toggle(model.groups[1].everyAgent)
        await model.saveLink()
        model.confirm(project: Self.web, true)
        #expect(model.pendingLink?.allConfirmed == false)
        #expect(model.tokenConfirmId != nil)
        #expect(model.links[0].memberTexts.first == "Claude Code in web")
        try ShellRenderTests.render(
            MemoryPage(model: model), name: "memory-full", scheme: scheme, width: 1040,
            height: 1900)
        try D3PagesRenderTests.everyWidth(MemoryPage(model: model), "memory", scheme, height: 2100)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func empty(scheme: ColorScheme) async throws {
        let model = MemoryPageModel(
            client: FixedMemoryClient(overview: MemoryOverviewReply(rows: [])))
        await model.refresh()
        #expect(model.isEmpty)
        try ShellRenderTests.render(
            MemoryPage(model: model), name: "memory-empty", scheme: scheme, width: 1040,
            height: 700)
        try D3PagesRenderTests.drawStates(MemoryPage(model: model), "memory-empty", scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func failed(scheme: ColorScheme) async throws {
        let model = MemoryPageModel(client: nil)
        await model.refresh()
        try ShellRenderTests.render(
            MemoryPage(model: model), name: "memory-error", scheme: scheme, width: 1040,
            height: 700)
        try D3PagesRenderTests.drawStates(MemoryPage(model: model), "memory-failed", scheme)
        try D3PagesRenderTests.drawStates(
            MemoryPage(model: MemoryPageModel(client: nil)), "memory-loading", scheme)
    }
}
