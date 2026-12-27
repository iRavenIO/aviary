import AviaryConfig
import AviaryImages
import AviaryKit
import AviaryRuns
import Foundation
import Testing

@testable import aviaryd

// `allow` on `run.agent.signIn` narrows the ways the list offers.

@Suite struct PolicySignInWaysTests {
    private static let credentials = [
        RunAgentCredential(
            slot: "anthropic", hosts: ["api.anthropic.com"],
            choices: [
                .init(
                    id: "subscription", title: "Subscription", environment: "A",
                    header: "authorization", format: "Bearer {secret}"),
                .init(
                    id: "api-key", title: "API key", environment: "B", header: "x-api-key",
                    format: "{secret}"),
            ])
    ]

    private func policy(_ allow: String) throws -> PolicyDocument {
        let text = """
            {"schema": 1, "kind": "Policy", "id": "acme", "version": 7, "allow": \(allow)}
            """
        guard
            case .document(let document) = YAMLPass.run(
                Data(text.utf8), fileURL: URL(fileURLWithPath: "/test/policy.yaml"))
        else { throw CancellationError() }
        return try #require(PolicyDocument.parse(document).document)
    }

    @Test func onlyAllowedWaysAreOffered() throws {
        let narrowed = SignInWayList.reply(
            Self.credentials, held: [],
            policy: try policy(#"{"run.agent.signIn": ["api-key"]}"#))
        #expect(narrowed.ways.map(\.id) == ["api-key"])
        let open = SignInWayList.reply(Self.credentials, held: [], policy: nil)
        #expect(open.ways.map(\.id) == ["subscription", "api-key"])
    }

    /// Negative first: a stored way the policy forbids is never current; the allowed stored
    /// one is, as at a start.
    @Test func theCurrentWayIsOneThePolicyAllows() throws {
        let held = ["anthropic-subscription", "anthropic-api-key"].enumerated().map { at, slot in
            CredentialSummary(
                slot: slot, label: slot, kind: .header,
                header: at == 0 ? "authorization" : "x-api-key",
                formatPrefix: at == 0 ? "Bearer " : "", hosts: ["api.anthropic.com"],
                placeholderPrefix: "p", hasSecret: true, createdAt: 0)
        }
        #expect(SignInWayList.reply(Self.credentials, held: held).current == "subscription")
        let narrowed = SignInWayList.reply(
            Self.credentials, held: held,
            policy: try policy(#"{"run.agent.signIn": ["api-key"]}"#))
        #expect(narrowed.current == "api-key")
    }

    /// The lists the app narrows its New Run sheet by.
    @Test func theAppListsFollowThePolicyAndTheEnabledSwitch() throws {
        let narrowed = try policy(
            #"{"run.agent.model": ["sonnet"], "run.agent.effort": ["low", "high"]}"#)
        #expect(
            PolicyDocument.allowedList(at: PolicyDocument.modelPath, under: narrowed) == ["sonnet"])
        #expect(
            PolicyDocument.allowedList(at: PolicyDocument.effortPath, under: narrowed)
                == ["low", "high"])
        #expect(PolicyDocument.allowedList(at: PolicyDocument.modelPath, under: nil) == nil)

        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-pr26k-\(UUID().uuidString)", isDirectory: true)
        let root = home.appendingPathComponent(ConfigRoot.folderName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        try "schema: 1\nkind: Global\nagents:\n  codex:\n    enabled: false\n".write(
            to: root.appendingPathComponent(ConfigRoot.fileName), atomically: true, encoding: .utf8)
        let loader = ConfigLoader(
            homeDirectory: home.path, fileSystem: LocalConfigFileSystem(),
            physicalMemory: 16 << 30, clock: { Date(timeIntervalSince1970: 0) })
        let disabled = DaemonAPI.disabledAgents(snapshot: loader.load(), loader: loader)
        #expect(disabled.contains("codex") && !disabled.contains("claude-code"))
    }
}
