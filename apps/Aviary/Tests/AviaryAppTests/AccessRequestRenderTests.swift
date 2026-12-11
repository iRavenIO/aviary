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

    @Test func wordsAndOrder() {
        #expect(AccessRequestSheet.sourceText(request(reason: nil)) == "Asked by: the agent")
        #expect(
            AccessRequestSheet.sourceText(request(reason: nil, source: .gateway))
                == "Asked by: the network gateway saw this request")
        #expect(AccessRequestSheet.targetLabel(request(reason: nil)) == "Host")
    }
}
