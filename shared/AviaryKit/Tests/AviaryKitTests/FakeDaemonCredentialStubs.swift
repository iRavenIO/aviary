import Foundation
@testable import AviaryKit

// The credential and Allow methods of M3 tasks 16 and 17. This fake does not serve them; each
// answers that it is not used.
extension FakeDaemon {
    private static var notServed: Data {
        try! XPCEnvelope.encode(AviaryError(.internal, message: "not used"))
    }

    func setCredential(
        request: Data, secret: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) { reply(nil, Self.notServed) }

    func removeCredential(slot: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.notServed)
    }

    func listCredentials(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.notServed)
    }

    func allowRule(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.notServed)
    }
}
