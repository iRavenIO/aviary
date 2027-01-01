import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

@MainActor @Suite struct SSHKeyModelTests {
    private final class Client: SSHKeyClient, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Result<SSHKeyState, AviaryError>]
        private var calls: [(SSHKeyRequest, Data)] = []
        init(_ answers: [Result<SSHKeyState, AviaryError>]) { self.answers = answers }
        var sent: [(SSHKeyRequest, Data)] { lock.withLock { calls } }
        func sshKey(_ request: SSHKeyRequest, passphrase: Data) async throws -> SSHKeyState {
            try lock.withLock {
                calls.append((request, Data(passphrase)))
                return try answers.removeFirst().get()
            }
        }
    }

    @Test func aPassphraseIsAskedForOnlyWhenNeeded() async {
        let client = Client([
            .success(SSHKeyState(needsPassphrase: true)),
            .failure(AviaryError(.invalidState, message: "Not two ravens.")),
        ])
        let model = SSHKeyModel(client: client)
        await model.choose(path: "/k")
        #expect(model.waitingPath == "/k" && model.state == nil)
        model.passphrase = "two ravens"
        await model.confirmPassphrase()
        #expect(client.sent.last?.1 == Data("two ravens".utf8))
        #expect(model.passphrase.isEmpty && model.waitingPath == "/k")
        #expect(model.errorText == "Not [removed].")
    }

    @Test func aProjectOverSSHWithoutAKeySaysSo() async {
        func notice(_ state: SSHKeyState) async -> String? {
            await SSHKeyModel.notice(folder: "/p", client: Client([.success(state)]))
        }
        #expect(await notice(SSHKeyState(projectUsesSSH: true))?.contains("Settings") == true)
        #expect(await notice(SSHKeyState(macHasKey: true, projectUsesSSH: true)) == nil)
        #expect(await notice(SSHKeyState(projectUsesSSH: false)) == nil)
        #expect(
            await notice(SSHKeyState(path: "/k", problem: "gone", projectUsesSSH: true)) != nil)
        #expect(await SSHKeyModel.notice(folder: "/p", client: nil) == nil)
    }
}
