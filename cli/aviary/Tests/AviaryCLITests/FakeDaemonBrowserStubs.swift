import AviaryKit
import Foundation

/// The browser calls of protocol 46. The command line has no browser command: each
/// call answers "not available".
extension FakeDaemon {
    private static func notAvailable(_ reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let made = XPCEnvelope.reply(
            Result<BrowserDoneReply, AviaryError>.failure(
                AviaryError(.invalidState, message: "No browser in this fake.")))
        reply(made.payload, made.error)
    }

    func browserState(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserWatch(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserFrames(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserInput(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserAction(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserDialogAnswer(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserFileChooserAnswer(
        request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        Self.notAvailable(reply)
    }
    func browserAuthAnswer(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserLock(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserSecret(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserSignIns(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
    func browserSignInsRemove(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        Self.notAvailable(reply)
    }
}
