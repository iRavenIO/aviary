import Foundation
import XCTest

@testable import AviaryKit

/// Protocol 35 (design C72, task K3): the memory calls.
final class MemoryTypesTests: XCTestCase {
    private let link = "mlink_01JABCDEFGHJKMNPQRSTVWXYZ0"
    private let proposal = "mprop_01JABCDEFGHJKMNPQRSTVWXYZ0"

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try XPCEnvelope.decode(T.self, from: Data(json.utf8))
    }

    private func refused(_ body: () throws -> Void) {
        XCTAssertThrowsError(try body())
    }

    func testRepliesRoundTrip() throws {
        let overview = MemoryOverviewReply(rows: [
            MemoryAgentRow(
                projectRoot: "/work/p", projectName: "p", agentId: "claude-code",
                files: [
                    MemoryFileRow(path: ".claude/projects/-work-p/memory/MEMORY.md", sizeBytes: 12)
                ],
                savedAt: 5, linkIds: [link])
        ])
        XCTAssertEqual(
            try XPCEnvelope.decode(MemoryOverviewReply.self, from: XPCEnvelope.encode(overview)),
            overview)
        let proposals = MemoryProposalsReply(proposals: [
            MemoryProposalRow(
                id: proposal, linkId: link, runId: "run_x", projectRoot: "/work/p",
                agentId: "claude-code", path: "notes.md", currentText: "a", text: "b",
                textHash: "h", baseHash: "", tokenLike: true, state: .open, createdAt: 3)
        ])
        XCTAssertEqual(
            try XPCEnvelope.decode(MemoryProposalsReply.self, from: XPCEnvelope.encode(proposals)),
            proposals)
    }

    /// A reply with fields left out still decodes; an unknown state reads as absent.
    func testAnOldReplyDecodes() throws {
        XCTAssertEqual(try decode(MemoryOverviewReply.self, "{}").rows, [])
        let row = try decode(
            MemoryOverviewReply.self,
            #"{"rows": [{"projectRoot": "/p", "agentId": "codex"}]}"#
        ).rows[0]
        XCTAssertEqual(row.files, [])
        XCTAssertNil(row.savedAt)
        let read = try decode(
            MemoryProposalsReply.self,
            #"{"proposals": [{"id": "\#(proposal)", "linkId": "\#(link)", "path": "a.md", "state": "merged"}]}"#
        )
        XCTAssertNil(read.proposals[0].state)
        XCTAssertNil(try decode(MemoryProposalDone.self, #"{"state": "later"}"#).state)
        XCTAssertEqual(try decode(MemoryFileReply.self, "{}").text, "")
    }

    /// Limits: too many rows, a path with `..`, a notebook name that is a path, a text over
    /// the bound: refused when decoded.
    func testRepliesOverTheLimitsAreRefused() throws {
        let rows = Array(
            repeating: #"{"projectRoot": "/p", "agentId": "codex"}"#,
            count: MemoryLimits.maxRows + 1
        ).joined(separator: ",")
        refused { _ = try decode(MemoryOverviewReply.self, #"{"rows": [\#(rows)]}"#) }
        refused {
            _ = try decode(
                MemoryOverviewReply.self,
                #"{"rows": [{"projectRoot": "/p", "agentId": "codex", "files": [{"path": "../x", "sizeBytes": 1}]}]}"#
            )
        }
        refused {
            _ = try decode(
                MemoryProposalsReply.self,
                #"{"proposals": [{"id": "\#(proposal)", "linkId": "\#(link)", "path": "../a.md"}]}"#
            )
        }
        let long = String(repeating: "a", count: MemoryLimits.maxTextBytes + 1)
        refused { _ = try decode(MemoryFileReply.self, #"{"text": "\#(long)"}"#) }
    }

    func testRequestsAreChecked() throws {
        try ReadMemoryFileRequest(
            projectRoot: "/p", agentId: "claude-code", path: ".claude/CLAUDE.md"
        )
        .validate()
        try ReadMemoryFileRequest(linkId: link, path: "notes.md").validate()
        for path in ["../x", "/etc/passwd", "a//b", "a/./b", "a\u{1B}b", ""] {
            refused {
                try ReadMemoryFileRequest(projectRoot: "/p", agentId: "claude-code", path: path)
                    .validate()
            }
        }
        for name in ["../a.md", "a/b.md", ".a.md", "a.txt", "a b.md"] {
            refused { try ReadMemoryFileRequest(linkId: link, path: name).validate() }
        }
        var both = ReadMemoryFileRequest(linkId: link, path: "notes.md")
        both.projectRoot = "/p"
        refused { try both.validate() }
        refused { try ReadMemoryFileRequest(linkId: "x", path: "notes.md").validate() }
        refused {
            try DecideMemoryProposalRequest(
                proposalId: "nope", decision: .approve, textHash: "", baseHash: ""
            ).validate()
        }
    }

    /// A link between projects needs every project confirmed; one member is not a link.
    func testACrossProjectLinkNeedsItsConfirmation() throws {
        let members = [
            MemoryLinkMemberRow(projectRoot: "/a", agentId: "claude-code"),
            MemoryLinkMemberRow(projectRoot: "/b", agentId: "*"),
        ]
        XCTAssertThrowsError(try SetMemoryLinkRequest(members: members).validate()) {
            XCTAssertEqual(($0 as? AviaryError)?.code, .shareRefused)
        }
        refused { try SetMemoryLinkRequest(members: members, confirmedProjects: ["/a"]).validate() }
        try SetMemoryLinkRequest(members: members, confirmedProjects: ["/b", "/a"]).validate()
        refused { try SetMemoryLinkRequest(members: [members[0]]).validate() }
        refused { try SetMemoryLinkRequest(members: [members[0], members[0]]).validate() }
        refused {
            try SetMemoryLinkRequest(members: [
                members[0], MemoryLinkMemberRow(projectRoot: "/a", agentId: "../x"),
            ]).validate()
        }
        refused { try SetMemoryLinkRequest(members: []).validate() }
        try SetMemoryLinkRequest(linkId: link, members: []).validate()
        // Two agents of one project need no confirmation.
        try SetMemoryLinkRequest(members: [
            members[0], MemoryLinkMemberRow(projectRoot: "/a", agentId: "codex"),
        ]).validate()
    }
}
