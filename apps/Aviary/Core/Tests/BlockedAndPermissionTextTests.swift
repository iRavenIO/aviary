import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

// Amendments C65 and C66: the Blocked option and the two permission facts of the panel.

@MainActor @Suite struct BlockedAndPermissionTextTests {
    @Test func thePickerOffersBlockedWithTheAgentsName() {
        #expect(SessionSettingsText.networkModes == [.allowlist, .open, .blocked])
        #expect(
            SessionSettingsText.networkModeOption(.blocked, agent: "Claude Code")
                == "Blocked: only Claude Code's own service")
        #expect(
            SessionSettingsText.networkModeOption(.blocked, agent: nil)
                == "Blocked: only the agent's own service")
        #expect(
            SessionSettingsText.networkModeOption(.open, agent: "Codex")
                == "Open, with a block list")
        #expect(SessionSettingsText.networkMode(.blocked) == "Blocked")
        #expect(SessionSettingsText.agentName(id: "claude-code") == "Claude Code")
        #expect(SessionSettingsText.agentName(id: "something-else") == nil)
        #expect(!SessionSettingsText.networkConfirmation(for: .blocked).isEmpty)
    }

    @Test func thePanelNamesTheStartAndTheNextStart() {
        let both = SessionSettingsModel.permissionFacts(started: .skip, next: .ask)
        #expect(
            both
                == "Started with: Allow all\nNext start: Ask each time\n"
                + SessionSettingsText.permissionsShiftTab)
        // An old run has no recorded start mode: only the next start shows.
        let old = SessionSettingsModel.permissionFacts(started: nil, next: .skip)
        #expect(!old.contains("Started with"))
        #expect(old.hasPrefix("Next start: Allow all"))
        for text in [both, old] { #expect(!text.contains("\u{2014}")) }
    }
}
