import AviaryCredentials
import AviaryKit
import AviaryStorage
import AviaryTestSupport
import Foundation
import Testing

@testable import AviaryRuns

/// The chosen SSH key, with keys that `ssh-keygen` makes for one test.
@Suite(.ownThreads) struct ChosenSSHAgentTests {
    private struct Mac: SSHAgentClient {
        var isUsable: Bool { true }
        func exchange(_ message: [UInt8], limit: Duration) async throws(AviaryError) -> [UInt8] {
            SSHAgentWire.identitiesMessage([.init(blob: [1, 2, 3], comment: [])])
        }
    }

    private final class Folder: Sendable {
        let path: String
        init() throws {
            path = NSTemporaryDirectory() + "chosen-\(UUID().uuidString)"
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true)
        }
        deinit { try? FileManager.default.removeItem(atPath: path) }

        func key(_ name: String, passphrase: String = "") throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            process.arguments = [
                "-q", "-t", "ed25519", "-N", passphrase, "-C", "x", "-f", path + "/" + name,
            ]
            try process.run()
            process.waitUntilExit()
            return path + "/" + name
        }
    }

    private let file = SSHKeyFile()

    private func agent(_ choice: SSHKeyChoice?, passphrase: String = "") -> ChosenSSHAgent {
        ChosenSSHAgent(
            mac: Mac(), choice: { choice }, passphrase: { Data(passphrase.utf8) })
    }

    private func request(_ blob: [UInt8]) -> [UInt8] {
        SSHAgentWire.signRequestMessage(
            .init(blob: blob, data: Array("text".utf8), flags: 0))
    }

    @Test func withoutAChoiceTheAgentOfTheMacAnswers() async throws {
        let reply = try await agent(nil).exchange(
            [SSHAgentWire.requestIdentities], limit: .seconds(5))
        #expect(SSHAgentWire.parseIdentities(reply)?.map(\.blob) == [[1, 2, 3]])
    }

    @Test func aChosenKeySignsAndNoOther() async throws {
        let folder = try Folder()
        let path = try folder.key("plain")
        let blob = try #require(try await file.publicKey(path: path, passphrase: Data()).blob)
        let agent = agent(SSHKeyChoice(path: path, publicKey: blob, hasPassphrase: false))
        let list = try await agent.exchange(
            [SSHAgentWire.requestIdentities], limit: .seconds(5))
        #expect(SSHAgentWire.parseIdentities(list)?.map(\.blob) == [blob])
        let reply = try await agent.exchange(request(blob), limit: .seconds(5))
        #expect(SSHAgentWire.isSignResponse(reply))
        await #expect(throws: AviaryError.self) {
            try await agent.exchange(request([1, 2, 3]), limit: .seconds(5))
        }
        // Nothing but a list and a signature: no removal, no added key.
        await #expect(throws: AviaryError.self) {
            try await agent.exchange([19], limit: .seconds(5))
        }
    }

    @Test func aPassphraseIsAskedForAndChecked() async throws {
        let folder = try Folder()
        let path = try folder.key("locked", passphrase: "tørre Raben")
        let asked = try await file.publicKey(path: path, passphrase: Data())
        #expect(asked.blob == nil && asked.needsPassphrase)
        await #expect(throws: AviaryError.self) {
            try await file.publicKey(path: path, passphrase: Data("wrong".utf8))
        }
        let words = Data("tørre Raben".utf8)
        let blob = try #require(try await file.publicKey(path: path, passphrase: words).blob)
        let choice = SSHKeyChoice(path: path, publicKey: blob, hasPassphrase: true)
        let reply = try await agent(choice, passphrase: "tørre Raben")
            .exchange(request(blob), limit: .seconds(5))
        #expect(SSHAgentWire.isSignResponse(reply))
    }

    @Test func aFileThatIsGoneOrChangedSignsNothing() async throws {
        let folder = try Folder()
        let path = try folder.key("plain")
        let blob = try #require(try await file.publicKey(path: path, passphrase: Data()).blob)
        let agent = agent(SSHKeyChoice(path: path, publicKey: blob, hasPassphrase: false))
        try FileManager.default.removeItem(atPath: path)
        let list = try await agent.exchange(
            [SSHAgentWire.requestIdentities], limit: .seconds(5))
        #expect(SSHAgentWire.parseIdentities(list)?.isEmpty == true)
        _ = try? FileManager.default.removeItem(atPath: path + ".pub")
        _ = try folder.key("plain")
        do {
            _ = try await agent.exchange(request(blob), limit: .seconds(5))
            Issue.record("another key signed")
        } catch { #expect(error.message.contains("another key")) }
    }

    @Test func aFileThatIsNoKeyOrOpenToOthersIsRefused() async throws {
        let folder = try Folder()
        let text = folder.path + "/note"
        #expect(
            FileManager.default.createFile(
                atPath: text, contents: Data("hello\n".utf8),
                attributes: [.posixPermissions: 0o600]))
        do {
            _ = try await file.publicKey(path: text, passphrase: Data())
            Issue.record("a text was taken as a key")
        } catch { #expect(error.message.contains("no SSH key")) }
        chmod(text, 0o644)
        #expect(SSHKeyFile.problem(text)?.contains("chmod 600") == true)
        #expect(SSHKeyFile.problem(folder.path)?.contains("not a file") == true)
        #expect(SSHKeyFile.problem("relative") != nil)
    }

    @Test func theStoreKeepsThePassphraseInTheKeychainOnly() async throws {
        let folder = try Folder()
        let database = try AviaryDatabase(
            folder: DataFolder.open(home: URL(fileURLWithPath: folder.path, isDirectory: true)))
        let secrets = InMemorySecretStore()
        let store = SSHKeyStore(database: database, secrets: secrets)
        #expect(try await store.choice() == nil)
        let words = Data("tørre Raben".utf8)
        try await store.choose(path: "/k", publicKey: [1, 2], passphrase: words, now: 1)
        #expect(
            try await store.choice()
                == SSHKeyChoice(path: "/k", publicKey: [1, 2], hasPassphrase: true))
        #expect(try store.passphrase() == words)
        let credentials = CredentialStore(database: database, secrets: secrets)
        _ = try await credentials.removeOrphanSecrets()
        #expect(try store.passphrase() == words)
        try await store.choose(path: "/l", publicKey: [3], passphrase: Data(), now: 2)
        #expect(try store.passphrase() == nil)
        try await store.remove()
        #expect(try await store.choice() == nil)
    }
}
