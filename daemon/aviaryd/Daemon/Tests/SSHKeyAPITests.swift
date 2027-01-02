import AviaryCredentials
import AviaryKit
import AviaryRuns
import AviaryStorage
import AviaryTestSupport
import Foundation
import Testing

@testable import aviaryd

/// The call that chooses the SSH key, over the real programs of macOS and keys of one test.
@Suite(.ownThreads) struct SSHKeyAPITests {
    private struct EmptyMac: SSHAgentClient {
        var isUsable: Bool { false }
        func exchange(_ message: [UInt8], limit: Duration) async throws(AviaryError) -> [UInt8] {
            throw AviaryError(.invalidState, message: "None.")
        }
    }

    @Test func aKeyIsChosenOnceAndRemoved() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssh-api-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let path = home.appendingPathComponent("key").path
        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-q", "-t", "ed25519", "-N", "two ravens", "-f", path]
        try keygen.run()
        keygen.waitUntilExit()
        let secrets = InMemorySecretStore()
        let service = LiveSSHKey(
            store: SSHKeyStore(
                database: try AviaryDatabase(folder: DataFolder.open(home: home)),
                secrets: secrets),
            mac: EmptyMac())

        #expect(
            try await service.answer(SSHKeyRequest(.state), passphrase: Data()).isReady == false)
        let asked = try await service.answer(
            SSHKeyRequest(.choose, path: path), passphrase: Data())
        #expect(asked.needsPassphrase && asked.path == nil)
        for wrong in ["three ravens", "two\nravens"] {
            await #expect(throws: AviaryError.self) {
                try await service.answer(
                    SSHKeyRequest(.choose, path: path), passphrase: Data(wrong.utf8))
            }
        }
        #expect(try secrets.storedSlots().isEmpty)
        let kept = try await service.answer(
            SSHKeyRequest(.choose, path: path), passphrase: Data("two ravens".utf8))
        #expect(kept.path == path && kept.hasPassphrase && kept.isReady)
        #expect(kept.fingerprint?.hasPrefix("SHA256:") == true)
        try FileManager.default.removeItem(atPath: path)
        let gone = try await service.answer(SSHKeyRequest(.state), passphrase: Data())
        #expect(gone.problem?.contains("gone") == true && !gone.isReady)
        let none = try await service.answer(SSHKeyRequest(.remove), passphrase: Data())
        #expect(none.path == nil)
        #expect(try secrets.storedSlots().isEmpty)
    }
}
