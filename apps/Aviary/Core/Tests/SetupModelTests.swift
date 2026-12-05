import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@Suite struct SetupModelTests {
    private func image(_ status: ImageDisplayState) -> ImageSummary {
        ImageSummary(kind: .base, agentId: "claude", version: 1, status: status)
    }

    private func slot(_ name: String, secret: Bool) -> CredentialSummary {
        CredentialSummary(
            slot: name, label: "x", kind: .header, header: "authorization",
            formatPrefix: "Bearer ", hosts: ["api.anthropic.com"], placeholderPrefix: "p",
            hasSecret: secret, createdAt: 0)
    }

    private func steps(
        service: ServiceState = .running(daemonVersion: "1", protocolVersion: 1),
        base: ImageSummary? = nil, creds: [CredentialSummary]? = nil, linked: Bool = false,
        text: String? = "cmd", failed: Bool = false
    ) -> [SetupStep] {
        SetupModel.steps(
            service: service, baseImage: base, credentials: creds, commandLinked: linked,
            commandText: text, credentialCheckFailed: failed)
    }

    private func open(_ rows: [SetupStep], hide: Bool = false, handled: Bool = false) -> Bool {
        SetupModel.shouldOpenAtLaunch(steps: rows, hideAtLaunch: hide, alreadyHandled: handled)
    }

    @Test func failedCredentialCheckIsACouldNotCheckState() {
        let row = steps(creds: nil, failed: true)[2]
        #expect(!row.done)
        #expect(row.couldNotCheck)
        #expect(row.sentence.hasPrefix("Could not check"))
        // A stored credential from an earlier good answer still counts.
        let kept = steps(creds: [slot("anthropic", secret: true)], failed: true)[2]
        #expect(kept.done)
        #expect(!kept.couldNotCheck)
        #expect(!steps(creds: nil)[2].couldNotCheck)
    }

    @Test func launchOpensForAnyOfTheThreeSteps() {
        #expect(open(steps(base: image(.ready), creds: [slot("anthropic", secret: true)])) == false)
        #expect(open(steps(base: nil, creds: [slot("anthropic", secret: true)])))
        #expect(open(steps(base: image(.ready), creds: [])))
        #expect(
            open(
                steps(
                    service: .starting, base: image(.ready),
                    creds: [slot("anthropic", secret: true)])))
    }

    @Test func commandStepAloneDoesNotOpenAtLaunch() {
        let rows = steps(
            base: image(.ready), creds: [slot("anthropic", secret: true)], linked: false)
        #expect(!rows[3].done)
        #expect(!open(rows))
    }

    @Test func couldNotCheckDoesNotOpenAtLaunch() {
        let rows = steps(base: image(.ready), creds: nil, failed: true)
        #expect(!open(rows))
    }

    @Test func hideChoiceAndOncePerLaunch() {
        let rows = steps(base: nil)
        #expect(open(rows))
        #expect(!open(rows, hide: true))
        #expect(!open(rows, handled: true))
    }

    @Test func nothingDoneOnANewMac() {
        let rows = steps(base: nil)
        #expect(rows.map(\.id) == SetupStepID.allCases)
        #expect(rows.map(\.done) == [true, false, false, false])
        #expect(rows[1].action == .openImages)
        #expect(rows[2].action == .openCredentials)
        #expect(rows[3].action == .command("cmd"))
    }

    @Test func allDone() {
        let rows = steps(
            base: image(.ready), creds: [slot("anthropic", secret: true)], linked: true)
        #expect(rows.allSatisfy { $0.done })
        #expect(rows.allSatisfy { $0.action == .none })
    }

    @Test func serviceStates() {
        #expect(!steps(service: .starting)[0].done)
        #expect(!steps(service: .building)[0].done)
        let down = steps(service: .unreachable("no answer"))[0]
        #expect(!down.done)
        #expect(down.sentence.contains("no answer"))
    }

    @Test func baseImageStates() {
        for status in [ImageDisplayState.ready, .outdated, .inUse] {
            #expect(steps(base: image(status))[1].done)
        }
        for status in [ImageDisplayState.missing, .building, .buildFailed] {
            #expect(!steps(base: image(status))[1].done)
        }
    }

    @Test func credentialNeedsTheSlotWithASecret() {
        #expect(!steps(creds: nil)[2].done)
        #expect(!steps(creds: [slot("other", secret: true)])[2].done)
        #expect(!steps(creds: [slot("anthropic", secret: false)])[2].done)
        #expect(steps(creds: [slot("anthropic", secret: true)])[2].done)
    }

    @Test func noWrapperMeansNoCommandAction() {
        #expect(steps(text: nil)[3].action == .none)
        #expect(!steps(text: nil)[3].done)
    }

    @Test func linkCommandQuotesPaths() {
        let text = SetupModel.linkCommand(wrapper: "/a b/it's/aviary", link: "/h/.local/bin/aviary")
        #expect(
            text
                == "mkdir -p '/h/.local/bin' && ln -sf '/a b/it'\\''s/aviary' '/h/.local/bin/aviary'"
        )
    }

    // MARK: The link on disk, in a temporary folder

    private func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func linkResolvesOnlyToTheWrapper() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wrapper = dir.appendingPathComponent("bin/aviary")
        try FileManager.default.createDirectory(
            at: wrapper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: wrapper)
        let other = dir.appendingPathComponent("other")
        try Data("x".utf8).write(to: other)
        let link = dir.appendingPathComponent("local/aviary")
        try FileManager.default.createDirectory(
            at: link.deletingLastPathComponent(), withIntermediateDirectories: true)

        #expect(!SetupModel.resolves(link: link, to: wrapper))  // nothing there
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        #expect(!SetupModel.resolves(link: link, to: wrapper))  // another target
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: wrapper)
        #expect(SetupModel.resolves(link: link, to: wrapper))
        #expect(!SetupModel.resolves(link: link, to: nil))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.copyItem(at: wrapper, to: link)
        #expect(!SetupModel.resolves(link: link, to: wrapper))  // a copy is not a link
    }

    @MainActor @Test func theWindowGetsACredentialModelForTheSameAgentAndClient() async {
        let creds = FakeCredentialsClient()
        creds.waysReply = SignInWaysReply(
            ways: [
                SignInWay(
                    credential: "anthropic", id: "api-key", title: "Key", setup: .paste,
                    slot: "anthropic-api-key", header: "x-api-key", format: "{secret}",
                    hosts: ["api.anthropic.com"], state: .empty)
            ])
        let setup = SetupModel(
            app: makeModel(), client: creds, wrapper: nil,
            link: URL(fileURLWithPath: "/nonexistent/aviary"))
        let made = setup.makeCredentialsModel()
        #expect(made.isAvailable)
        #expect(made.agentId == SetupModel.agentId)
        await made.refresh()
        #expect(made.ways.map(\.id) == ["api-key"])
    }
}
