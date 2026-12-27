import Testing

@testable import AviaryDesignSystem

/// The pure parts of the charts and of the log: what a row says, the selection of the lanes with
/// the keyboard, the labels that fit, the places of the map in order and the words of a meter.
@Suite struct LogPartsTests {
    private func row(
        badge: String = "TOOL", isError: Bool = false, isRunning: Bool = false,
        trust: TrustGlyph = .hostObserved, duration: String? = nil
    ) -> TimelineRowContent {
        TimelineRowContent(
            id: 1, time: "10:15:32", badgeType: badge, badgeWord: badge, summary: "Bash ls",
            isError: isError, isRunning: isRunning, trust: trust, durationText: duration)
    }

    // MARK: Timeline row

    @Test func aRowSaysEverythingItShows() {
        #expect(
            TimelineRow.spoken(row(trust: .agentReported, duration: "1.2 s"))
                == "10:15:32, tool, Bash ls, took 1.2 s. Reported by the agent")
        #expect(TimelineRow.spoken(row(isRunning: true)) == "10:15:32, tool, Bash ls, running")
        #expect(TimelineRow.spoken(row(isError: true)) == "10:15:32, tool, error, Bash ls")
    }

    @Test func anErrorIsNeverOnlyAColour() {
        #expect(row(isError: true).showsErrorIcon)
        #expect(!row().showsErrorIcon)
        // The badge itself is the word of the alarm.
        #expect(!row(badge: "BLOCKED", isError: true).showsErrorIcon)
    }

    @Test func everySourceHasAnIconAndWords() {
        for trust in TrustGlyph.allCases {
            #expect(!trust.rowSymbol.isEmpty && !trust.rowWords.isEmpty && !trust.rowHelp.isEmpty)
        }
        #expect(TrustGlyph.guestReportedWhileRoot.rowWords != TrustGlyph.guestReported.rowWords)
        // Only what the Mac saw is said to be seen by the Mac, and each source has its own icon.
        #expect(TrustGlyph.hostObserved.rowHelp == "Seen by the Mac")
        for trust in TrustGlyph.allCases where trust != .hostObserved {
            #expect(!trust.rowWords.contains("Mac") && !trust.rowHelp.contains("Mac"))
        }
        #expect(TrustGlyph.agentReported.rowWords == "Told by the agent")
        #expect(Set(TrustGlyph.allCases.map(\.rowSymbol)).count == TrustGlyph.allCases.count)
        #expect(TrustGlyph.agentSentHostSeen.rowWords != TrustGlyph.hostObserved.rowWords)
    }

    // MARK: Lanes

    @Test func arrowKeysSelectMoveAndExtend() throws {
        let first = try #require(
            SwimlaneSelection.moved(nil, forward: true, extend: false, duration: 100))
        #expect(first == 0...10)
        let last = SwimlaneSelection.moved(nil, forward: false, extend: false, duration: 100)
        #expect(last == 90...100)
        #expect(
            SwimlaneSelection.moved(first, forward: true, extend: false, duration: 100) == 5...15)
        #expect(
            SwimlaneSelection.moved(first, forward: true, extend: true, duration: 100) == 0...15)
        #expect(
            SwimlaneSelection.moved(first, forward: false, extend: true, duration: 100) == 0...5)
        // It keeps its length at the ends and never gets shorter than one step.
        #expect(
            SwimlaneSelection.moved(first, forward: false, extend: false, duration: 100) == 0...10)
        #expect(
            SwimlaneSelection.moved(90...100, forward: true, extend: false, duration: 100)
                == 90...100)
        #expect(
            SwimlaneSelection.moved(0...5, forward: false, extend: true, duration: 100) == 0...5)
        #expect(SwimlaneSelection.moved(nil, forward: true, extend: false, duration: 0) == nil)
        // A selection left over from a longer run stays inside.
        #expect(
            SwimlaneSelection.moved(150...300, forward: true, extend: true, duration: 100)
                == 100...100)
    }

    @Test func theSelectionIsSpoken() {
        #expect(SwimlaneSelection.spoken(nil, duration: 100) == "Nothing selected")
        #expect(
            SwimlaneSelection.spoken(20...40, duration: 100)
                == "Selected: 20 to 40 percent of the time shown")
    }

    @Test func labelsKeepTheirDistance() {
        #expect(SwimlaneSelection.shownLabels(at: [], room: 50).isEmpty)
        #expect(SwimlaneSelection.shownLabels(at: [0, 20, 60, 70, 130], room: 50) == [0, 2, 4])
        #expect(
            SwimlaneSelection.shownLabels(at: [0, 60, 100], room: 50, keepsLast: true) == [0, 2])
        #expect(SwimlaneSelection.shownLabels(at: [0, 20], room: 50, keepsLast: true) == [0])
    }

    /// A label stands right of its line; without the room there it goes away.
    @Test func aLabelNeverLeavesItsLine() {
        #expect(SwimlaneSelection.shownLabels(at: [0, 60, 130], room: 50, end: 180) == [0, 1, 2])
        #expect(SwimlaneSelection.shownLabels(at: [0, 60, 131], room: 50, end: 180) == [0, 1])
    }

    @MainActor @Test func aNumberStandsForTheTimeOfItsMarks() {
        let tool = SwimlaneItem.type(named: "TOOL")
        let items = [
            SwimlaneItem(id: 1, type: tool, start: 10, end: 12),
            SwimlaneItem(id: 2, type: tool, start: 14, end: 20),
            SwimlaneItem(id: 3, type: tool, start: 40),
        ]
        func span(_ ids: [Int]) -> ClosedRange<Double>? {
            SwimlaneStrip.span(SwimlaneCluster(ids: ids, middle: 0), of: items)
        }
        #expect(span([1, 2]) == 10...20)
        // One mark, or marks of one moment, have no time to look into.
        #expect(span([1]) == nil && span([3]) == nil)
    }

    @Test func marksThatWouldTouchAreOneMarkWithANumber() {
        func middles(_ values: [Double]) -> [SwimlaneCluster] {
            SwimlaneCluster.of(values.enumerated().map { (id: $0.offset, middle: $0.element) })
        }
        #expect(middles([]).isEmpty)
        #expect(middles([8, 24, 40]).map(\.ids) == [[0], [1], [2]])
        #expect(middles([8, 23, 40]).map(\.ids) == [[0, 1], [2]])
        // In any order, and never nearer than 16 pt.
        #expect(middles([40, 8, 9, 10]).map(\.ids) == [[1, 2, 3], [0]])
        let many = middles((0..<400).map { Double($0) * 3 })
        #expect(many.reduce(0) { $0 + $1.ids.count } == 400)
        for (left, right) in zip(many, many.dropFirst()) {
            #expect(right.middle - left.middle >= SwimlaneMetrics.markWidth)
        }
        #expect(SwimlaneCluster.width(count: 1) == 16)
        #expect(SwimlaneCluster.width(count: 120) > 16)
        #expect(SwimlaneCluster.words(["Read"]) == "Read")
        #expect(SwimlaneCluster.words(["Read", "Write", "Read"]) == "3 marks: 2 Read, 1 Write")
    }

    @Test func aLaneSaysWhatItHolds() {
        let items = (0..<3).map {
            SwimlaneItem(id: $0, type: SwimlaneItem.type(named: "TOOL"), start: 0)
        }
        let read = SwimlaneMarkStyle(symbol: "eye", name: "Read")
        #expect(SwimlaneLaneSpec(name: "Files", style: .files, items: []).spoken == nil)
        #expect(
            SwimlaneLaneSpec(name: "Files", style: .files, items: items).spoken
                == "Files: 3 marks")
        #expect(
            SwimlaneLaneSpec(
                name: "Files", style: .files, items: items, markStyles: [0: read, 1: read, 2: read]
            ).spoken == "Files: 3 Read")
    }

    @MainActor @Test func aFailureIsTallerThanTheOthers() {
        let ok = SwimlaneItem(id: 1, type: SwimlaneItem.type(named: "TOOL"), start: 0)
        let failed = SwimlaneItem(
            id: 2, type: SwimlaneItem.type(named: "TOOL"), start: 0, failed: true)
        let blocked = SwimlaneItem(id: 3, type: SwimlaneItem.type(named: "BLOCKED"), start: 0)
        #expect(SwimlaneStrip.height(failed) > SwimlaneStrip.height(ok))
        #expect(SwimlaneStrip.height(blocked) == SwimlaneStrip.height(failed))
    }

    // MARK: Map

    @Test func arrowKeysGoFromPlaceToPlace() {
        func dot(_ id: String, _ longitude: Double) -> WorldMapDot {
            WorldMapDot(
                id: id, longitude: longitude, latitude: 0, weight: 1, hasBlocked: false, label: id)
        }
        let dots = [dot("JP", 138), dot("US", -98), dot("DE", 10)]
        #expect(WorldMapGeometry.next(after: nil, forward: true, dots: dots) == "US")
        #expect(WorldMapGeometry.next(after: "US", forward: true, dots: dots) == "DE")
        #expect(WorldMapGeometry.next(after: "JP", forward: true, dots: dots) == "US")
        #expect(WorldMapGeometry.next(after: "US", forward: false, dots: dots) == "JP")
        #expect(WorldMapGeometry.next(after: "gone", forward: false, dots: dots) == "JP")
        #expect(WorldMapGeometry.next(after: nil, forward: true, dots: []) == nil)
    }

    // MARK: Panel and meters

    @Test func anEffortWithoutANameSaysItsStep() {
        #expect(EffortBar.words(level: 2, count: 5, label: nil) == "Level 3 of 5")
        #expect(EffortBar.words(level: 2, count: 5, label: "High") == "High")
    }

    @Test func aPathIsTheFullValueAndASentenceIsNot() {
        let path = "/Users/someone/Sites/shop"
        #expect(
            EnvironmentGroup.full(
                EnvironmentRow(key: "Folder", value: "shop", detail: path, help: path)) == path)
        #expect(
            EnvironmentGroup.full(
                EnvironmentRow(key: "Branch", value: "main", help: "The branch.")) == nil)
        #expect(PanelValueRow.joined(["shop", path, path, nil], by: ", ") == "shop, \(path)")
    }

    @Test func jsonKeysDifferFromValuesWithoutColour() {
        let text = JSONText.attributed("{\"a\": \"b\", \"n\": 1}")
        let fonts = text.runs.map { (String(text[$0.range].characters), $0.font != nil) }
        #expect(fonts.contains { $0.0 == "\"a\"" && $0.1 })
        #expect(fonts.contains { $0.0.contains("\"b\"") && !$0.1 })
        #expect(String(text.characters) == "{\"a\": \"b\", \"n\": 1}")
    }
}
