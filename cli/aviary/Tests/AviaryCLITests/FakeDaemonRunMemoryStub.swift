import AviaryKit
import Foundation

extension FakeDaemon {
    /// The CLI does not read a run's memory; the fake daemon says so.
    func runMemory(runId: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<RunMemoryReply, AviaryError>.failure(
                AviaryError(.invalidState, message: "Not served by the fake daemon.")))
        reply(made.payload, made.error)
    }
}
