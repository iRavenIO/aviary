import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// Settings > Browser: a fake client stands in for the daemon.
@MainActor @Suite struct BrowserSignInsModelTests {
    final class FakeClient: BrowserSignInsClient, @unchecked Sendable {
        var entries = [
            BrowserSignInEntry(scope: "run-r1", site: "run.dev", cookies: 1, passwords: 0),
            BrowserSignInEntry(
                scope: "all", site: "b.org", cookies: 2, passwords: 1, lastUsed: 100),
            BrowserSignInEntry(
                scope: "all", site: "a.com", cookies: 1, passwords: 0, lastUsed: 200),
            BrowserSignInEntry(
                scope: "project-0123456789abcdef", site: "p.io", cookies: 3, passwords: 0,
                folder: "/Users/x/Sites/aviary"),
        ]
        var keep = BrowserKeepTimes()
        var startPage = "https://iraven.io"
        var startPageCalls = 0
        var removed: [BrowserSignInsRemoveRequest] = []
        var failure: AviaryError?

        func browserSignIns(_ request: BrowserSignInsRequest) async throws -> BrowserSignInsReply {
            if let failure { throw failure }
            if let next = request.keep { keep = next }
            if let next = request.startPage {
                startPage = next
                startPageCalls += 1
            }
            return BrowserSignInsReply(entries: entries, keep: keep, startPage: startPage)
        }

        func browserSignInsRemove(_ request: BrowserSignInsRemoveRequest) async throws
            -> BrowserSignInsRemoveReply
        {
            if let failure { throw failure }
            removed.append(request)
            entries.removeAll {
                $0.scope == request.scope && (request.site == nil || $0.site == request.site)
            }
            return BrowserSignInsRemoveReply(removed: 1)
        }
    }

    @Test func groupsAreOrderedAndNamed() async {
        let model = BrowserSignInsModel(client: FakeClient())
        await model.refresh()
        #expect(
            model.groups.map(\.title) == [
                "All projects", "One project (aviary)", "One run (r1)",
            ])
        #expect(model.groups[0].sites.map(\.site) == ["a.com", "b.org"])
        #expect(model.groups[0].sites[1].summary == "2 cookies")
        #expect(model.groups[0].lastUsed == Date(timeIntervalSince1970: 200))
        #expect(model.groups[2].kind == "run")
        #expect(model.loadError == nil)
    }

    @Test func aSiteAndAScopeAreRemoved() async {
        let client = FakeClient()
        let model = BrowserSignInsModel(client: client)
        await model.refresh()
        await model.remove(scope: "all", site: "a.com")
        #expect(client.removed == [BrowserSignInsRemoveRequest(scope: "all", site: "a.com")])
        #expect(model.groups[0].sites.map(\.site) == ["b.org"])
        await model.remove(scope: "all")
        #expect(model.groups.map(\.scope) == ["project-0123456789abcdef", "run-r1"])
        #expect(model.messageTone == .success)
    }

    @Test func theTimeIsSavedPerKindAndAFailureIsShown() async {
        let client = FakeClient()
        let model = BrowserSignInsModel(client: client)
        await model.refresh()
        await model.setKeep(days: 7, project: true)
        await model.setKeep(days: 30, project: false)
        #expect(model.keep == BrowserKeepTimes(projectDays: 7, allDays: 30))
        #expect(client.keep == model.keep)
        client.failure = AviaryError(.invalidState, message: "No.")
        await model.remove(scope: "all")
        #expect(model.message == "No." && model.messageTone == .failure)
        #expect(BrowserSignInsModel.keepText(nil) == "Until removed")
        #expect(BrowserSignInsModel.keepText(30) == "30 days")
    }

    @Test func withoutADaemonTheListSaysSo() async {
        let model = BrowserSignInsModel(client: nil)
        await model.refresh()
        #expect(model.loadError != nil && model.groups.isEmpty)
    }

    /// A valid start page is saved; a page that is not http or https never reaches
    /// the daemon (negative), and empty is a blank tab.
    @Test func startPageIsCheckedBeforeSaving() async {
        let client = FakeClient()
        let model = BrowserSignInsModel(client: client)
        await model.refresh()
        #expect(model.startPage == "https://iraven.io")
        await model.setStartPage("javascript:alert(1)")
        #expect(model.startPageError != nil)
        #expect(client.startPageCalls == 0)
        await model.setStartPage("  https://example.com/  ")
        #expect(model.startPageError == nil)
        #expect(client.startPage == "https://example.com/")
        #expect(model.startPage == "https://example.com/")
        await model.setStartPage("")
        #expect(model.startPage == "")
    }
}
