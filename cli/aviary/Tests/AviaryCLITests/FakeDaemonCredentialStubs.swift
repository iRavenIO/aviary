import AviaryKit
import Foundation

/// What the fake daemon keeps for the credential methods (M3 task 17).
struct CredentialFake {
    /// Every `setCredential` call: the decoded request and the exact secret bytes.
    var sets: [(request: SetCredentialRequest, secret: Data)] = []
    var removed: [String] = []
    /// The slots the fake holds. `setCredential` adds one; `removeCredential` needs one.
    var slots: [CredentialSummary] = []
    /// When set, every credential method answers with this error.
    var error: AviaryError?
}

extension FakeDaemon {
    private static var notServed: Data {
        try! XPCEnvelope.encode(AviaryError(.internal, message: "not used"))
    }

    func setCredential(
        request: Data, secret: Data, reply: @escaping @Sendable (Data?, Data?) -> Void
    ) {
        let decoded = try! XPCEnvelope.decode(SetCredentialRequest.self, from: request)
        let failure = credentials.withLock { fake -> AviaryError? in
            fake.sets.append((decoded, secret))
            if let error = fake.error { return error }
            let summary = CredentialSummary(
                slot: decoded.slot, label: decoded.label, kind: decoded.kind,
                header: decoded.header?.lowercased() ?? "authorization", formatPrefix: "",
                hosts: decoded.hosts, placeholderPrefix: decoded.placeholderPrefix ?? "avx_ph_",
                hasSecret: true, createdAt: 0)
            fake.slots.removeAll { $0.slot == decoded.slot }
            fake.slots.append(summary)
            return nil
        }
        if let failure {
            reply(nil, try! XPCEnvelope.encode(failure))
            return
        }
        let saved = credentials.withLock { $0.slots.last { $0.slot == decoded.slot }! }
        reply(try! XPCEnvelope.encode(saved), nil)
    }

    func removeCredential(slot: String, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let failure = credentials.withLock { fake -> AviaryError? in
            fake.removed.append(slot)
            if let error = fake.error { return error }
            guard fake.slots.contains(where: { $0.slot == slot }) else {
                return AviaryError(
                    .notFound, message: "There is no credential slot with that name.")
            }
            fake.slots.removeAll { $0.slot == slot }
            return nil
        }
        if let failure {
            reply(nil, try! XPCEnvelope.encode(failure))
        } else {
            reply(try! XPCEnvelope.encode(CredentialRemoved(slot: slot)), nil)
        }
    }

    func listCredentials(reply: @escaping @Sendable (Data?, Data?) -> Void) {
        let (slots, error) = credentials.withLock { ($0.slots, $0.error) }
        if let error {
            reply(nil, try! XPCEnvelope.encode(error))
        } else {
            reply(try! XPCEnvelope.encode(slots), nil)
        }
    }

    func allowRule(request: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        reply(nil, Self.notServed)
    }
}
