import AviaryKit

/// Opens connections to the SSH gate of a run's VM (desktop SSH plan, D3b). `GuestChannels`
/// conforms; a test passes a fake.
public protocol SSHOpening: Sendable {
    /// One connection to port 1017. Throws for a build VM, a guest older than
    /// `GuestProtocol.firstSSHProtocol` and when the connection fails.
    func openSSH() async throws(AviaryError) -> any GuestConnection
}

extension GuestChannels: SSHOpening {}
