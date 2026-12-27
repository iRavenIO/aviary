import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// The console rows of the watched tab reach the app once, are numbered, and are never
/// trace steps. In memory only.
@Suite struct RunBrowserConsoleTests {
    private static func console(_ text: String, level: BrowserConsoleLevel = .log)
        -> GuestBrowserMessage
    {
        .console(
            BrowserConsoleMessage(
                target: "A1B2", level: level, text: text, url: "https://iraven.io/app.js",
                line: 3, ts: 1_765_000_000_000))
    }

    @Test func rowsAreNumberedGivenOnceAndNeverTraceSteps() {
        let browser = RunBrowser()
        let steps =
            browser.receive(Self.console("one"), at: 1_000_000)
            + browser.receive(Self.console("two", level: .error), at: 1_000_001)
        #expect(steps.isEmpty)
        let rows = browser.takeConsole()
        #expect(rows.map(\.seq) == [1, 2])
        #expect(rows.map(\.text) == ["one", "two"])
        #expect(rows[1].level == "error")
        #expect(browser.takeConsole().isEmpty)
        _ = browser.receive(Self.console("three"), at: 1_000_002)
        #expect(browser.takeConsole().map(\.seq) == [3])
    }

    /// The daemon keeps the newest `kept` rows when the app does not poll.
    @Test func theOldestRowsGoPastTheCap() {
        let browser = RunBrowser()
        for i in 0..<(BrowserConsoleRow.kept + 5) {
            _ = browser.receive(Self.console("m\(i)"), at: 1_000_000)
        }
        let rows = browser.takeConsole()
        #expect(rows.count == BrowserConsoleRow.kept)
        #expect(rows.first?.text == "m5")
    }

    /// A control character in the page's text is removed before it reaches the app.
    @Test func textIsCleaned() {
        let browser = RunBrowser()
        _ = browser.receive(Self.console("a\u{202E}b"), at: 1_000_000)
        #expect(browser.takeConsole().first?.text == "ab")
    }
}
