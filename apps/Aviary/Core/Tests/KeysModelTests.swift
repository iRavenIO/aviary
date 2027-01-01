import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct KeysModelTests {
    private static func key(_ slot: String, variable: String?, header: String = "authorization")
        -> CredentialSummary
    {
        CredentialSummary(
            slot: slot, label: slot, kind: .header, header: header, formatPrefix: "Bearer ",
            hosts: ["github.com"], placeholderPrefix: "avx_ph_", hasSecret: true, createdAt: 1,
            variable: variable, projects: ["p1"])
    }

    @Test func aSignInIsNoKey() async {
        let client = FakeCredentialsClient()
        client.slots = [Self.key("anthropic", variable: nil), Self.key("github", variable: "GH")]
        let model = KeysModel(client: client)
        await model.refresh()
        #expect(model.keys.map(\.slot) == ["github"])
    }

    @Test func aNewKeyIsSentOnceAndForgotten() async {
        let client = FakeCredentialsClient()
        let model = KeysModel(client: client)
        model.add()
        model.draft?.name = " My GitHub "
        model.draft?.variable = "GITHUB_TOKEN"
        model.draft?.hosts = "https://api.github.com/user, GitHub.com github.com"
        model.secret = " ghp_secret\n"
        await model.save()
        #expect(client.sets.count == 1)
        let sent = client.sets[0]
        #expect(sent.request.slot == "my-github" && sent.request.label == "My GitHub")
        #expect(sent.request.hosts == ["api.github.com", "github.com"])
        #expect(sent.request.header == "authorization" && sent.request.format == "Bearer {secret}")
        #expect(sent.request.projects == nil && sent.request.variable == "GITHUB_TOKEN")
        #expect(sent.secret == Data("ghp_secret".utf8))
        #expect(model.secret.isEmpty && model.draft == nil)
        #expect(model.keys.count == 1 && model.successText?.contains("ghp_secret") == false)
    }

    @Test func aRefusalShowsNoKeyAndKeepsTheForm() async {
        let client = FakeCredentialsClient()
        client.failSet = AviaryError(.conflict, message: "Refused ghp_secret.")
        let model = KeysModel(client: client)
        model.replace(Self.key("github", variable: "GITHUB_TOKEN", header: "x-api-key"))
        #expect(model.draft?.header == "x-api-key" && model.draft?.projects == ["p1"])
        model.secret = "ghp_secret"
        await model.save()
        #expect(client.sets.first?.request.slot == "github")
        #expect(model.errorText == "Refused [removed].")
        #expect(model.draft != nil && model.secret.isEmpty)
    }

    @Test func theFormSaysWhatIsMissing() {
        var draft = KeysModel.Draft()
        func problem(_ secret: String = "s") -> String? {
            KeysModel.problem(draft, secret: secret, taken: ["anthropic"])
        }
        #expect(problem()?.contains("name") == true)
        draft.name = "Anthropic"
        #expect(problem()?.contains("in use") == true)
        draft.name = "GitHub"
        #expect(problem()?.contains("variable") == true)
        draft.variable = "GITHUB_TOKEN"
        #expect(problem()?.contains("host") == true)
        draft.hosts = "github.com"
        draft.projects = []
        #expect(problem()?.contains("project") == true)
        draft.projects = nil
        #expect(problem("")?.contains("key") == true)
        #expect(problem() == nil)
    }

    @Test func aKeyIsRemovedAfterOneQuestion() async {
        let client = FakeCredentialsClient()
        client.slots = [Self.key("github", variable: "GH")]
        let model = KeysModel(client: client)
        await model.refresh()
        model.askRemove("github")
        #expect(client.removed.isEmpty)
        await model.confirmRemove()
        #expect(client.removed == ["github"] && model.keys.isEmpty)
    }
}
