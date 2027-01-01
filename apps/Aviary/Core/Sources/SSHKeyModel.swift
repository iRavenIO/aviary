import AviaryKit
import Foundation
import Observation

/// The daemon call behind the SSH key of the runs.
public protocol SSHKeyClient: Sendable {
    func sshKey(_ request: SSHKeyRequest, passphrase: Data) async throws -> SSHKeyState
}

extension LiveDaemonClient: SSHKeyClient {
    public func sshKey(_ request: SSHKeyRequest, passphrase: Data) async throws -> SSHKeyState {
        try await perform(retry: request.action == .state) {
            try await $0.sshKey(request, passphrase: passphrase)
        }
    }
}

/// The SSH key a person chooses once for the runs.
@MainActor @Observable
public final class SSHKeyModel {
    /// Nil until the daemon answered.
    public private(set) var state: SSHKeyState?
    /// The file that waits for its passphrase.
    public private(set) var waitingPath: String?
    /// The text of the passphrase field. Empty after every call.
    public var passphrase = ""
    public private(set) var isBusy = false
    public private(set) var errorText: String? {
        didSet { AppLog.showed(errorText, on: "SSHKeyModel") }
    }
    @ObservationIgnored private let client: (any SSHKeyClient)?

    public init(client: (any SSHKeyClient)?) { self.client = client }

    public var isAvailable: Bool { client != nil }

    public func refresh() async {
        await send(SSHKeyRequest(.state))
    }

    public func choose(path: String) async {
        waitingPath = nil
        passphrase = ""
        await send(SSHKeyRequest(.choose, path: path))
    }

    /// Sends the file again, with the passphrase typed for it.
    public func confirmPassphrase() async {
        guard let path = waitingPath, !passphrase.isEmpty else { return }
        await send(SSHKeyRequest(.choose, path: path))
    }

    public func cancel() {
        waitingPath = nil
        passphrase = ""
        errorText = nil
    }

    public func remove() async {
        cancel()
        await send(SSHKeyRequest(.remove))
    }

    private func send(_ request: SSHKeyRequest) async {
        guard let client, !isBusy else { return }
        isBusy = true
        errorText = nil
        let typed = request.action == .choose ? passphrase : ""
        var bytes = Data(typed.utf8)
        passphrase = ""
        defer {
            CredentialsModel.wipe(&bytes)
            isBusy = false
        }
        do {
            let answer = try await client.sshKey(request, passphrase: bytes)
            if answer.needsPassphrase {
                waitingPath = request.path
            } else {
                waitingPath = nil
                state = answer
            }
        } catch {
            errorText = CredentialsModel.sentence(error, redacting: typed.isEmpty ? nil : typed)
        }
    }

    /// What to say before a run starts in `folder`, when its Git needs an SSH key and none can
    /// be used.
    public static func notice(
        folder: String, client: (any SSHKeyClient)?
    ) async -> String? {
        guard let client,
            let state = try? await client.sshKey(
                SSHKeyRequest(.state, project: folder), passphrase: Data()),
            state.projectUsesSSH, !state.isReady
        else { return nil }
        return "This project uses Git over SSH, and no SSH key can be used. "
            + "Choose one in Settings, Keys."
    }
}
