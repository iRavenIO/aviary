import AviaryCredentials
import AviaryKit
import AviaryRuns
import AviaryWorkspace
import Foundation

protocol SSHKeyServing: Sendable {
    func answer(
        _ request: SSHKeyRequest, passphrase: Data
    ) async throws(AviaryError) -> SSHKeyState
}

struct UnavailableSSHKey: SSHKeyServing {
    func answer(
        _ request: SSHKeyRequest, passphrase: Data
    ) async throws(AviaryError) -> SSHKeyState {
        throw AviaryError(.invalidState, message: "The SSH key is not available.")
    }
}

/// The call that chooses, reads or removes the SSH key of the runs.
struct LiveSSHKey: SSHKeyServing {
    let store: SSHKeyStore
    let mac: any SSHAgentClient
    var file = SSHKeyFile()

    func answer(
        _ request: SSHKeyRequest, passphrase: Data
    ) async throws(AviaryError) -> SSHKeyState {
        do {
            switch request.action {
            case .state: break
            case .remove: try await store.remove()
            case .choose:
                guard let path = request.path else {
                    throw AviaryError(.invalidState, message: "Name the key file.")
                }
                guard passphrase.count <= SSHKeyStore.maximumPassphraseBytes,
                    !passphrase.contains(where: { $0 == 0x0A || $0 == 0x0D || $0 == 0 })
                else {
                    throw AviaryError(.invalidState, message: "This is no passphrase of a key.")
                }
                let key = try await file.publicKey(path: path, passphrase: passphrase)
                guard let blob = key.blob else { return SSHKeyState(needsPassphrase: true) }
                try await store.choose(
                    path: path, publicKey: blob, passphrase: passphrase,
                    now: EpochMicroseconds(Date().timeIntervalSince1970 * 1_000_000))
            }
            return try await state(project: request.project)
        } catch let error as AviaryError {
            throw error
        } catch {
            throw AviaryError(.internal, message: "The SSH key could not be kept.")
        }
    }

    private func state(project: String?) async throws -> SSHKeyState {
        let choice = try await store.choice()
        return SSHKeyState(
            path: choice?.path, fingerprint: choice.map { SSHKeyFile.fingerprint($0.publicKey) },
            hasPassphrase: choice?.hasPassphrase ?? false,
            problem: choice.flatMap { SSHKeyFile.problem($0.path) },
            macHasKey: await SSHKeyFile.hasKey(mac),
            projectUsesSSH: project.map(GitRemotes.useSSH(project:)) ?? false)
    }
}
