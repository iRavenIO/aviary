import AviaryCredentials
import AviaryKit
import Foundation
import Testing

@testable import AviaryGateway

// Amendment C16, ruling E32: `remove-rule` on the control channel and `RunGateway.push(removeRule:)`.
// The helpers are the fake scripts of `RunGatewayTests`; nothing leaves the temporary folder.

private func controlBytes(_ messages: [GatewayControl]) throws -> [UInt8] {
    try messages.flatMap { try GatewayWire.frame($0).bytes }
}

@Suite(.serialized) struct RemoveRuleTests {
    @Test func theRemoveRuleFrameHasTheTypeWordAndOneField() throws {
        let text = String(
            decoding: try GatewayWire.frame(.removeRule(id: "extra-1")).bytes.dropFirst(4),
            as: UTF8.self)
        #expect(text == #"{"version":1,"type":"remove-rule","body":{"id":"extra-1"}}"#)
    }

    /// The id rules are those of `allow-rule`: lower case letters, digits and hyphens, from 1
    /// to 64 bytes, starting with a letter or digit.
    @Test func aBadRuleIDIsRefusedBeforeItIsFramed() {
        for id in [
            "", "Upper", "-lead", "a b", "a_b", "é", String(repeating: "a", count: 65), "a\n",
        ] {
            #expect(throws: GatewayWireError.self, "id \(id.debugDescription)") {
                try GatewayWire.frame(.removeRule(id: id))
            }
        }
        #expect(throws: Never.self) {
            try GatewayWire.frame(.removeRule(id: String(repeating: "a", count: 64)))
        }
    }

    @Test func aRemoveRuleIsNotARecord() {
        let payload = Array(
            #"{"version":1,"type":"remove-rule","body":{"id":"x"}}"#.utf8)
        #expect(throws: GatewayWireError(.wrongChannel, "")) {
            try GatewayWire.decodeRecord(payload)
        }
    }

    @Test func aRuleAddedDuringTheRunIsRemovedFromTheProxyAndTheInjectorOnly() async throws {
        let fake = try FakeGateway()
        let start = fake.plan(rules: [GatewayRule(id: "own", host: "api.example.com")])
        let (gateway, vm) = try await fake.start(start)
        defer { close(vm) }
        let extra = GatewayRule(id: "extra", host: "example.com", port: 443)
        try gateway.push(allowRule: extra)
        let before = try #require(gateway.livePolicy())
        #expect(before.mode == .allowlist)
        #expect(before.rules.map(\.rule.id) == ["own", "extra"])
        #expect(before.rules.map(\.addedDuringRun) == [false, true])
        #expect(before.rules.map(\.removable) == [false, true])

        try gateway.push(removeRule: "extra")
        #expect(try #require(gateway.livePolicy()).rules.map(\.rule.id) == ["own"])
        await gateway.stop()

        let plan = GatewayControl.start(start.start)
        #expect(
            fake.contents(.netstack, "control")
                == (try controlBytes([plan, .stop(reason: nil)])))
        let expected = try controlBytes([
            plan, .allowRule(extra), .removeRule(id: "extra"), .stop(reason: nil),
        ])
        #expect(fake.contents(.proxy, "control") == expected)
        #expect(
            fake.contents(.injector, "control")
                == (try controlBytes([
                    .injectorConfig(start.injectorConfig), plan, .allowRule(extra),
                    .removeRule(id: "extra"), .stop(reason: nil),
                ])))
    }

    /// Security negative tests: nothing but a rule added during the run, without a credential,
    /// is taken out, and nothing is sent for a refused id.
    @Test func startRulesCredentialRulesUnknownIDsAndSecondRemovalsAreRefusedAndNotSent()
        async throws
    {
        let fake = try FakeGateway()
        let secret = try Secret(text: secretMarker)
        let credential = GatewayCredential(
            slot: "anthropic", header: "x-api-key",
            placeholder: "avx_ph_anthropic_0123456789abcdef", secret: secret)
        let rules = [
            GatewayRule(id: "claude", host: "api.anthropic.com", credential: "anthropic"),
            GatewayRule(id: "plain", host: "plain.example"),
        ]
        let (gateway, vm) = try await fake.start(
            fake.plan(credentials: [credential], rules: rules))
        defer { close(vm) }
        try gateway.push(allowRule: GatewayRule(id: "extra", host: "example.com"))

        for id in ["claude", "plain"] {
            let error = #expect(throws: AviaryError.self) { try gateway.push(removeRule: id) }
            #expect(error?.code == .invalidState, "\(id)")
        }
        let unknown = #expect(throws: AviaryError.self) { try gateway.push(removeRule: "nope") }
        #expect(unknown?.code == .notFound)
        let bad = #expect(throws: AviaryError.self) { try gateway.push(removeRule: "Bad Id") }
        #expect(bad?.code == .invalidState)
        #expect(
            try #require(gateway.livePolicy()).rules.map(\.rule.id) == ["claude", "plain", "extra"])

        try gateway.push(removeRule: "extra")
        let second = #expect(throws: AviaryError.self) { try gateway.push(removeRule: "extra") }
        #expect(second?.code == .notFound)
        await gateway.stop()

        let proxy = String(decoding: fake.contents(.proxy, "control"), as: UTF8.self)
        #expect(proxy.components(separatedBy: "remove-rule").count == 2)  // exactly one
        #expect(
            !proxy.contains(#""id":"claude"}"#)
                && !proxy.contains(#"remove-rule","body":{"id":"plain"#))
        #expect(fake.stopped.all.isEmpty)
    }

    @Test func aGatewayThatIsNotRunningRemovesNothing() async throws {
        let fake = try FakeGateway()
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        try gateway.push(allowRule: GatewayRule(id: "extra", host: "example.com"))
        await gateway.stop()
        #expect(gateway.livePolicy() == nil)
        let error = #expect(throws: AviaryError.self) { try gateway.push(removeRule: "extra") }
        #expect(error?.code == .invalidState)
        let proxy = String(decoding: fake.contents(.proxy, "control"), as: UTF8.self)
        #expect(!proxy.contains("remove-rule"))
    }

    /// A removal that cannot reach a helper must not leave the two helpers in disagreement: the
    /// gateway ends (fails closed). Whether the send fails or the helper's exit is seen first,
    /// the removal throws and the gateway stops once.
    @Test func aFailedSendFailsClosed() async throws {
        let fake = try FakeGateway()
        let (gateway, vm) = try await fake.start()
        defer { close(vm) }
        try gateway.push(allowRule: GatewayRule(id: "extra", host: "example.com"))
        let pids = fake.pids
        kill(try #require(pids[.injector]), SIGKILL)
        var refused = false
        for _ in 0..<200 where !refused {
            do { try gateway.push(removeRule: "extra") } catch {
                refused = true
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(refused)
        #expect(await eventually { fake.stopped.all.count == 1 })
        #expect(await eventually { pids.values.allSatisfy(processIsGone) })
        #expect(gateway.livePolicy() == nil)
        await gateway.stop()
    }

    @Test func theLivePolicyNamesSlotsAndTheModeButNeverASecret() async throws {
        let fake = try FakeGateway()
        let secret = try Secret(text: secretMarker)
        let credential = GatewayCredential(
            slot: "anthropic", header: "x-api-key",
            placeholder: "avx_ph_anthropic_0123456789abcdef", secret: secret)
        let (gateway, vm) = try await fake.start(
            fake.plan(
                credentials: [credential],
                rules: [
                    GatewayRule(id: "claude", host: "api.anthropic.com", credential: "anthropic")
                ]))
        defer { close(vm) }
        let policy = try #require(gateway.livePolicy())
        #expect(policy.credentialSlots == ["anthropic"])
        let text = "\(policy)"
        #expect(!text.contains(secretMarker) && !text.contains("avx_ph_"))
        await gateway.stop()
    }
}
