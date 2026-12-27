import AviaryKit
import Foundation
import Testing

@testable import aviaryd

// Test gap 5: `browserSecret` through the daemon API. A malformed request and a
// secret that is not printable are refused, and no refusal holds the fake or the secret.

private func raw(_ call: (@escaping @Sendable (Data?, Data?) -> Void) -> Void) async
    -> (Data?, Data?)
{
    await withCheckedContinuation { continuation in
        call { payload, error in continuation.resume(returning: (payload, error)) }
    }
}

private func error(_ reply: (Data?, Data?)) -> AviaryError? {
    guard let data = reply.1 else { return nil }
    return try? XPCEnvelope.decode(AviaryError.self, from: data)
}

@Suite struct BrowserSecretAPITests {
    static let real = "Hunter2!realpw"
    static let fake = "Abcdef3-abcdef"
    static let run = "run_01HZY8K3W8Q5D7Y3M0V6J7T9QE"

    private func api() throws -> (DaemonAPI, ServeFixture) {
        let fixture = try ServeFixture(runs: FakeRuns(order: Shared([])), stored: [])
        return (DaemonAPI(services: fixture.services, state: ServeState()), fixture)
    }

    private func check(_ reply: (Data?, Data?), _ what: String) throws {
        let refused = try #require(error(reply), "\(what)")
        let text = refused.message + String(describing: refused)
        for value in [Self.real, "Hunter2", Self.fake, "\u{1}"] {
            #expect(!text.contains(value), "\(what): \(value)")
        }
        #expect(reply.0 == nil, "\(what)")
    }

    @Test func malformedAndUnprintableAreRefusedWithoutValues() async throws {
        let (api, fixture) = try api()
        defer { fixture.remove() }
        // Malformed: not JSON, a missing field, a wrong type. Each holds both values.
        let bodies = [
            #"{"runId":"\#(Self.run)","host":"example.com","secret":"\#(Self.real)","fake":"\#(Self.fake)""#,
            #"{"runId":"\#(Self.run)","host":"example.com","user":"","secret":"\#(Self.real)","fake":"\#(Self.fake)"}"#,
            #"{"runId":"\#(Self.run)","host":"example.com","user":"","secret":1,"fake":"\#(Self.fake)","target":"T1"}"#,
        ]
        for body in bodies {
            try check(
                await raw { api.browserSecret(request: Data(body.utf8), reply: $0) }, "malformed")
        }
        // Not printable: a control character in the secret.
        let request = BrowserSecretRequest(
            runId: Self.run, host: "example.com", user: "", fake: Self.fake + "a",
            secret: Self.real + "\u{1}", target: "T1")
        let data = try XPCEnvelope.encode(request)
        try check(await raw { api.browserSecret(request: data, reply: $0) }, "unprintable")
        // A good request reaches the service (here the default, not available), still without
        // a value in the refusal.
        let good = BrowserSecretRequest(
            runId: Self.run, host: "example.com", user: "", fake: Self.fake, secret: Self.real,
            target: "T1")
        let goodData = try XPCEnvelope.encode(good)
        try check(await raw { api.browserSecret(request: goodData, reply: $0) }, "unavailable")
    }
}
