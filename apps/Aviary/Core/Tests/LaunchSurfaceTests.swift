import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct LaunchSurfaceTests {
    private func surface(_ event: LaunchEvent, before: Bool = true, finished: Bool = true)
        -> LaunchSurface
    {
        LaunchRule.surface(for: event, launchedBefore: before, setupFinished: finished)
    }

    @Test func aNormalLaunchShowsThePanelNotTheWindow() {
        #expect(surface(.launch) == .panel)
    }

    @Test func theFirstLaunchOpensSetup() {
        #expect(surface(.launch, before: false, finished: false) == .setup)
        // Even when the values say finished, the very first launch shows Setup.
        #expect(surface(.launch, before: false, finished: true) == .setup)
    }

    @Test func aLaunchWithSetupNotFinishedOpensSetup() {
        #expect(surface(.launch, before: true, finished: false) == .setup)
    }

    @Test func aDockClickWhileRunningShowsThePanel() {
        for before in [true, false] {
            for finished in [true, false] {
                #expect(surface(.reopen, before: before, finished: finished) == .panel)
            }
        }
    }

    @Test func aRequestThatNamesAPageOpensTheWindow() {
        #expect(surface(.request(targetsPage: true)) == .window)
        #expect(surface(.request(targetsPage: false)) == .panel)
        #expect(surface(.notification) == .window)
        #expect(surface(.notification, before: false, finished: false) == .window)
    }

    @Test func atLaunchReadsTheKeptValues() throws {
        let name = "aviary.test.launch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(LaunchRule.atLaunch(defaults: defaults) == .setup)
        defaults.set(true, forKey: LaunchRule.launchedBeforeKey)
        #expect(LaunchRule.atLaunch(defaults: defaults) == .setup)
        defaults.set(true, forKey: SetupModel.hideAtLaunchKey)
        #expect(LaunchRule.atLaunch(defaults: defaults) == .panel)
        defaults.set(false, forKey: SetupModel.hideAtLaunchKey)
        defaults.set(true, forKey: SetupModel.finishedKey)
        #expect(LaunchRule.atLaunch(defaults: defaults) == .panel)
    }

    @Test func installLocation() {
        #expect(InstallLocation.needsMove(bundlePath: "/Volumes/Aviary/Aviary.app"))
        #expect(
            InstallLocation.needsMove(
                bundlePath: "/private/var/folders/x/AppTranslocation/1234/d/Aviary.app"))
        #expect(!InstallLocation.needsMove(bundlePath: "/Applications/Aviary.app"))
        #expect(!InstallLocation.needsMove(bundlePath: "/Users/a/Applications/Aviary.app"))
        #expect(!InstallLocation.needsMove(bundlePath: "/Volumes/Disk/Applications/Aviary.app"))
        // A build in a source tree is not a disk image.
        #expect(!InstallLocation.needsMove(bundlePath: "/Users/a/src/.build/Debug/Aviary.app"))
    }

    // MARK: The base image picker (B3)

    private let claude = SetupAgent(
        id: "claude-code", title: "Claude Code", slots: ["anthropic"], version: "2.1.332")
    private let codex = SetupAgent(
        id: "codex", title: "Codex", slots: ["openai"], version: "0.174.0")

    @Test func thePickerPreselectsTheRecommendedBase() {
        let none = BaseImageChoice.choices(agents: [codex, claude], recommendedId: nil)
        #expect(none.map(\.id) == ["codex", "claude-code"])
        #expect(none.filter(\.recommended).map(\.id) == ["claude-code"])
        #expect(BaseImageChoice.defaultId(none) == "claude-code")
        #expect(none[1].detail == "Linux with Claude Code 2.1.332 installed.")
        let chosen = BaseImageChoice.choices(agents: [codex, claude], recommendedId: "codex")
        #expect(BaseImageChoice.defaultId(chosen) == "codex")
        #expect(chosen.filter(\.recommended).count == 1)
        // An unknown id falls back to the catalog's default agent, then to the first.
        #expect(
            BaseImageChoice.defaultId(
                BaseImageChoice.choices(agents: [codex, claude], recommendedId: "gone"))
                == "claude-code")
        #expect(
            BaseImageChoice.defaultId(BaseImageChoice.choices(agents: [codex], recommendedId: nil))
                == "codex")
        #expect(BaseImageChoice.defaultId([]) == nil)
    }

    // MARK: The command step's installer output

    @Test func theInstallerPlanIsReadFromItsOutput() {
        let output = """
            Would write /h/.aviary/bin/claude:
                #!/bin/sh
                exec "/w" run -i --agent claude-code -- "$@"
            Would write /h/.zshrc:
                # >>> aviary >>>
                export PATH="$HOME/.aviary/bin:$PATH"
                # <<< aviary <<<
            Nothing was written. Run again with --yes to write.
            """
        let changes = CommandSetup.parse(output)
        #expect(changes.map(\.path) == ["/h/.aviary/bin/claude", "/h/.zshrc"])
        #expect(changes[1].lines.count == 3)
        #expect(changes[1].lines[0] == "# >>> aviary >>>")
    }

    @Test func theShellAndItsStartupFile() {
        #expect(CommandSetup.shell(environment: ["SHELL": "/bin/bash"]) == "bash")
        #expect(CommandSetup.shell(environment: ["SHELL": "/opt/homebrew/bin/fish"]) == "fish")
        #expect(CommandSetup.shell(environment: ["SHELL": "/bin/tcsh"]) == "zsh")
        #expect(CommandSetup.shell(environment: [:]) == "zsh")
        #expect(CommandSetup.startupFile(shell: "zsh") == ".zshrc")
        #expect(CommandSetup.startupFile(shell: "bash") == ".bash_profile")
        #expect(CommandSetup.startupFile(shell: "fish") == ".config/fish/config.fish")
    }

    // MARK: The panel's words (B1)

    @Test func panelWords() {
        #expect(PanelSummary.review(count: 0) == "Nothing to review")
        #expect(PanelSummary.review(count: 1) == "1 change")
        #expect(PanelSummary.review(count: 3) == "3 changes")
        #expect(PanelSummary.disk(freeBytes: nil) == "Unknown")
        #expect(
            PanelSummary.baseImage(state: .missing, isBuilding: false, buildLines: 0, error: nil)
                .value == "Missing")
        #expect(
            PanelSummary.baseImage(state: .current, isBuilding: true, buildLines: 4, error: nil)
                == ("Building", "4 log lines so far"))
        #expect(
            PanelSummary.baseImage(state: .current, isBuilding: false, buildLines: 0, error: nil)
                .value == "Ready")
        #expect(
            PanelSummary.baseImage(state: nil, isBuilding: false, buildLines: 0, error: "No disk.")
                == ("Build failed", "No disk."))
        let slot = CredentialSummary(
            slot: "openai", label: "x", kind: .header, header: "authorization",
            formatPrefix: "Bearer ", hosts: ["api.openai.com"], placeholderPrefix: "p",
            hasSecret: true, createdAt: 0)
        #expect(
            PanelSummary.agents([claude, codex], stored: [slot])
                == ["Claude Code: not signed in", "Codex: signed in"])
        #expect(PanelSummary.agents([codex], stored: nil) == ["Codex: not checked yet"])
    }
}
