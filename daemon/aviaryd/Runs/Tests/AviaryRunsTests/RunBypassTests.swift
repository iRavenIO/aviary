import AviaryConfig
import AviaryGateway
import AviaryKit
import AviaryVM
import Foundation
import Testing

@testable import AviaryRuns

/// The bypass list: `run.network.tlsPassthrough` reaches the gateway's start, and a
/// credential rule for a bypass host fails the plan.
@Suite(.serialized) struct RunBypassTests {
    private static let handlers = RunGatewayHandlers(stopped: { _ in }, alert: { _ in })

    @Test func theListReachesTheStartOfTheHelpers() async throws {
        var network = GatewayRig.network()
        network.tlsPassthrough = ["*.bank.example", "pinned.example"]
        let plan = try RunNetworkPlan.make(network, agentCredentials: [])
        #expect(plan.bypass == ["*.bank.example", "pinned.example"])
        #expect(try RunNetworkPlan.make(GatewayRig.network(), agentCredentials: []).bypass.isEmpty)

        let rig = try await GatewayRig()
        let gateways = LiveRunGateways(
            plans: rig.plans, access: rig.fake.access, credentials: rig.credentials,
            records: rig.binding,
            countryTable: rig.home.appendingPathComponent("no-such-folder/geoip.bin"))
        let run = RunID(generator: ULIDGenerator())
        var noCountry = plan
        noCountry.blockCountries = []
        _ = try await gateways.prepare(
            noCountry, run: run, agentCredentials: [], handlers: Self.handlers)
        let entry = try #require(rig.plans.claim(.run(run), vm: VMID(rawValue: "vm-bp-0")))
        let start = entry.plan(
            vm: VMID(rawValue: "vm-bp-0"), macAddress: "02:00:00:00:00:01",
            helpersFolder: rig.home, sandboxFolder: rig.home, rulesFolder: rig.home
        ).start
        #expect(start.policy.bypass == ["*.bank.example", "pinned.example"])
        await rig.remove()
    }

    /// `run.network.recordBodies: false` travels from the run's settings to the record sink.
    @Test(arguments: [nil, true, false]) func recordBodiesReachesTheRecords(_ value: Bool?)
        async throws
    {
        var network = GatewayRig.network()
        network.recordBodies = value
        var plan = try RunNetworkPlan.make(network, agentCredentials: [])
        plan.blockCountries = []
        let rig = try await GatewayRig()
        let gateways = LiveRunGateways(
            plans: rig.plans, access: rig.fake.access, credentials: rig.credentials,
            records: rig.binding,
            countryTable: rig.home.appendingPathComponent("no-such-folder/geoip.bin"))
        let run = RunID(generator: ULIDGenerator())
        _ = try await gateways.prepare(
            plan, run: run, agentCredentials: [], handlers: Self.handlers)
        let vm = VMID(rawValue: "vm-rb-0")
        _ = try #require(rig.plans.claim(.run(run), vm: vm))
        #expect(rig.binding.bound[vm] == run)
        #expect(rig.binding.withoutBodies.withLock { $0.contains(vm) } == (value == false))
        await rig.remove()
    }

    /// Security negative test: a credential rule whose host a bypass pattern covers fails the
    /// plan with a message that names both, for a configuration rule and an agent's own rule.
    @Test func aCredentialRuleForABypassHostFailsThePlan() throws {
        for pattern in ["api.anthropic.com", "*.anthropic.com", "API.anthropic.com."] {
            var network = GatewayRig.network()
            network.tlsPassthrough = [pattern]
            #expect {
                _ = try RunNetworkPlan.make(network, agentCredentials: [])
            } throws: {
                let error = $0 as? AviaryError
                return error?.code == .configInvalid
                    && error?.message.contains("anthropic-messages") == true
                    && error?.message.contains(pattern) == true
            }
        }
        let own = AgentRules.builtIn(["anthropic-messages"], from: BuiltInRulesTests.shipped)
        #expect(throws: AviaryError.self) {
            _ = try RunNetworkPlan.make(
                ConfigRun.Network(mode: .open, tlsPassthrough: ["*.anthropic.com"]),
                agentRules: own, agentCredentials: [])
        }
        // A rule without a credential may share the host: it allows it in allowlist mode.
        var network = GatewayRig.network()
        network.tlsPassthrough = ["registry.npmjs.org", "*.other.example", "anthropic.com"]
        #expect(try RunNetworkPlan.make(network, agentCredentials: []).bypass.count == 3)
    }

    /// Security negative test: a rule whose host a bypass pattern covers and
    /// that limits methods, paths, the body size, WebSocket or the schema fails the plan, with
    /// a message that names the rule, the host and the pattern and says why. A host-wide rule
    /// for the same host stays allowed.
    @Test func aRuleWithLimitsForABypassHostFailsThePlan() throws {
        var limited: [ConfigRule] = [
            ConfigRule(host: "api.bank.example", id: "methods", methods: ["GET"]),
            ConfigRule(host: "api.bank.example", id: "paths", paths: ["/repos/x/*"]),
            ConfigRule(host: "api.bank.example", id: "body", maxRequestBytes: 10),
            ConfigRule(host: "api.bank.example", id: "socket", websocket: true),
            ConfigRule(host: "*.bank.example", id: "wild", methods: ["GET"]),
        ]
        var schema = ConfigRule(host: "api.bank.example", id: "schema")
        schema.schema = "s1"
        limited.append(schema)
        for rule in limited {
            let network = ConfigRun.Network(
                allow: [rule], mode: .allowlist, tlsPassthrough: ["*.bank.example"])
            #expect {
                _ = try RunNetworkPlan.make(network, agentCredentials: [])
            } throws: {
                let error = $0 as? AviaryError
                let message = error?.message ?? ""
                return error?.code == .configInvalid && message.contains(rule.id ?? "-")
                    && message.contains("*.bank.example") && message.contains("not inspected")
            }
        }
        let wide = ConfigRun.Network(
            allow: [ConfigRule(host: "api.bank.example", id: "wide")], mode: .allowlist,
            tlsPassthrough: ["*.bank.example"])
        #expect(try RunNetworkPlan.make(wide, agentCredentials: []).rules.map(\.id) == ["wide"])
        // The default body size is no limit of its own.
        let stated = ConfigRun.Network(
            allow: [
                ConfigRule(
                    host: "api.bank.example", id: "stated",
                    maxRequestBytes: Int(GatewayRule.defaultMaxRequestBytes))
            ], mode: .open, tlsPassthrough: ["*.bank.example"])
        #expect(try RunNetworkPlan.make(stated, agentCredentials: []).bypass == ["*.bank.example"])
    }

    /// Security negative test: `*.` and one label fails the plan.
    @Test func aBypassPatternOfOneLabelFailsThePlan() throws {
        for pattern in ["*.com", "*.io", "*.COM."] {
            let network = ConfigRun.Network(mode: .open, tlsPassthrough: [pattern])
            #expect {
                _ = try RunNetworkPlan.make(network, agentCredentials: [])
            } throws: {
                ($0 as? AviaryError)?.message.contains(pattern) == true
            }
        }
        for pattern in ["*.example.com", "*.github.io", "intranet"] {
            let network = ConfigRun.Network(mode: .open, tlsPassthrough: [pattern])
            #expect(try RunNetworkPlan.make(network, agentCredentials: []).bypass == [pattern])
        }
    }

    @Test func patternsOverlapOnlyWhenOneNameMatchesBoth() {
        let yes: [(String, String)] = [
            ("a.example", "a.example"), ("a.example", "*.example"), ("x.a.example", "*.example"),
            ("*.example", "*.a.example"), ("*.a.example", "*.example"), ("*.example", "*.EXAMPLE"),
        ]
        let no: [(String, String)] = [
            ("example", "*.example"), ("a.example", "b.example"), ("*.a.example", "*.b.example"),
            ("badexample", "*.example"), ("*.xample", "*.example"),
        ]
        for (a, b) in yes {
            #expect(BypassList.overlaps(a, b) && BypassList.overlaps(b, a), "\(a) \(b)")
        }
        for (a, b) in no {
            #expect(!BypassList.overlaps(a, b) && !BypassList.overlaps(b, a), "\(a) \(b)")
        }
    }
}
