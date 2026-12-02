import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct RunInfoRowsTests {
    private func rows(_ run: RunSummary, duration: String? = nil) -> [RunInfoRow] {
        RunInfoRows.rows(
            for: run, agentName: "Claude Code", stateWord: "Running", changeText: "No changes",
            duration: duration)
    }

    @Test func queuedRunHasOnlyKnownFields() {
        let run = RunSummary(
            id: "r1", projectId: "p", agentId: "claude-code", state: .queued, cwd: "/w",
            profile: "default")
        let keys = rows(run).map(\.key)
        #expect(
            keys == [
                "Run ID", "Agent", "Project", "Working directory", "Status", "Changes", "Profile",
            ])
    }

    @Test func finishedRunShowsTimesDurationExitCodeAndFolder() {
        var run = RunSummary(
            id: "r1", projectId: "p", agentId: "claude-code", state: .completed, exitCode: 3,
            startedAt: 40_000_000, endedAt: 50_000_000, cwd: "/w", profile: "default",
            outputFolder: "/o")
        run.notes = ["a", "b"]
        let r = rows(run, duration: "10 s")
        #expect(r.first { $0.key == "Duration" }?.value == "10 s")
        #expect(r.first { $0.key == "Exit code" }?.value == "3")
        #expect(r.first { $0.key == "Output folder" }?.monospaced == true)
        #expect(r.first { $0.key == "Notes" }?.value == "a\nb")
        #expect(r.contains { $0.key == "Started" } && r.contains { $0.key == "Ended" })
    }

    @Test func liveRunDurationAndEnding() {
        let run = RunSummary(
            id: "r1", projectId: "p", agentId: "x", state: .running, startedAt: 1_000_000,
            cwd: "/w", profile: "d", ending: true)
        let r = rows(run, duration: "5 s")
        #expect(r.first { $0.key == "Duration" }?.value == "5 s (running)")
        #expect(r.first { $0.key == "Status" }?.value == "Running (ending)")
        #expect(!r.contains { $0.key == "Exit code" })
    }

    @Test func changeTextIsPassedThrough() {
        let run = RunSummary(
            id: "r1", projectId: "p", agentId: "x", state: .completed, cwd: "/", profile: "d")
        #expect(rows(run).first { $0.key == "Changes" }?.value == "No changes")
    }
}
