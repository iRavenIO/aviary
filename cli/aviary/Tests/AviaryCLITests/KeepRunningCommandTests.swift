import AviaryKit
import Foundation
import Testing

@testable import aviary

/// `--keep-running`, `--restart` and `aviary keep-running`.
@Suite(.serialized) struct KeepRunningCommandTests {
    private func parsedRun(_ words: [String]) throws -> RunCommand {
        try #require(try AviaryCommand.parseAsRoot(["run"] + words) as? RunCommand)
    }

    @Test func keepRunningWithAgentArgumentsIsRefused() throws {
        let run = try parsedRun(["--keep-running", "--", "-p", "x"])
        #expect(run.refusal() == KeepRunningWords.argumentsRefusal)
        #expect(try parsedRun(["--keep-running", "--prompt", "hello"]).refusal() == nil)
    }

    @Test func anUnknownRestartRuleIsRefused() throws {
        let run = try parsedRun(["--keep-running", "--restart", "daily"])
        #expect(
            run.refusal()?.hasPrefix("--restart must be after-restart, always or never") == true)
    }

    @Test func theFlagsReachTheRequestAndTheNoticeIsPrintedOnce() async throws {
        let world = try RunWorld(environment: ["AVIARY_SYSTEM_POLICY": ""])
        _ = try await world.run(
            ["run", "--keep-running", "--restart", "always"], interactive: false)
        let request = try #require(world.daemon.state.withLock { $0.requests.first })
        #expect(request.keepRunning == true)
        #expect(request.restart == "always")
        let printed = world.stderr
        #expect(printed.components(separatedBy: KeepRunningWords.notice).count == 2, "\(printed)")
    }

    @Test func theNoticeOfNeverDoesNotSayThatTheRunComesBack() async throws {
        let world = try RunWorld(environment: ["AVIARY_SYSTEM_POLICY": ""])
        _ = try await world.run(
            ["run", "--keep-running", "--restart", "never"], interactive: false)
        #expect(world.stderr.contains("does not come back after a restart"))
        #expect(!world.stderr.contains(KeepRunningWords.notice))
    }

    @Test func restartWithoutKeepRunningIsRefusedAndNothingIsSent() async throws {
        let world = try RunWorld(environment: ["AVIARY_SYSTEM_POLICY": ""])
        let status = try await world.run(["run", "--restart", "always"], interactive: false)
        #expect(status == ExitStatus.usage)
        #expect(world.stderr.contains(KeepRunningWords.restartRefusal))
        #expect(world.daemon.state.withLock { $0.requests.isEmpty })
    }

    @Test func aLiveRunIsSwitched() async throws {
        let world = try RunWorld(environment: ["AVIARY_SYSTEM_POLICY": ""])
        #expect(try await world.run(["keep-running", "r1", "--restart", "never"]) == 0)
        #expect(try await world.run(["keep-running", "r1", "off"]) == 0)
        #expect(
            world.daemon.state.withLock { $0.kept } == [
                SetKeepRunningRequest(runId: "r1", on: true, rule: "never"),
                SetKeepRunningRequest(runId: "r1", on: false, rule: nil),
            ])
    }

    @Test func restartWithOffIsRefused() async throws {
        let world = try RunWorld(environment: ["AVIARY_SYSTEM_POLICY": ""])
        let status = try await world.run(["keep-running", "r1", "off", "--restart", "always"])
        #expect(status == ExitStatus.usage)
        #expect(world.daemon.state.withLock { $0.kept.isEmpty })
    }

    /// A run waits after a crash, a restart and, with the rule `always`, its agent's own end.
    @Test func everyRunThatWaitsIsListed() async throws {
        let world = try RunWorld(environment: ["AVIARY_SYSTEM_POLICY": ""])
        func run(_ id: String, _ state: RunState, _ keep: Bool) -> RunSummary {
            RunSummary(
                id: id, projectId: "p", agentId: "claude-code", state: state, cwd: "/p",
                profile: "standard", keepRunning: keep)
        }
        world.daemon.state.withLock {
            $0.runs = [
                run("waits-done", .completed, true), run("waits-cut", .interrupted, true),
                run("waits-failed", .failed, true), run("is-over", .completed, false),
            ]
        }
        #expect(try await world.run(["ps"]) == ExitStatus.valid)
        let out = world.stdout
        for id in ["waits-done", "waits-cut", "waits-failed"] {
            #expect(out.contains(id), "\(id)")
        }
        #expect(!out.contains("is-over"))
    }

    @Test func theListMarksKeptAndWaitingRuns() {
        let runs = [
            RunSummary(
                id: "a", projectId: "p", agentId: "claude-code", state: .running, cwd: "/p",
                profile: "standard", keepRunning: true, restartRule: .always),
            RunSummary(
                id: "b", projectId: "p", agentId: "claude-code", state: .interrupted,
                cwd: "/p", profile: "standard", keepRunning: true),
        ]
        let table = PsCommand.table(runs)
        #expect(table.contains("KEEP"))
        #expect(table.contains("waiting"))
        #expect(PsCommand.RunJSON(runs[0]).restart == "always")
    }
}
