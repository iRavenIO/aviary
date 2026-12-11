import AppKit
import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Renders the access request sheet (next version plan, C7) to `.build/render/`: with a reason,
/// without one, and with "1 of 3".
@MainActor @Suite struct AccessRequestRenderTests {
    private func request(reason: String?, source: AccessRequestSource = .agent) -> AccessRequest {
        AccessRequest(
            id: "q-1", runId: "r-7c1e4a90", kind: .host,
            target: "registry.npmjs.org.example-long-host-name.internal-mirror.example.com",
            port: 443, reason: reason, source: source, raisedAt: ModelFixture.ago(5))
    }

    private func render(
        _ name: String, _ request: AccessRequest, count: String? = nil,
        scheme: ColorScheme = .dark
    ) throws {
        let view = AccessRequestSheet(
            request: request, runTitle: "Claude Code run in aviary", countText: count,
            onAnswer: { _ in }
        )
        .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        #expect(rep.pixelsWide == Int(AccessRequestSheet.width * 2))
        let dir = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(to: dir.appendingPathComponent("access-request-\(name).png"))
    }

    @Test func withReason() throws {
        try render(
            "reason",
            request(reason: "I need the npm registry to install the packages the tests use."))
    }

    @Test func reasonIsNeverMarkdownOrALink() throws {
        let text = "**bold** [click](https://evil.example) https://evil.example"
        try render("reason-markdown", request(reason: text, source: .gateway))
    }

    @Test func withoutReason() throws {
        try render("no-reason", request(reason: nil, source: .gateway), scheme: .light)
    }

    @Test func oneOfThree() throws {
        try render("one-of-three", request(reason: "Fetch a package."), count: "1 of 3")
    }

    private func rootRequest(_ command: String, fullRoot: Bool? = nil) -> AccessRequest {
        AccessRequest(
            id: "q-2", runId: "r-7c1e4a90", kind: .root, target: AccessRequest.rootTarget,
            reason: AccessRequest.cleanReason(command), source: .agent,
            raisedAt: ModelFixture.ago(5), fullRoot: fullRoot)
    }

    /// Stage R: root shows the whole command, says what each answer gives (review S3) and has
    /// no project answer.
    @Test func root() throws {
        let command =
            "/usr/bin/apt-get install -y jq build-essential libssl-dev pkg-config "
            + "'--option=Dpkg::Options::=--force-confold' python3-venv python3-pip"
        let asked = rootRequest(command)
        try render("root-plain", asked)
        #expect(AccessRequestSheet.warning(asked) == nil)
        #expect(AccessRequestSheet.title(asked) == "The agent asks for root")
        #expect(AccessRequestSheet.targetLabel(asked) == "Command")
        #expect(AccessRequestSheet.targetText(asked) == command)
        #expect(
            AccessRequestSheet.help(asked)
                == "Allow once lets the agent run exactly this command as root, one time. A "
                + "command run as root can change anything in the VM, so even once can't be "
                + "taken back. Allow for this session gives full root until the run ends, "
                + "including the power to change the agent's own settings in the VM. The network "
                + "stays controlled on the Mac.")
        #expect(!asked.answers.contains(.project))
    }

    /// Stage R re-review, R-S1: a command the guest marked shows the full root warning.
    @Test func rootFullRootWarning() throws {
        let asked = rootRequest("/usr/bin/bash build.sh", fullRoot: true)
        try render("root", asked)
        #expect(
            AccessRequestSheet.warning(asked)
                == "This command runs a file the agent can change, so allowing it gives the "
                + "agent full root.")
        // Negative: the flag means nothing on another kind.
        var network = request(reason: nil)
        network.fullRoot = true
        #expect(AccessRequestSheet.warning(network) == nil)
    }

    /// Stage R re-review, R-S2, security negative test: for root no button has Return, so a
    /// Return typed for another window gives nothing; Escape is Deny. The network keeps Return
    /// on the session.
    @Test func rootReturnKeyDoesNothing() {
        for asked in [rootRequest("/usr/bin/id"), rootRequest("/usr/bin/bash x", fullRoot: true)] {
            let items = AccessRequestSheet.buttons(asked)
            #expect(items.map(\.answer) == [.deny, .once, .session])
            #expect(items.filter { $0.key == .returnKey }.isEmpty)
            #expect(items.filter(\.primary).isEmpty)
            #expect(items.filter { $0.key == .escape }.map(\.answer) == [.deny])
        }
        let items = AccessRequestSheet.buttons(rootRequest("/usr/bin/id"))
        let allEnabled = items.allSatisfy { $0.enabled }
        #expect(allEnabled)
        let network = AccessRequestSheet.buttons(request(reason: nil))
        #expect(network.filter { $0.key == .returnKey }.map(\.answer) == [.session])
        #expect(network.filter { $0.key == .escape }.map(\.answer) == [.deny])
    }

    /// Stage R review, S2, security negative test: a cut command shows "(cut)" and can't be
    /// allowed once, by button or by Return.
    @Test func cutRootCommandCannotBeAllowedOnce() throws {
        let asked = rootRequest("/bin/echo " + String(repeating: "x", count: 700))
        try render("root-cut", asked)
        #expect(AccessRequestSheet.targetText(asked).hasSuffix("(cut)"))
        #expect(AccessRequestSheet.help(asked).hasPrefix("The command is too long to show whole"))
        let once = try #require(AccessRequestSheet.buttons(asked).first { $0.answer == .once })
        #expect(!once.enabled)
        let returnDoesNothing = AccessRequestSheet.buttons(asked).allSatisfy {
            $0.key != .returnKey || !$0.enabled
        }
        #expect(returnDoesNothing)
    }

    @Test func wordsAndOrder() {
        #expect(AccessRequestSheet.sourceText(request(reason: nil)) == "Asked by: the agent")
        #expect(
            AccessRequestSheet.sourceText(request(reason: nil, source: .gateway))
                == "Asked by: the network gateway saw this request")
        #expect(AccessRequestSheet.targetLabel(request(reason: nil)) == "Host")
    }
}
