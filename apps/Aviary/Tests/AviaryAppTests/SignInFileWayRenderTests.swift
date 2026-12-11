import AppKit
import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Next version plan, F4 (review N2): the sign-in list shows a way that reads a sign-in file of
/// this Mac as a link way, with "Use this sign-in" and no paste field, like a Keychain link.
/// Renders the Codex ways in both colour schemes to `.build/render/`. It checks only that each
/// image is a non-empty PNG; looks are judged by a person. No daemon or real file is involved.
@MainActor @Suite struct SignInFileWayRenderTests {
    private static var renderDirectory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(".build/render", isDirectory: true)
    }

    /// Answers `signInWays` with the Codex ways; stores nothing.
    private struct CodexWays: CredentialsClient, SignInWaysClient {
        let fileState: SignInWayState

        func listCredentials() async throws -> [CredentialSummary] { [] }
        func setCredential(_ request: SetCredentialRequest, secret: Data) async throws
            -> CredentialSummary
        {
            throw CocoaError(.featureUnsupported)
        }
        func removeCredential(_ slot: String) async throws -> CredentialRemoved {
            throw CocoaError(.featureUnsupported)
        }
        func signInWays(_ request: SignInWaysRequest) async throws -> SignInWaysReply {
            SignInWaysReply(
                ways: [
                    SignInWay(
                        credential: "openai", id: "api-key", title: "API key",
                        hint: "Paste an API key from the OpenAI platform.", setup: .paste,
                        slot: "openai-api-key", header: "authorization",
                        format: "Bearer {secret}", hosts: ["api.openai.com"], state: .empty),
                    SignInWay(
                        credential: "openai-chatgpt", id: "chatgpt-mac",
                        title: "Codex on this Mac (ChatGPT subscription)",
                        hint: "Use the Codex sign-in of this Mac; Aviary reads it at each run "
                            + "start and keeps no copy.",
                        setup: .hostFile(path: "~/.codex/auth.json", tokenPrefix: "eyJ"),
                        slot: "openai-chatgpt-chatgpt-mac", header: "authorization",
                        format: "Bearer {secret}", hosts: ["chatgpt.com"], state: fileState),
                ],
                current: fileState == .stored ? "chatgpt-mac" : nil)
        }
    }

    private func render(_ state: SignInWayState, scheme: ColorScheme) async throws {
        let model = CredentialsModel(client: CodexWays(fileState: state), agentId: "codex")
        await model.refresh()
        #expect(model.ways.map(\.id) == ["api-key", "chatgpt-mac"])
        #expect(model.ways[1].setup.isLink)
        let rows = SignInWayRows(
            model: model, signIn: SignInSetupModel(host: LiveSignInHostCommand(), sink: model))
        let framed = rows.padding(16).frame(width: 720, height: 420)
            .background(Color.av.bgWindow).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.nsImage)
        let tiff = try #require(image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        #expect(png.count > 1000)
        try FileManager.default.createDirectory(
            at: Self.renderDirectory, withIntermediateDirectories: true)
        let name = "signin-file-way-\(state.rawValue)-\(scheme == .dark ? "dark" : "light").png"
        try png.write(to: Self.renderDirectory.appendingPathComponent(name))
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func notChosen(scheme: ColorScheme) async throws {
        try await render(.empty, scheme: scheme)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func chosen(scheme: ColorScheme) async throws {
        try await render(.stored, scheme: scheme)
    }
}
