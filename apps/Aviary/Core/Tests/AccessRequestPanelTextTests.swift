import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The request panel and its notification (shared folder plan, W7): which request shows, the
/// "1 of N" text, the seen set and the notification categories. Pure; nothing is posted.
@MainActor
struct AccessRequestPanelTextTests {
    private static func request(
        _ id: String, raised: Int64, kind: AccessRequestKind = .host, reason: String? = nil
    ) -> AccessRequest {
        AccessRequest(
            id: id, runId: "r-1", kind: kind, target: "example.com", port: 443, reason: reason,
            source: .agent, raisedAt: EpochMicroseconds(raised))
    }

    private static let run = RunSummary(
        id: "r-1", projectId: "aviary", agentId: "claude-code", state: .running,
        cwd: "/Users/me/aviary", profile: "default")

    @Test func panelShowsTheOldestAndCounts() async {
        let client = AccessRequestModelTests.FakeClient()
        client.queue([
            Self.request("c", raised: 30), Self.request("a", raised: 10),
            Self.request("b", raised: 20),
        ])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        #expect(model.current?.id == "a")
        #expect(model.countText == "1 of 3")
        await model.answer(.deny)
        #expect(model.current?.id == "b")
        #expect(model.countText == "1 of 2")
    }

    @Test func aNotificationButtonAnswersItsOwnRequest() async {
        let client = AccessRequestModelTests.FakeClient()
        client.queue([Self.request("a", raised: 10), Self.request("b", raised: 20)])
        let model = AccessRequestModel(client: client, sleep: { _ in })
        await model.poll()
        await model.answer(.session, id: "b")
        #expect(client.answers.map(\.1) == ["b"])
        #expect(model.current?.id == "a")
        await model.answer(.deny, id: "gone")
        #expect(client.answers.count == 1)
    }

    @Test func seenSetReportsEachRequestOnce() {
        var seen = AccessSeenSet()
        let a = Self.request("a", raised: 1)
        let b = Self.request("b", raised: 2)
        #expect(seen.fresh([a]).map(\.id) == ["a"])
        #expect(seen.fresh([a]).isEmpty)
        #expect(seen.fresh([b, a]).map(\.id) == ["b"])
        // A request that left and the set forgot it comes back as new only with a new id use.
        #expect(seen.fresh([]).isEmpty)
        #expect(seen.fresh([a]).map(\.id) == ["a"])
    }

    @Test func freshComesOldestFirst() {
        var seen = AccessSeenSet()
        let list = [Self.request("z", raised: 5), Self.request("y", raised: 1)]
        #expect(seen.fresh(list).map(\.id) == ["y", "z"])
    }

    @Test func categoriesFollowTheAnswersOfTheKind() {
        let host = Self.request("h", raised: 1, kind: .host)
        let ssh = Self.request("s", raised: 1, kind: .ssh)
        let root = Self.request("r", raised: 1, kind: .root, reason: "apt-get update")
        #expect(
            AccessNotificationCategories.id(for: host) == "aviary.access.deny-once-session-project")
        #expect(AccessNotificationCategories.id(for: ssh) == "aviary.access.deny-once-session")
        // A banner never allows root.
        #expect(AccessNotificationCategories.id(for: root) == "aviary.access.deny")
        let sets = AccessNotificationCategories.allAnswerSets
        for request in [host, ssh, root] {
            #expect(sets.contains(AccessNotificationCategories.answers(for: request)))
        }
    }

    /// Desktop SSH plan, 9.4: a Desktop folder request has its own words, buttons and category.
    @Test func aDesktopFolderRequestSaysItsSentenceAndOffersAlways() {
        let folder = AccessRequest(
            id: "d", runId: "r-1", kind: .path, target: "/Users/me/Sites/app",
            reason: "Claude Desktop wants to change files in /Users/me/Sites/app",
            source: .agent, raisedAt: 1)
        let relative = AccessRequest(
            id: "p", runId: "r-1", kind: .path, target: ".envrc", source: .agent, raisedAt: 1)
        #expect(AccessRequestPanelText.isDesktopFolder(folder))
        #expect(!AccessRequestPanelText.isDesktopFolder(relative))
        #expect(
            AccessRequestPanelText.desktopFolderLine(folder)
                == "Claude Desktop wants to change files in /Users/me/Sites/app.")
        #expect(AccessRequestPanelText.desktopFolderNote == "Other folders stay read-only.")
        #expect(
            AccessRequestPanelText.notificationTitle(folder, run: Self.run)
                == "Claude Desktop wants to change files in /Users/me/Sites/app.")
        #expect(
            folder.answers.map { AccessRequestPanelText.answerTitle($0, for: folder) }
                == ["Deny", "This session", "Always"])
        // The relative path request of a Direct mount run keeps its words.
        #expect(
            relative.answers.map { AccessRequestPanelText.answerTitle($0, for: relative) }
                == ["Deny", "This session", "This project"])
        #expect(
            AccessNotificationCategories.id(for: folder)
                == AccessNotificationCategories.desktopFolderID)
        #expect(
            AccessNotificationCategories.id(for: relative) != "aviary.access.desktop-folder")
    }

    @Test func textsForTheRunAndTheRequest() {
        let host = Self.request("h", raised: 1)
        #expect(
            AccessRequestPanelText.runName(Self.run, runId: "r-1") == "Claude Code run in aviary")
        #expect(AccessRequestPanelText.agentName(Self.run) == "Claude Code")
        #expect(AccessRequestPanelText.projectPath(Self.run) == "/Users/me/aviary")
        #expect(AccessRequestPanelText.target(host) == "example.com:443")
        #expect(
            AccessRequestPanelText.notificationTitle(host, run: Self.run)
                == "Claude Code run in aviary: network host example.com:443")
    }

    @Test func missingFactsAreUnknown() {
        #expect(AccessRequestPanelText.agentName(nil) == "unknown")
        #expect(AccessRequestPanelText.projectPath(nil) == "unknown")
        #expect(AccessRequestPanelText.runName(nil, runId: "r-9") == "Run r-9")
    }

    @Test func answerTitles() {
        #expect(
            AccessAnswer.allCases.map(AccessRequestPanelText.answerTitle)
                == ["Once", "This session", "This project", "Deny"])
    }
}
