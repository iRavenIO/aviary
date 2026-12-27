import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

private struct ListingAgent: SSHAgentClient {
    enum Mode {
        case keys(Int)
        case fails
        case hangs
        case deaf
    }
    var mode: Mode
    var isUsable: Bool { true }

    func exchange(_ message: [UInt8], limit: Duration) async throws(AviaryError) -> [UInt8] {
        let failed = AviaryError(.invalidState, message: "no agent")
        switch mode {
        case .keys(let count):
            return SSHAgentWire.identitiesMessage(
                (0..<count).map { SSHAgentWire.Identity(blob: [UInt8($0)], comment: []) })
        case .fails: throw failed
        case .hangs:
            do { try await Task.sleep(for: .seconds(100_000)) } catch { throw failed }
            throw failed
        // Answers late with a key, after the limit has passed.
        case .deaf:
            try? await Task.sleep(for: .seconds(100_000))
            return SSHAgentWire.identitiesMessage([
                SSHAgentWire.Identity(blob: [1], comment: [])
            ])
        }
    }
}

/// The run gets the socket only when the agent lists a key.
@Suite struct SSHStartTests {
    private func lists(_ mode: ListingAgent.Mode, limit: Duration = .seconds(600)) async -> Bool {
        await RunCoordinator.agentListsAKey(ListingAgent(mode: mode), limit: limit)
    }

    @Test func onlyAListedKeyCounts() async {
        #expect(await lists(.keys(1)))
        #expect(await lists(.keys(2)))
        #expect(!(await lists(.keys(0))))
        #expect(!(await lists(.fails)))
    }

    @Test func anAgentThatHangsIsGivenUp() async {
        #expect(!(await lists(.hangs, limit: .milliseconds(20))))
        #expect(!(await lists(.deaf, limit: .milliseconds(20))))
    }

    @Test(arguments: [0, 1])
    func aRunWithoutAKeyHasNoSocketAndSaysWhy(keys: Int) async throws {
        let w = World(
            context: AgentDefinition.Context(managedSettings: "/etc/claude-code/managed.json"),
            mcpFolder: "/nonexistent-aviary-test", sshAgent: ListingAgent(mode: .keys(keys)))
        w.config.set(FrozenRunConfig(configHash: "h"))
        w.vms.onStart.withLock { slot in
            slot = { channels in channels.helloProtocol.withLock { $0 = 17 } }
        }
        let started = try await w.startRunning()
        let flags = (w.vms.firstChannels?.sent ?? []).compactMap {
            if case .configureRun(let run) = $0 { return run.sshAgent }
            return nil
        }
        #expect(flags == [keys > 0])
        // The daemon log says it; the person is not told in each run.
        #expect(!started.warnings.contains(RunCoordinator.noSSHKeyMessage))
        let said = w.daemonLog.all.contains { $0.hasSuffix(RunCoordinator.noSSHKeyMessage) }
        #expect(said == (keys == 0))
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }
}
