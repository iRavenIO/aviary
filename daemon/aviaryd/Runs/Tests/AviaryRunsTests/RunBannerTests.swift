import AviaryKit
import AviaryWorkspace
import Foundation
import Testing

@testable import AviaryRuns

@Suite struct RunBannerTests {
    private func lines(
        _ config: FrozenRunConfig, version: Int? = 4, workspace: RunWorkspaceOutcome = .init(),
        network: RunBanner.Network = .policy
    ) -> [String] {
        RunBanner.lines(
            agent: "Claude Code", project: "my-project", imageVersion: version, config: config,
            workspace: workspace, network: network)
    }

    @Test func strictLineNamesEveryDimension() {
        let first = lines(FrozenRunConfig(allowRuleCount: 6))[0]
        #expect(
            first == "Aviary \u{25B8} Claude Code \u{00B7} my-project image v4 \u{00B7} Linux "
                + "\u{00B7} copy of project \u{00B7} user agent \u{00B7} allowlist (6 rules) "
                + "\u{00B7} changes held for review")
    }

    @Test func openNetworkLineSaysSo() {
        let first = lines(FrozenRunConfig(networkMode: .open))[0]
        #expect(first.contains("open network, monitored"))
        #expect(!first.contains("allowlist"))
    }

    @Test func m2aBannerClaimsNoPolicy() {
        let config = FrozenRunConfig(allowRuleCount: 6)
        let none = lines(config, network: .none)[0]
        #expect(none.contains("no network"))
        #expect(!none.contains("allowlist") && !none.contains("open network"))
        let relay = lines(config, network: .developmentRelay)[0]
        #expect(relay.contains("network: development relay, no policy"))
        #expect(!relay.contains("allowlist") && !relay.contains("open network"))
        let open = lines(FrozenRunConfig(networkMode: .open), network: .developmentRelay)[0]
        #expect(!open.contains("monitored"))
    }

    @Test func oneRuleIsNotPlural() {
        #expect(lines(FrozenRunConfig(allowRuleCount: 1))[0].contains("allowlist (1 rule)"))
    }

    @Test func baseImageHasNoVersion() {
        #expect(lines(FrozenRunConfig(), version: nil)[0].contains("my-project base image"))
    }

    @Test func dependencyFoldersLineIsAlwaysThere() {
        let all = lines(FrozenRunConfig())
        #expect(all.contains("Aviary \u{25B8} dependency folders start empty each run"))
        #expect(all.count == 2)
    }

    @Test func gitNoteAndExcludedFilesAreAdded() {
        let all = lines(
            FrozenRunConfig(),
            workspace: RunWorkspaceOutcome(excludedCount: 2, gitDataRemoved: true))
        #expect(all.contains { $0.contains("no git data in the workspace") })
        #expect(all.contains { $0.contains("2 secret file(s) are not in the workspace") })
    }

    @Test func durationsAreShort() {
        #expect(RunBanner.duration(seconds: 0) == "0s")
        #expect(RunBanner.duration(seconds: 45) == "45s")
        #expect(RunBanner.duration(seconds: 754) == "12m 34s")
        #expect(RunBanner.duration(seconds: 3720) == "1h 02m")
        #expect(RunBanner.duration(seconds: -5) == "0s")
    }

    @Test func resultLineNamesTheFolder() {
        let line = RunBanner.resultLine(seconds: 754, folder: "/d/runs/r/workspace")
        #expect(
            line == "Aviary \u{25B8} finished in 12m 34s \u{00B7} "
                + "changes kept in /d/runs/r/workspace")
        #expect(RunBanner.resultLine(seconds: 3, folder: nil) == "Aviary \u{25B8} finished in 3s")
    }

    @Test func aRestoredStateAddsItsLineAfterTheNotes() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        let summary = AgentStateSummary(
            fileCount: 2, totalBytes: 2_500_000, savedAt: Date(timeIntervalSince1970: 0))
        let lines = RunBanner.lines(
            agent: "Claude Code", project: "my-project", imageVersion: 1,
            config: FrozenRunConfig(configHash: "h"), workspace: RunWorkspaceOutcome(),
            network: .developmentRelay, restoredState: summary, timeZone: utc)
        #expect(lines.last == RunBanner.prefix + summary.bannerLine(timeZone: utc))
        #expect(lines.last?.hasPrefix("Aviary \u{25B8} Saved agent state restored: ") == true)
        #expect(lines.last?.hasSuffix(", saved 1970-01-01 00:00.") == true)
        let without = RunBanner.lines(
            agent: "Claude Code", project: "my-project", imageVersion: 1,
            config: FrozenRunConfig(configHash: "h"), workspace: RunWorkspaceOutcome(),
            network: .developmentRelay)
        #expect(!without.contains { $0.contains("Saved agent state") })
    }

    @Test func exitCodeOfASignalIs128PlusTheNumber() {
        #expect(RunCoordinator.exitCode(1, 0) == 1)
        #expect(RunCoordinator.exitCode(0, 15) == 143)
    }
}
