import Foundation
import Testing

/// The runs list has no button of any kind (ruling E38). A hosted view does not show its buttons
/// to the accessibility tree in a test, so this test reads the source of the list: the code from
/// the start of `RunListRow` to the end of `RunListRow` must hold no Button, no Menu and no context menu. A click
/// on the row is the one way in.
@Suite struct RunListRowTests {
    private static func listSource() throws -> String {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<2 { url.deleteLastPathComponent() }
        url.deleteLastPathComponent()
        url.appendPathComponent("Features/Runs/RunsPage.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let start = try #require(text.range(of: "/// One row of the runs list (ruling E38)"))
        let end = try #require(text.range(of: "/// Turns a `RunSummary` into what `RunRow` shows."))
        return String(text[start.lowerBound..<end.lowerBound])
    }

    @Test func theListHoldsNoButtonMenuOrContextMenu() throws {
        let source = try Self.listSource()
        #expect(source.contains("struct RunListRow"))
        for word in ["Button", "Menu {", "Menu(", "contextMenu", "Toggle", "Link"] {
            #expect(!source.contains(word), "the runs list holds \(word)")
        }
    }

    @Test func aClickIsTheOnlyWayIn() throws {
        let source = try Self.listSource()
        #expect(source.contains(".onTapGesture(perform: onOpen)"))
    }
}
