import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct TerminalEndedTextTests {
    private let home = URL(fileURLWithPath: "/Users/x")

    private func run(folder: String?) -> RunSummary {
        RunSummary(
            id: "a", projectId: "p", agentId: "x", state: .completed, cwd: "/", profile: "d",
            outputFolder: folder)
    }

    @Test func aRecordingIsNamedOnlyWhenItIsThere() {
        let ended = run(folder: "/Users/x/.aviary/runs/a/workspace/")
        #expect(
            TerminalEndedText.line(ended, home: home) { $0.hasSuffix("/runs/a/terminal.cast") }
                == "The Timeline tab shows what it did. Its terminal was recorded in "
                + "~/.aviary/runs/a/terminal.cast.")
        #expect(
            TerminalEndedText.line(ended, home: home) { _ in false }
                == "The Timeline tab shows what it did.")
        #expect(
            TerminalEndedText.line(run(folder: nil), home: home) { _ in true }
                == "The Timeline tab shows what it did.")
    }
}
