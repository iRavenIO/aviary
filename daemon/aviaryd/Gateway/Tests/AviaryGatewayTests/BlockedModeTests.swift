import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryGateway

// Amendment C65: the network mode `blocked`. Only the agent's own rules hold; an Allow is
// refused; a switch that a helper does not take closes the gateway.

@Suite(.serialized) struct BlockedModeTests {
    private static let agent = GatewayRule(id: "anthropic-messages", host: "api.anthropic.com")
    private static let user = GatewayRule(id: "user-docs", host: "docs.example.org")

    @Test func aBlockedStartNamesOnlyTheAgentRulesItHolds() throws {
        let fake = try FakeGateway()
        let ghost = GatewayRule(id: "ghost", host: "ghost.example.org")
        let plan = fake.plan(
            rules: [Self.agent, Self.user], mode: .blocked,
            modeRules: GatewayModeRules(allowlist: [Self.agent, ghost]))
        #expect(plan.start.agentRuleIds == [Self.agent.id])
        let text = String(
            decoding: try GatewayWire.frame(.start(plan.start)).bytes.dropFirst(4),
            as: UTF8.self)
        #expect(text.contains(#""mode":"blocked""#))
        #expect(text.contains(#""agentRuleIds":["anthropic-messages"]"#))
        // Another mode sends no list, so an old helper reads the start as before.
        let allow = fake.plan(
            rules: [Self.agent], modeRules: GatewayModeRules(allowlist: [Self.agent]))
        let plain = String(
            decoding: try GatewayWire.frame(.start(allow.start)).bytes, as: UTF8.self)
        #expect(!plain.contains("agentRuleIds"))
    }

    /// Security negative test: a start whose list names a rule it does not hold, or one rule
    /// twice, is refused before it is written.
    @Test func aStartWithABadAgentRuleListIsRefused() {
        let policy = GatewayPolicy(rules: [Self.agent])
        for ids in [["ghost"], [Self.agent.id, Self.agent.id], ["Not An Id"]] {
            let start = GatewayStart(
                mode: .blocked, names: [Self.agent.host], policy: policy, agentRuleIds: ids)
            #expect(throws: GatewayWireError.self, "\(ids)") {
                try GatewayWire.frame(.start(start))
            }
        }
    }

    /// Security negative test: an Allow while blocked is refused with a clear message, and
    /// nothing reaches a helper. Back in allowlist the same Allow is taken.
    @Test func anAllowWhileBlockedIsRefused() async throws {
        let fake = try FakeGateway()
        let modes = GatewayModeRules(allowlist: [Self.agent])
        let (gateway, vm) = try await fake.start(
            fake.plan(rules: [Self.agent], modeRules: modes))
        defer { close(vm) }
        #expect(try gateway.push(setMode: .blocked) == .allowlist)
        #expect(try #require(gateway.livePolicy()).mode == .blocked)
        let error = #expect(throws: AviaryError.self) {
            try gateway.push(allowRule: Self.user)
        }
        #expect(error?.code == .invalidState)
        #expect(error?.message == RunGateway.allowWhileBlockedMessage)
        #expect(
            !String(decoding: fake.contents(.proxy, "control"), as: UTF8.self)
                .contains("allow-rule"))
        #expect(try #require(gateway.livePolicy()).rules.map(\.rule.id) == [Self.agent.id])
        #expect(try gateway.push(setMode: .allowlist) == .blocked)
        try gateway.push(allowRule: Self.user)
        await gateway.stop()
    }

    /// A switch to blocked takes the stricter order: the injector, then the proxy, then the
    /// netstack.
    @Test func aSwitchToBlockedGoesToTheInjectorFirst() async throws {
        let fake = try FakeGateway()
        let seen = Collector<GatewayHelper>()
        var options = FakeGateway.fastOptions
        options.onControlSend = { seen.add($0) }
        let (gateway, vm) = try await fake.start(fake.plan(mode: .open), options: options)
        defer { close(vm) }
        let before = seen.all.count
        try gateway.push(setMode: .blocked)
        #expect(Array(seen.all.dropFirst(before)) == [.injector, .proxy, .netstack])
        await gateway.stop()
    }

    /// Security negative test: a switch to blocked that a helper does not take stops the whole
    /// gateway, once; it is never left open.
    @Test func aFailedSwitchToBlockedFailsClosed() async throws {
        let fake = try FakeGateway()
        let (gateway, vm) = try await fake.start(fake.plan(mode: .open))
        defer { close(vm) }
        let pids = fake.pids
        kill(try #require(pids[.injector]), SIGKILL)
        var refused = false
        for _ in 0..<200 where !refused {
            do { try gateway.push(setMode: .blocked) } catch { refused = true }
            if !refused { try? await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(refused)
        #expect(await eventually { fake.stopped.all.count == 1 })
        #expect(await eventually { pids.values.allSatisfy(processIsGone) })
        #expect(gateway.livePolicy() == nil)
        #expect(throws: AviaryError.self) { try gateway.push(allowRule: Self.user) }
        await gateway.stop()
        #expect(fake.stopped.all.count == 1)
    }
}
