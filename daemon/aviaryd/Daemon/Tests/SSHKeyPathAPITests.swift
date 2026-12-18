import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns
@testable import aviaryd

/// The XPC call `sshKeyPath` (desktop SSH plan, D4, protocol 45): the path of the person's
/// private key and nothing else.
@Suite struct SSHKeyPathAPITests {
    private func ask(_ api: DaemonAPI) async -> (Data?, Data?) {
        await withCheckedContinuation { continuation in
            api.sshKeyPath { payload, error in continuation.resume(returning: (payload, error)) }
        }
    }

    private func api(
        _ keyPath: (@Sendable () throws(AviaryError) -> String)? = nil
    ) throws -> (DaemonAPI, ServeFixture) {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        var services = fixture.services
        if let keyPath { services.sshKeyPath = keyPath }
        return (DaemonAPI(services: services, state: ServeState()), fixture)
    }

    @Test func theReplyCarriesThePathOnly() async throws {
        let given: @Sendable () throws(AviaryError) -> String = { "/data/ssh/id_ed25519" }
        let (api, fixture) = try api(given)
        defer { fixture.remove() }
        let reply = await ask(api)
        #expect(reply.1 == nil)
        let decoded = try XPCEnvelope.decode(SSHKeyPathReply.self, from: try #require(reply.0))
        #expect(decoded.path == "/data/ssh/id_ed25519")
        let text = String(decoding: try #require(reply.0), as: UTF8.self)
        #expect(!text.contains("PRIVATE"))
    }

    /// Negative: with no key service, or a key folder the checks refuse, no path is given.
    @Test func aRefusedKeyGivesAnErrorAndNoPath() async throws {
        let (plain, plainFixture) = try api()
        defer { plainFixture.remove() }
        let missing = await ask(plain)
        #expect(missing.0 == nil)
        #expect(missing.1 != nil)

        let refusal: @Sendable () throws(AviaryError) -> String = {
            throw AviaryError(.invalidState, message: "The SSH key folder is not safe: x.")
        }
        let (unsafe, unsafeFixture) = try api(refusal)
        defer { unsafeFixture.remove() }
        let refused = await ask(unsafe)
        #expect(refused.0 == nil)
        let error = try XPCEnvelope.decode(AviaryError.self, from: try #require(refused.1))
        #expect(error.code == .invalidState)
    }
}
