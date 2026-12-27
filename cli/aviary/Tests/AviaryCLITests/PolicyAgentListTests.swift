import AviaryConfig
import AviaryKit
import AviaryTestSupport
import Foundation
import Synchronization
import Testing

@testable import aviary

/// A disabled agent is not listed, and `aviary config policy` prints
/// the warning for a model no agent offers.
@Suite struct PolicyAgentListTests {
    private func context(_ sandbox: ConfigSandbox, _ captured: Captured) -> CLIContext {
        CLIContext(
            homeDirectory: sandbox.home, currentDirectory: sandbox.home,
            environment: ConfigSandbox.environment([:]), physicalMemory: 16 << 30,
            temporaryDirectory: sandbox.temporary,
            writeOutput: { text in captured.output.withLock { $0 += text } },
            writeError: { text in captured.error.withLock { $0 += text } },
            readLine: { nil }, agentsFolder: ShimInstallerTests.bundledAgentsFolder)
    }

    private func policy(_ sandbox: ConfigSandbox, _ text: String) throws {
        try sandbox.write(text, to: sandbox.root + "/policy.yaml")
    }

    @Test func aDisabledAgentIsNotListed() throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        let captured = Captured(input: [])
        let context = context(sandbox, captured)
        #expect(AgentCatalog.listed(context) == ["claude-code", "codex"])
        try policy(
            sandbox,
            """
            {"schema": 1, "kind": "Policy", "id": "acme", "version": 1,
             "force": {"agents": {"codex": {"enabled": false}}}}
            """)
        #expect(AgentCatalog.listed(context) == ["claude-code"])
        // The whole catalog still knows it, so a run of it is refused with a plain message.
        #expect(AgentCatalog.load(context).ids == ["claude-code", "codex"])
    }

    @Test func thePolicyCommandPrintsTheOfferWarning() async throws {
        let sandbox = try CLISandbox()
        defer { sandbox.remove() }
        try policy(
            sandbox,
            """
            {"schema": 1, "kind": "Policy", "id": "acme", "version": 1,
             "allow": {"run.agent.model": ["opus", "no-such-model"]}}
            """)
        let captured = Captured(input: [])
        let status = await AviaryCLI.run(
            arguments: ["config", "policy", "--root", sandbox.root],
            context: context(sandbox, captured))
        let output = captured.output.withLock { $0 }
        #expect(status == ExitStatus.valid)
        #expect(output.contains("no agent offers the model no-such-model"))
        #expect(!output.contains("no agent offers the model opus"))
    }
}
