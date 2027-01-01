import AviaryAppCore
import AviaryKit
import SwiftUI
import Testing

/// Renders the Keys card: empty, with keys, and with the form open.
@MainActor @Suite struct KeysRenderTests {
    private struct Client: CredentialsClient {
        var keys: [CredentialSummary] = []
        func listCredentials() async throws -> [CredentialSummary] { keys }
        func setCredential(_ request: SetCredentialRequest, secret: Data) async throws
            -> CredentialSummary
        { throw AviaryError(.internal, message: "Not here.") }
        func removeCredential(_ slot: String) async throws -> CredentialRemoved {
            CredentialRemoved(slot: slot)
        }
    }

    private static func key(
        _ label: String, _ variable: String, _ hosts: [String], _ projects: [String]? = nil
    ) -> CredentialSummary {
        CredentialSummary(
            slot: label.lowercased(), label: label, kind: .header, header: "authorization",
            formatPrefix: "Bearer ", hosts: hosts, placeholderPrefix: "avx_ph_", hasSecret: true,
            createdAt: 1, variable: variable, projects: projects)
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func card(scheme: ColorScheme) async throws {
        let keys = [
            Self.key("GitHub", "GITHUB_TOKEN", ["github.com", "api.github.com"]),
            Self.key("Weather", "WEATHER_KEY", ["api.weather.example"], ["pet-shop-0346a5"]),
        ]
        let empty = KeysModel(client: Client())
        let listed = KeysModel(client: Client(keys: keys))
        let open = KeysModel(client: Client())
        for model in [empty, listed, open] { await model.refresh() }
        open.add()
        let view = VStack(spacing: 16) {
            ForEach(Array([empty, listed, open].enumerated()), id: \.offset) {
                KeysSection(model: $0.element, projects: ["pet-shop-0346a5", "website-11aa22"])
            }
        }
        .padding(16)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "keys-card", scheme: scheme, width: 620, height: 1100)
    }

    private struct SSH: SSHKeyClient {
        let state: SSHKeyState
        func sshKey(_ request: SSHKeyRequest, passphrase: Data) async throws -> SSHKeyState {
            request.action == .choose ? SSHKeyState(needsPassphrase: true) : state
        }
    }

    @Test(arguments: [ColorScheme.dark, ColorScheme.light])
    func sshCard(scheme: ColorScheme) async throws {
        let states = [
            SSHKeyState(), SSHKeyState(macHasKey: true),
            SSHKeyState(
                path: "/keys/id_ed25519",
                fingerprint: "SHA256:qAn2IMowCD9DeQ3TGUGMrPxKkJ3mCrD+etLPbVvYjls",
                hasPassphrase: true),
        ]
        var models: [SSHKeyModel] = []
        for state in states {
            let model = SSHKeyModel(client: SSH(state: state))
            await model.refresh()
            models.append(model)
        }
        await models[0].choose(path: "/keys/id_ed25519")
        let view = VStack(spacing: 16) {
            ForEach(Array(models.enumerated()), id: \.offset) { SSHKeySection(model: $0.element) }
        }
        .padding(16)
        .background(Color.av.bgWindow)
        try ShellRenderTests.render(
            view, name: "ssh-key-card", scheme: scheme, width: 620, height: 640)
    }
}
