import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The sign-in step "Use Aviary from Claude Desktop". A temporary home folder
/// stands in for the real `~/.ssh` and `~/.aviary`; nothing here touches either.
@MainActor @Suite struct DesktopStepModelTests {
    typealias Fixture = ClaudeDesktopModelTests

    static func step(home: String) -> DesktopStepModel {
        DesktopStepModel(
            setup: DesktopSSHSetup(home: home), client: Fixture.FakeClient(),
            executable: "/bin/sh")
    }

    static func sshConfig(_ home: String) -> String? {
        try? String(contentsOfFile: home + "/.ssh/config", encoding: .utf8)
    }

    @Test func theSwitchIsOnAndTheTextNamesTheFiles() throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let step = Self.step(home: home)
        #expect(step.wantsOn)
        #expect(!step.alreadyEnabled)
        #expect(step.detail.contains("three marked lines at the top of ~/.ssh/config"))
        #expect(step.detail.contains("~/.aviary/ssh/config"))
        #expect(step.afterLine == nil)
        #expect(
            DesktopStepModel.afterText
                == "In Claude Desktop, add an SSH connection with the host aviary.")
    }

    @Test func goingOnWritesTheMarkedLinesOnce() async throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let step = Self.step(home: home)
        step.markShown()
        await step.goOn()
        #expect(step.finished)
        #expect(step.failure == nil)
        #expect(step.afterLine == DesktopStepModel.afterText)
        let text = try #require(Self.sshConfig(home))
        #expect(text.components(separatedBy: DesktopSSHSetup.beginMarker).count == 2)
        #expect(text.contains(DesktopSSHSetup.includeLine))
        #expect(
            FileManager.default.fileExists(atPath: home + "/.aviary/ssh/config"))
    }

    @Test func alreadyEnabledChangesNothing() async throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let first = Self.step(home: home)
        first.markShown()
        await first.goOn()
        let before = Self.sshConfig(home)
        let ours = try Data(contentsOf: URL(fileURLWithPath: home + "/.aviary/ssh/config"))
        let again = Self.step(home: home)
        #expect(again.alreadyEnabled)
        #expect(again.detail == DesktopStepModel.alreadyText)
        again.markShown()
        await again.goOn()
        #expect(Self.sshConfig(home) == before)
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: home + "/.aviary/ssh/config")) == ours)
    }

    @Test func switchedOffWritesNothing() async throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let step = Self.step(home: home)
        step.markShown()
        step.wantsOn = false
        #expect(step.detail == DesktopStepModel.offText)
        await step.goOn()
        #expect(!step.finished)
        #expect(step.afterLine == nil)
        #expect(!FileManager.default.fileExists(atPath: home + "/.ssh"))
        #expect(!FileManager.default.fileExists(atPath: home + "/.aviary"))
    }

    /// Going on with the switch off does not lock it; turning it on later still writes.
    @Test func switchedOffStaysFreeToChange() async throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let step = Self.step(home: home)
        step.markShown()
        step.wantsOn = false
        await step.goOn()
        #expect(!step.finished)
        step.wantsOn = true
        await step.goOn()
        #expect(step.finished)
        #expect(Self.sshConfig(home)?.contains(DesktopSSHSetup.includeLine) == true)
    }

    @Test func disableRemovesOnlyTheMarkedLines() async throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(
            atPath: home + "/.ssh", withIntermediateDirectories: true)
        let own = "Host work\n    HostName example.com\n"
        try own.write(toFile: home + "/.ssh/config", atomically: true, encoding: .utf8)
        let step = Self.step(home: home)
        step.markShown()
        await step.goOn()
        #expect(try #require(Self.sshConfig(home)).contains(own))
        try DesktopSSHSetup(home: home).disable()
        #expect(Self.sshConfig(home) == own)
    }

    /// A step whose card was never shown writes nothing.
    @Test func nothingIsWrittenBeforeTheCardIsShown() async throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let step = Self.step(home: home)
        await step.goOn()
        #expect(!step.finished)
        #expect(!FileManager.default.fileExists(atPath: home + "/.ssh"))
    }

    @Test func aFailureIsShownAndTheStepStaysOpen() async throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = Fixture.FakeClient()
        client.keyFailure = AviaryError(.invalidState, message: "The daemon is not running.")
        let step = DesktopStepModel(
            setup: DesktopSSHSetup(home: home), client: client, executable: "/bin/sh")
        step.markShown()
        await step.goOn()
        #expect(!step.finished)
        #expect(step.failure != nil)
        #expect(!FileManager.default.fileExists(atPath: home + "/.ssh/config"))
    }

    // MARK: T20, what starts the step

    private static func way(_ state: SignInWayState = .empty) -> SignInWay {
        SignInWay(
            credential: "anthropic", id: "subscription", title: "Claude subscription",
            setup: .paste, slot: "anthropic", header: "authorization", format: "Bearer {secret}",
            hosts: ["api.anthropic.com"], state: state)
    }

    /// The window's rule: the step runs when `storeCount` rises above zero.
    private static func windowRule(
        _ credentials: CredentialsModel, _ step: DesktopStepModel
    ) async {
        if credentials.storeCount > 0 { await step.goOn() }
    }

    /// Already signed in, the agent is picked: a read of the stored sign-in writes nothing.
    @Test func aReadOfTheStoredSignInDoesNotStartTheStep() async throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = FakeCredentialsClient()
        client.waysReply = SignInWaysReply(
            ways: [Self.way(.stored)], current: "subscription")
        let credentials = CredentialsModel(client: client)
        let step = Self.step(home: home)
        step.markShown()
        await credentials.refresh()
        #expect(credentials.currentWayId == "subscription")
        #expect(credentials.storeCount == 0)
        await Self.windowRule(credentials, step)
        #expect(!FileManager.default.fileExists(atPath: home + "/.ssh"))
    }

    /// Storing a way here, with the switch on, writes the lines once.
    @Test func storingAWayStartsTheStepOnce() async throws {
        let home = try Fixture.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let client = FakeCredentialsClient()
        let credentials = CredentialsModel(client: client)
        let step = Self.step(home: home)
        step.markShown()
        credentials.openWay(Self.way())
        credentials.secret = "sk-ant-oat01-TEST"
        await credentials.save()
        #expect(credentials.storeCount == 1)
        await Self.windowRule(credentials, step)
        await Self.windowRule(credentials, step)
        let text = try #require(Self.sshConfig(home))
        #expect(text.components(separatedBy: DesktopSSHSetup.beginMarker).count == 2)
    }
}
