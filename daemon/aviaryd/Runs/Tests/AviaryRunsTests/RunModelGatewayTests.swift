import AviaryConfig
import AviaryGateway
import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

// A run whose agent signs in at a model gateway. Its key is a secret at the trust boundary, so each
// guard has a negative test.

@Suite("A run behind a model gateway")
struct RunModelGatewayTests {
    static let address = "https://models.example.com/huginn"

    private static func launch(_ definition: AgentDefinition) throws -> RunAgentLaunch {
        RunAgentLaunch(
            displayName: definition.name, argv: definition.launchArgv,
            credentials: RunAgentCredential.from(definition),
            rules: AgentRules.builtIn(definition.rules, from: BuiltInRulesTests.shipped))
    }

    private static func applied(
        _ definition: AgentDefinition, _ address: String?, signIn: String? = nil,
        desktop: Bool = false
    ) throws -> (launch: RunAgentLaunch, config: FrozenRunConfig) {
        var launch = try launch(definition)
        var config = FrozenRunConfig(configHash: "hash-1")
        config.agentSignIn = signIn
        try RunModelGateway.apply(
            address.flatMap { RunModelGateway(address: $0, ceiling: 500) }, to: &launch,
            config: &config, desktop: desktop)
        return (launch, config)
    }

    @Test func theAgentReachesTheGatewayAndNoProvider() throws {
        for (definition, slot, variable, path, closed) in [
            (
                try AgentRulesCodexTests.claude(), "anthropic", "ANTHROPIC_AUTH_TOKEN",
                "/huginn/v1/messages", ["api.anthropic.com"]
            ),
            (
                try AgentRulesCodexTests.codex(), "openai", "AVIARY_MODEL_GATEWAY_KEY",
                "/huginn/v1/responses", ["api.openai.com", "chatgpt.com"]
            ),
        ] {
            let (launch, config) = try Self.applied(definition, Self.address)
            #expect(config.agentSignIn == "gateway-key")
            #expect(config.network.deny == closed)
            let credential = try #require(launch.credentials.first)
            #expect(launch.credentials.count == 1 && credential.slot == slot)
            #expect(credential.hosts == ["models.example.com"])
            #expect(credential.choices.map(\.environment) == [variable])
            #expect(credential.choices[0].hint?.contains(Self.address) == true)
            #expect(launch.rules.contains { $0.paths == [path] })
            for rule in RunModelGateway.named(launch.rules, run: "run_A") {
                #expect(rule.host == "models.example.com" && rule.schema != nil)
                #expect(rule.credential == slot)
                let gateway = try #require(rule.modelGateway)
                #expect(closed.contains(gateway.provider))
                #expect(gateway.base == "/huginn" && gateway.run == "run_A")
                #expect(gateway.ceiling == 500)
            }
        }
    }

    @Test func theAddressIsGivenToTheAgent() throws {
        let claude = try Self.applied(try AgentRulesCodexTests.claude(), Self.address)
        #expect(claude.launch.environment["ANTHROPIC_BASE_URL"] == Self.address)
        let codex = try Self.applied(try AgentRulesCodexTests.codex(), Self.address)
        let arguments = codex.launch.credentials[0].choices[0].launchArgs.joined()
        #expect(arguments.contains(#"base_url="\#(Self.address)/v1""#))
        #expect(!arguments.contains("{gateway}"))
    }

    /// Without an address nothing changes, and the key of a gateway is no way to sign in.
    @Test func withoutAnAddressTheProvidersStay() throws {
        let definition = try AgentRulesCodexTests.claude()
        let (launch, config) = try Self.applied(definition, nil)
        #expect(launch.rules == (try Self.launch(definition)).rules)
        #expect(
            launch.credentials.flatMap(\.choices).map(\.id)
                == ["api-key", "subscription", "claude-code-mac"])
        #expect(config.agentSignIn == nil && config.network.deny == nil)
        #expect(throws: AviaryError.self) {
            try Self.applied(definition, nil, signIn: "gateway-key")
        }
    }

    @Test func anotherWayIsRefusedWithAnAddress() throws {
        let definition = try AgentRulesCodexTests.claude()
        #expect(throws: AviaryError.self) {
            try Self.applied(definition, Self.address, signIn: "api-key")
        }
        #expect(throws: AviaryError.self) {
            try Self.applied(definition, "https://api.anthropic.com")
        }
        #expect(throws: AviaryError.self) {
            try Self.applied(definition, Self.address, desktop: true)
        }
    }

    /// A key that was stored for one address is not sent to another.
    @Test func theKeyIsForTheAddressItWasStoredFor() throws {
        let definition = try AgentRulesCodexTests.claude()
        func pick(_ hosts: [String]) throws -> RunSignIn.Pick {
            let credential = try Self.applied(definition, Self.address).launch.credentials[0]
            return try RunSignIn.pick(credential, wanted: "gateway-key") { slot in
                slot == "anthropic-gateway-key"
                    ? RunSignIn.Stored(
                        header: "authorization", format: "Bearer {secret}", hosts: hosts) : nil
            }
        }
        #expect(try pick(["models.example.com"]).slot == "anthropic-gateway-key")
        #expect(throws: AviaryError.self) { try pick(["other.example.com"]) }
    }

    @Test(arguments: [
        "http://models.example.com", "https://models.example.com:8443",
        "https://a@models.example.com", "https://models.example.com/x/",
        "https://models.example.com/x?y=1", "models.example.com", "",
    ])
    func anAddressThatIsNoneIsNotTaken(address: String) {
        #expect(RunModelGateway(address: address) == nil)
    }
}
