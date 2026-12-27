import AviaryKit
import Foundation

extension FakeDaemon {
    /// The CLI does not switch a run's tools; the fake daemon says so.
    func runTools(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<RunToolsReply, AviaryError>.failure(
                AviaryError(.invalidState, message: "Not served by the fake daemon.")))
        reply(made.payload, made.error)
    }
}
