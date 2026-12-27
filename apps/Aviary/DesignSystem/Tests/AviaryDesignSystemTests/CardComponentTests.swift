import SwiftUI
import Testing

@testable import AviaryDesignSystem

/// The logic of cards, rows, tiles and state marks. The drawing itself is checked in the render
/// images (`DesignCards*RenderTests`).
@Suite struct CardComponentTests {
    private let names = Set(Tokens.allColors.map(\.name))

    @Test func aRowIsFortyOrFiftyTwoHighAndNeverCut() {
        #expect(CardPartMetrics.rowHeight(for: 0) == 40)
        #expect(CardPartMetrics.rowHeight(for: 40) == 40)
        #expect(CardPartMetrics.rowHeight(for: 40.5) == 52)
        #expect(CardPartMetrics.rowHeight(for: 52) == 52)
        #expect(CardPartMetrics.rowHeight(for: 81) == 81)
    }

    /// Every line of the band is full, so its end is flush with the cards under it.
    @Test func theNumbersStandInFullLines() {
        let least = PageLayout.tileMinWidth
        #expect(StatTileMetrics.lines(count: 5, width: 5 * least + 4) == [5])
        #expect(StatTileMetrics.lines(count: 5, width: 5 * least + 3) == [3, 2])
        #expect(StatTileMetrics.lines(count: 5, width: 2 * least + 1) == [2, 2, 1])
        #expect(StatTileMetrics.lines(count: 3, width: 40) == [1, 1, 1])
        #expect(StatTileMetrics.lines(count: 0, width: 900).isEmpty)
        for count in 1...12 {
            for width in stride(from: 100.0, through: 2000, by: 50) {
                let lines = StatTileMetrics.lines(count: count, width: width)
                #expect(lines.reduce(0, +) == count)
                #expect((lines.max() ?? 0) - (lines.min() ?? 0) <= 1)
            }
        }
    }

    @Test func theFocusRing() {
        #expect(CardPartMetrics.focusRingWidth == 2)
        // 2 pt between the thing and its ring.
        #expect(CardPartMetrics.focusRingOutset - CardPartMetrics.focusRingWidth == 2)
    }

    @Test func aTileIsReadAsOneSentence() {
        #expect(StatTileItem("Running", value: "2").spoken == "Running, 2")
        #expect(
            StatTileItem("To review", value: "2", detail: "In 1 run", note: "3 ended").spoken
                == "To review, 2. In 1 run. 3 ended")
        #expect(StatTileItem("Running", value: "2").action == nil)
    }

    @Test @MainActor func everyStateHasAnIcon() {
        let icons = RunState.allCases.map(\.symbol)
        #expect(icons.allSatisfy { !$0.isEmpty })
        // No two states look the same without their colour.
        #expect(Set(icons + [StatusPill.blockedSymbol]).count == RunState.allCases.count + 1)
        // A check says done, so only Completed has one.
        #expect(icons.filter { $0.contains("checkmark") } == [RunState.completed.symbol])
        #expect(RunState.running.symbol == "play.circle")
        #expect(Set(ImageStatus.allCases.map(ImageStatusText.symbol)).count == 6)
    }

    @Test func everyProblemHasItsOwnIconAndAKnownColour() {
        let kinds = ProblemStateView.Kind.allCases
        #expect(Set(kinds.map(\.symbol)).count == kinds.count)
        for kind in kinds { #expect(names.contains(kind.colourToken)) }
    }

    @Test func nothingFoundNamesTheWords() {
        #expect(ProblemStateView.nothingFoundTitle("") == "Nothing found")
        #expect(ProblemStateView.nothingFoundTitle("  ") == "Nothing found")
        #expect(
            ProblemStateView.nothingFoundTitle("pay ") == "Nothing found for \u{201C}pay\u{201D}")
    }

    @Test func loadingWaitsFourHundredMilliseconds() {
        #expect(PageStateMetrics.loadingDelay == 0.4)
        #expect(EnvironmentValues().avLoadingDelay == 0.4)
        for index in -3...9 { #expect(LoadingStateView.boneWidth(index) > 0) }
    }
}
