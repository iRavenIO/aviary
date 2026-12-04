import Testing

@testable import AviaryDesignSystem

/// Ruling L13: the Timeline and the Network table are newest first and follow at the top.
@Suite struct FollowAtTopTests {
    private let atTop = ScrollMetrics(offset: 0, viewport: 300, content: 900)

    @Test func theTopCountsAsFollowing() {
        #expect(ScrollFollow.isAtTop(atTop))
        #expect(ScrollFollow.isAtTop(ScrollMetrics(offset: 6, viewport: 300, content: 900)))
        #expect(!ScrollFollow.isAtTop(ScrollMetrics(offset: 120, viewport: 300, content: 900)))
        // A list shorter than its view is at the top wherever it is.
        #expect(ScrollFollow.isAtTop(ScrollMetrics(offset: 40, viewport: 300, content: 120)))
    }

    @Test func rowsInsertedAboveAListAtTheTopKeepItFollowing() {
        // The list keeps its reading place, so the offset moves down by what was inserted.
        let grown = ScrollMetrics(offset: 60, viewport: 300, content: 960)
        #expect(ScrollFollow.followsAtTop(from: atTop, to: grown))
        #expect(ScrollFollow.returnsToTop(from: atTop, to: grown, follows: true))
        // With a time range selected the list does not move by itself.
        #expect(!ScrollFollow.returnsToTop(from: atTop, to: grown, follows: false))
        // New rows shown in place at the top need no scroll.
        let inPlace = ScrollMetrics(offset: 0, viewport: 300, content: 960)
        #expect(ScrollFollow.followsAtTop(from: atTop, to: inPlace))
        #expect(!ScrollFollow.returnsToTop(from: atTop, to: inPlace, follows: true))
    }

    @Test func scrollingDownStopsFollowing() {
        let down = ScrollMetrics(offset: 200, viewport: 300, content: 900)
        #expect(!ScrollFollow.followsAtTop(from: atTop, to: down))
        #expect(!ScrollFollow.returnsToTop(from: atTop, to: down, follows: true))
        // A scroll further than the rows that arrived is the person's own.
        let both = ScrollMetrics(offset: 200, viewport: 300, content: 960)
        #expect(!ScrollFollow.followsAtTop(from: atTop, to: both))
    }

    @Test func rowsArrivingWhileScrolledDownDoNotPullTheListUp() {
        let down = ScrollMetrics(offset: 200, viewport: 300, content: 900)
        let kept = ScrollMetrics(offset: 260, viewport: 300, content: 960)
        #expect(!ScrollFollow.followsAtTop(from: down, to: kept))
        #expect(!ScrollFollow.returnsToTop(from: down, to: kept, follows: true))
        // Back at the top it follows again.
        #expect(ScrollFollow.followsAtTop(from: kept, to: atTop))
    }

    @Test func theRailShowsATimeOncePerSecond() {
        let rows: [(id: Int, time: String)] = [
            (id: 9, time: "10:15:40"), (id: 8, time: "10:15:40"), (id: 7, time: "10:15:39"),
            (id: 6, time: "10:15:40"), (id: 5, time: "10:15:40"),
        ]
        #expect(TimeRail.repeatedTimes(rows) == [8, 5])
        #expect(TimeRail.repeatedTimes([]).isEmpty)
    }
}
