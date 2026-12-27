import AviaryKit

/// Opens connections to the browser channel of a run's VM.
/// `GuestChannels` conforms; a test passes a fake.
public protocol BrowserOpening: Sendable {
    /// One connection to port 1016. Throws for a build VM, a guest older than
    /// `GuestProtocol.firstBrowserProtocol` and when the connection fails.
    func openBrowser() async throws(AviaryError) -> any GuestConnection
}

extension GuestChannels: BrowserOpening {}
