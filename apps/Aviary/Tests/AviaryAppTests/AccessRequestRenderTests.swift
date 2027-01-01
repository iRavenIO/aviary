import AppKit
import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Renders the access request sheet to `.build/render/`: with a reason,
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
        scheme: ColorScheme = .dark, size: DynamicTypeSize = .large
    ) throws {
        let view = AccessRequestSheet(
            request: request, runTitle: "Claude Code run in aviary", countText: count,
            onAnswer: { _ in }
        )
        .environment(\.colorScheme, scheme)
        .environment(\.dynamicTypeSize, size)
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

    /// Root shows the whole command, says what each answer gives and has
    /// no project answer.
    @Test func root() throws {
        let command =
            "/usr/bin/apt-get install -y jq build-essential libssl-dev pkg-config "
            + "'--option=Dpkg::Options::=--force-confold' python3-venv python3-pip"
        let asked = rootRequest(command)
        try render("root-plain", asked)
        #expect(AccessRequestPanelText.warning(asked) == nil)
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

    /// A command the guest marked shows the full root warning.
    @Test func rootFullRootWarning() throws {
        let asked = rootRequest("/usr/bin/bash build.sh", fullRoot: true)
        try render("root", asked)
        #expect(
            AccessRequestPanelText.warning(asked)
                == "This command runs a file the agent can change, so allowing it gives the "
                + "agent full root.")
        // Negative: the flag means nothing on another kind.
        var network = request(reason: nil)
        network.fullRoot = true
        #expect(AccessRequestPanelText.warning(network) == nil)
    }

    /// Security negative test: for root no button has Return, so a
    /// Return typed for another window gives nothing; Escape is Deny. For the network Return gives
    /// once, the least there is.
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
        #expect(network.filter { $0.key == .returnKey }.map(\.answer) == [.once])
        #expect(network.filter(\.primary).map(\.answer) == [.once])
        #expect(network.filter { $0.key == .escape }.map(\.answer) == [.deny])
    }

    /// Security negative test: a cut command shows "(cut)" and can't be
    /// allowed once, by button or by Return.
    @Test func cutRootCommandCannotBeAllowedOnce() throws {
        let asked = rootRequest("/bin/echo " + String(repeating: "x", count: 700))
        try render("root-cut", asked)
        #expect(AccessRequestSheet.targetText(asked).hasSuffix("(cut)"))
        #expect(AccessRequestSheet.help(asked).hasPrefix("The command is too long to show whole"))
        // An answer that is not offered is not shown at all.
        #expect(!AccessRequestSheet.buttons(asked).contains { $0.answer == .once })
        let returnDoesNothing = AccessRequestSheet.buttons(asked).allSatisfy {
            $0.key != .returnKey || !$0.enabled
        }
        #expect(returnDoesNothing)
    }

    /// Negative test: an answer the policy's `access.answers` leaves out
    /// is not shown, so no greyed-out button keeps Return or the primary style, and a wider answer
    /// does not take them.
    @Test func answersThePolicyLeavesOutAreNotShown() {
        var asked = request(reason: nil)
        asked.policyAnswers = [.once]
        let items = AccessRequestSheet.buttons(asked)
        #expect(items.map(\.answer) == [.deny, .once])
        #expect(items.filter { $0.key == .returnKey }.map(\.answer) == [.once])
        #expect(items.filter(\.primary).map(\.answer) == [.once])
        asked.policyAnswers = [.session, .project]
        let wide = AccessRequestSheet.buttons(asked)
        #expect(wide.map(\.answer) == [.deny, .session, .project])
        #expect(wide.allSatisfy { !$0.primary && $0.key != .returnKey })
        asked.policyAnswers = []
        #expect(AccessRequestSheet.buttons(asked).map(\.answer) == [.deny])
    }

    @Test func wordsAndOrder() {
        #expect(AccessRequestSheet.sourceText(request(reason: nil)) == "Asked by: the agent")
        #expect(
            AccessRequestSheet.sourceText(request(reason: nil, source: .gateway))
                == "Asked by: the network gateway saw this request")
        #expect(AccessRequestSheet.targetLabel(request(reason: nil)) == "Host")
    }

    private static let fingerprint = "SHA256:q3Fh0yXk9dPzq3Fh0yXk9dPzq3Fh0yXk9dPz+/abcde"

    private func sshRequest(
        _ key: String = "me@laptop", server: String = "github.com (" + Self.fingerprint + ")",
        answers: [AccessAnswer]? = nil
    ) -> AccessRequest {
        var asked = AccessRequest(
            id: "q-3", runId: "r-7c1e4a90", kind: .ssh, target: key, reason: server,
            source: .agent, raisedAt: ModelFixture.ago(5))
        asked.policyAnswers = answers
        return asked
    }

    private func renderPanel(
        _ name: String, _ request: AccessRequest, size: DynamicTypeSize = .large
    ) throws {
        let view = AccessRequestPanel(
            request: request, run: nil, countText: nil, onAnswer: { _ in }
        )
        .environment(\.colorScheme, .dark)
        .environment(\.dynamicTypeSize, size)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let dir = ShellRenderTests.renderDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try png.write(to: dir.appendingPathComponent("request-panel-\(name).png"))
    }

    /// One server. No button has Return and none is filled.
    @Test func sshOneServer() throws {
        let asked = sshRequest()
        try render("ssh", asked)
        try renderPanel("ssh", asked)
        #expect(AccessRequestSheet.title(asked) == "The agent asks to use your SSH key")
        #expect(AccessRequestSheet.targetLabel(asked) == "Key")
        #expect(AccessRequestPanelText.warning(asked) == nil)
        let buttons = AccessRequestSheet.buttons(asked)
        #expect(buttons.map(\.title) == ["Deny", "Allow once", "Allow for this session"])
        #expect(buttons.allSatisfy { !$0.primary && $0.key != .returnKey })
        #expect(buttons[1].help == "Signs this one sign-in")
    }

    /// The answer for the whole run comes first, and no button has Return.
    @Test func storedKey() throws {
        let asked = AccessRequest(
            id: "q-9", runId: "r-7c1e4a90", kind: .key, target: "GitHub",
            reason: "api.github.com GET /repos/acme/pet-shop/pulls", source: .gateway,
            raisedAt: ModelFixture.ago(5))
        try render("key", asked)
        try renderPanel("key", asked)
        let buttons = AccessRequestSheet.buttons(asked)
        #expect(
            buttons.map(\.title) == [
                "Deny", "Allow for this session", "Allow once", "Always for this project",
            ])
        #expect(buttons.allSatisfy { !$0.primary && $0.key != .returnKey })
    }

    /// A server name of 253 characters is shown whole, its real
    /// domain at the end, in both windows and at the largest text size.
    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func sshLongServerName(size: DynamicTypeSize) throws {
        let label = String(repeating: "github-com-", count: 5) + "secure"
        let name = [label, label, label].joined(separator: ".")
        let host = name + String(repeating: "x", count: 253 - 17 - name.count) + ".attacker.example"
        let asked = sshRequest(
            server: host + " (" + Self.fingerprint + "), user deploy")
        #expect(host.count == 253)
        #expect(AccessRequestPanelText.sshRows(asked)[1].value == host)
        let suffix = size == .large ? "" : "-largest"
        try render("ssh-name-253" + suffix, asked, scheme: .light, size: size)
        try renderPanel("ssh-name-253" + suffix, asked, size: size)
    }

    /// A long comment with bidirectional and zero-width characters: they show as escapes.
    @Test func sshHostileComment() throws {
        let key =
            "deploy\u{202E}gnp.exe\u{200B} **bold** [x](https://evil.example) "
            + String(repeating: "very-long-comment-", count: 12) + "end"
        let asked = sshRequest(key)
        try render("ssh-long", asked)
        try renderPanel("ssh-long", asked)
        let shown = AccessRequestSheet.targetText(asked)
        #expect(!shown.unicodeScalars.contains { $0.properties.generalCategory == .format })
        #expect(shown.contains("\\u{202E}"))
        #expect(shown.hasSuffix("end"))
    }

    @Test func sshWithoutSessionAnswer() throws {
        let asked = sshRequest(answers: [.deny, .once])
        try render("ssh-no-session", asked)
        #expect(AccessRequestSheet.buttons(asked).map(\.answer) == [.deny, .once])
    }
}
