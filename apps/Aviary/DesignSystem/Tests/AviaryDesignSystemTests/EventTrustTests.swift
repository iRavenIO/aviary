import SwiftUI
import Testing

@testable import AviaryDesignSystem

@Suite struct EventTrustTests {
    @Test func fourthGlyphSaysWhatItMeans() {
        let glyph = TrustGlyph.agentSentHostSeen
        #expect(glyph.symbol != nil)
        #expect(glyph.spokenText == "Sent by the agent, seen by the host")
        #expect(!glyph.hasExclamation)
        // It is not the glyph of the other kinds.
        for other in TrustGlyph.allCases where other != glyph {
            #expect(other.symbol != glyph.symbol)
        }
        #expect(TrustGlyph.allCases.count == 5)
    }

    @Test func runAndDnsBadgesUseExistingColours() {
        #expect(BadgeWords.run == "RUN")
        #expect(BadgeWords.dns == "DNS")
        #expect(Tokens.timelineType(word: "APPLY") != nil)
        #expect(Tokens.timelineType(word: "NET") != nil)
        #expect(Tokens.timelineType(word: "RUN") == nil)
    }

    @Test func followRuleKeepsTheBottomUntilTheUserScrollsUp() {
        let atBottom = ScrollMetrics(offset: 400, viewport: 200, content: 600)
        let grown = ScrollMetrics(offset: 400, viewport: 200, content: 660)
        let scrolledUp = ScrollMetrics(offset: 100, viewport: 200, content: 660)
        #expect(ScrollFollow.isAtBottom(atBottom))
        // New rows below a list at the bottom do not end the following.
        #expect(ScrollFollow.follows(from: atBottom, to: grown))
        // The person scrolls up: not following.
        #expect(!ScrollFollow.follows(from: grown, to: scrolledUp))
        // New rows while scrolled up leave it where it is.
        let moreAbove = ScrollMetrics(offset: 100, viewport: 200, content: 700)
        #expect(!ScrollFollow.follows(from: scrolledUp, to: moreAbove))
        // Back at the bottom.
        #expect(
            ScrollFollow.follows(
                from: moreAbove, to: ScrollMetrics(offset: 500, viewport: 200, content: 700)))
        // A short list always counts as at the bottom.
        #expect(ScrollFollow.isAtBottom(ScrollMetrics(offset: 0, viewport: 300, content: 120)))
    }

    @Test func pillTextAgrees() {
        #expect(FollowingList<EmptyView>.pillText(1) == "1 new event")
        #expect(FollowingList<EmptyView>.pillText(12) == "12 new events")
        #expect(FollowingList<EmptyView>.pillText(2, noun: "requests") == "2 new requests")
    }

    @Test func networkTableHasNoProcessColumn() {
        #expect(
            NetworkTable.columnNames == [
                "Time", "Protocol", "Visibility", "Method", "Host", "Path", "Status", "Sent",
                "Received", "Duration", "Rule",
            ])
    }

    @Test func blockedRowShowsItsReason() {
        let row = NetworkRowContent(
            id: 1, time: "10:00:00", host: "evil.test", reason: "not allowed", isBlocked: true)
        #expect(row.pathCell == "not allowed")
        #expect(row.statusCell == "Blocked")
        #expect(row.fields.contains { $0.key == "Reason" && $0.value == "not allowed" })
        let open = NetworkRowContent(id: 2, time: "10:00:01", path: "/a", status: "200")
        #expect(open.pathCell == "/a" && open.statusCell == "200")
    }

    @MainActor @Test func hostAndPathShareTheFreeWidth() {
        let narrow = NetworkTable.widths(available: 0)
        let wide = NetworkTable.widths(available: 1200)
        let names = NetworkTable.columnNames
        let host = names.firstIndex(of: "Host")!
        let path = names.firstIndex(of: "Path")!
        #expect(wide[host] > narrow[host] && wide[path] > wide[host])
        // Nothing else grows, and the table fills the space exactly.
        for (i, w) in wide.enumerated() where i != host && i != path {
            #expect(w == narrow[i])
        }
        let gaps = NetworkTable.minimumWidth - narrow.reduce(0, +)
        #expect(abs(wide.reduce(0, +) + gaps - 1200) < 0.001)
    }

    @Test func errorRowWithoutStatusSaysError() {
        let row = NetworkRowContent(id: 1, time: "10:00:00", host: "h", isError: true)
        #expect(row.statusCell == "Error")
    }
}
