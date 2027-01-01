import AviaryKit
import AviaryStorage
import Foundation
import Testing

@testable import AviaryCredentials

@Suite struct KeyUseTests {
    @Test(arguments: ["GITHUB_TOKEN", "_x", "npm_token", "A1"])
    func aVariableOfThePerson(_ name: String) throws {
        #expect(try KeyUse(variable: name).variable == name)
    }

    @Test(arguments: [
        "", "1A", "A-B", "A B", "A=B", "É", "PATH", "path", "LD_PRELOAD", "https_proxy",
        "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "OPENAI_API_KEY", "CODEX_HOME",
        "GIT_CONFIG_COUNT", "SSH_AUTH_SOCK", "BASH_ENV", String(repeating: "A", count: 65),
    ])
    func aVariableTheRunNeedsOrThatIsNone(_ name: String) {
        #expect(throws: AviaryError.self) { try KeyUse(variable: name) }
    }

    @Test func theProjectsOfAKey() throws {
        #expect(throws: AviaryError.self) { try KeyUse(variable: "A", projects: []) }
        #expect(throws: AviaryError.self) { try KeyUse(variable: "A", projects: ["p", "p"]) }
        let all = try KeyUse(variable: "A")
        let one = try KeyUse(variable: "A", projects: ["p1"])
        let two = try KeyUse(variable: "A", projects: ["p2"])
        #expect(all.includes(project: "p9") && one.includes(project: "p1"))
        #expect(!one.includes(project: "p2"))
        #expect(all.overlaps(one) && one.overlaps(all) && !one.overlaps(two))
    }

    @Test func twoKeysOfOneProjectShareNoVariableAndNoHost() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-keys-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let database = try AviaryDatabase(folder: DataFolder.open(home: home))
        let secrets = InMemorySecretStore()
        let store = CredentialStore(database: database, secrets: secrets)
        func set(_ name: String, _ host: String, _ variable: String, _ projects: [String]?)
            async throws
        {
            try await store.set(
                slot: SlotName(name), label: name,
                kind: .header(name: "authorization", format: "Bearer {secret}"), hosts: [host],
                use: KeyUse(variable: variable, projects: projects),
                secret: Secret(text: "s-\(name)")
            )
        }
        try await set("work", "github.com", "GITHUB_TOKEN", ["p1"])
        try await set("home", "github.com", "GITHUB_TOKEN", ["p2"])
        await #expect(throws: AviaryError.self) {
            try await set("third", "gitlab.com", "GITHUB_TOKEN", nil)
        }
        await #expect(throws: AviaryError.self) {
            try await set("third", "github.com", "OTHER", ["p2", "p3"])
        }
        // A refused key leaves no secret behind.
        #expect(try secrets.read(slot: SlotName("third")) == nil)
        try await set("work", "github.com", "GITHUB_TOKEN", ["p1", "p4"])
        let held = try await store.list()
        #expect(held.map(\.name.rawValue) == ["home", "work"])
        #expect(held[1].use == (try KeyUse(variable: "GITHUB_TOKEN", projects: ["p1", "p4"])))
        try await database.close()
    }
}
