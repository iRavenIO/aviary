import AppKit
import AviaryDesignSystem
import OSLog
import SwiftUI
import Testing

/// SwiftUI logs "Accessing FocusState's value outside of the body of a View" when it draws a view
/// that is in no window. These tests count the message for a view with a focus state.
@MainActor @Suite(.serialized) struct DesignFrameFocusRenderTests {
    private struct Tabs: View {
        @State private var selection = "Terminal"
        var body: some View {
            PillTabBar(
                tabs: ["Terminal", "Changes", "Timeline"].map {
                    PillTab(id: $0, title: $0, symbol: "circle")
                }, selection: $selection)
        }
    }

    private static func messages(since start: Date) throws -> Int {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        return try store.getEntries(at: store.position(date: start))
            .filter { $0.composedMessage.contains("FocusState") && $0.date >= start }.count
    }

    /// No await between the two readings but the window's own, and the suite prints both, so a
    /// log full of the message from other suites can be told from this one.
    @Test func aRealWindowDoesNotSayIt() throws {
        let beforePicture = Date()
        try ShellRenderTests.render(
            Tabs(), name: "frame-focus-probe", scheme: .light, width: 480, height: 60)
        let inPicture = try Self.messages(since: beforePicture)

        let beforeWindow = Date()
        let window = DesignFrameRenderTests.window(
            Tabs(), size: CGSize(width: 480, height: 60), scheme: .light)
        window.orderFrontRegardless()
        for _ in 0..<10 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let inWindow = try Self.messages(since: beforeWindow)
        window.orderOut(nil)
        window.contentView = nil
        print("FRAME focus messages: picture \(inPicture), window \(inWindow)")
        #expect(inWindow == 0)
    }
}
