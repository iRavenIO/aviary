import AviaryImages
import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Amendment C33: `run.agent.model` and `run.agent.effort` reach the agent's command line through
/// its definition, at start and at Resume, exactly once, and a stored value that fails the check
/// is never passed.
@Suite struct RunAgentModelTests {
    static let options = AgentModelOptions(
        modelArgs: ["--model", "{model}"], models: ["opus", "sonnet"],
        effortArgs: ["--effort", "{effort}"], effortLevels: ["low", "medium", "high"])

    static func argv(_ w: World) throws -> [String] {
        let channels = try #require(w.vms.firstChannels)
        guard case .configureRun(let configure)? = channels.sent.first else {
            Issue.record("expected configureRun")
            return []
        }
        return configure.argv
    }

    @Test func theArgumentsComeOnceAfterTheAgentsOwnAtStart() async throws {
        let w = World(modelOptions: Self.options)
        w.config.set(
            FrozenRunConfig(
                skipPermissions: true, configHash: "h", agentModel: "opus", agentEffort: "high"))
        let started = try await w.startRunning()
        #expect(
            try Self.argv(w) == [
                "claude", "--dangerously-skip-permissions", "--model", "opus", "--effort", "high",
                "--version",
            ])
        #expect(started.warnings.isEmpty)
        w.agentExits()
    }

    /// A retired key in the run's files gives a notice; the run starts and carries it.
    @Test func aRetiredKeyNoticeReachesTheRunsWarnings() async throws {
        let w = World(modelOptions: Self.options)
        w.config.set(
            FrozenRunConfig(
                configHash: "h",
                notices: ["auto.model is no longer used and was ignored."]))
        let started = try await w.startRunning()
        #expect(started.warnings == ["auto.model is no longer used and was ignored."])
        w.agentExits()
    }

    @Test func onlyTheSetValueIsPassedAndNoneMeansNoArguments() async throws {
        for (model, effort, expected) in [
            (String?.none, String?.none, ["claude", "--version"]),
            (
                "claude-opus-4-1[1m]", nil,
                ["claude", "--model", "claude-opus-4-1[1m]", "--version"]
            ),
            (nil, "low", ["claude", "--effort", "low", "--version"]),
        ] {
            let w = World(modelOptions: Self.options)
            w.config.set(FrozenRunConfig(configHash: "h", agentModel: model, agentEffort: effort))
            let started = try await w.startRunning()
            #expect(try Self.argv(w) == expected)
            #expect(started.warnings.isEmpty)
            w.agentExits()
        }
    }

    /// Security negative test: a value written into the project file by hand that would become
    /// an option, a second argument or anything outside the pattern is not passed; the run
    /// starts without it and says so in its warnings and the daemon log.
    @Test func aBadStoredValueIsNeverPassed() async throws {
        let badModels = [
            "-x", "--dangerously-skip-permissions", "a b", "opus=1", "--model=opus", "opus\n",
            "op\0us", "$(id)", "`id`", "a;b", "a|b", "a&b", "a'b", "a\"b", "a\\b", "~", "*",
            String(repeating: "a", count: 65), "\u{043E}pus", "\u{FF4F}pus", "opus\u{2010}4",
            "opus\u{00A0}", "",
        ]
        for bad in badModels {
            let w = World(modelOptions: Self.options)
            w.config.set(FrozenRunConfig(configHash: "h", agentModel: bad, agentEffort: "max"))
            let started = try await w.startRunning()
            #expect(try Self.argv(w) == ["claude", "--version"], "model \(bad.debugDescription)")
            #expect(started.warnings.count == 2)
            #expect(started.warnings.contains { $0.contains("run.agent.model is not valid") })
            #expect(started.warnings.contains { $0.contains("run.agent.effort is not one of") })
            #expect(w.daemonLogLines.contains { $0.contains("run.agent.model is not valid") })
            // The bad value itself is not echoed into a warning or the log.
            if !bad.isEmpty, bad != "~", bad != "*" {
                #expect(!started.warnings.contains { $0.contains(bad) })
            }
            w.agentExits()
        }
    }

    @Test func anAgentThatTakesNoSettingGetsNoArguments() async throws {
        let w = World()
        w.config.set(FrozenRunConfig(configHash: "h", agentModel: "opus", agentEffort: "high"))
        let started = try await w.startRunning()
        #expect(try Self.argv(w) == ["claude", "--version"])
        #expect(started.warnings.contains { $0.contains("takes no model setting") })
        #expect(started.warnings.contains { $0.contains("takes no effort setting") })
        w.agentExits()
    }

    /// A Resume reads the values anew, so a change saved while the first run ran holds for the
    /// resumed run; the arguments come once, before the resume arguments.
    @Test func aResumeGetsTheValuesOnceBeforeTheResumeArguments() async throws {
        let w = World(
            persist: RunResumeTests.persist, resumeArgs: RunResumeTests.resume,
            continueArgs: ["--continue"], modelOptions: Self.options)
        w.config.set(FrozenRunConfig(configHash: "h", agentModel: "sonnet"))
        let first = try await RunResumeTests.firstRun(
            w, files: [".claude/projects/-work/\(RunResumeTests.session).jsonl"])
        w.config.set(FrozenRunConfig(configHash: "h", agentModel: "opus", agentEffort: "medium"))
        w.vms.script.withLock { $0.collectFrames = RunResumeTests.frames([]) }
        let started = try await w.coordinator.start(RunResumeTests.resuming(w, first.rawValue))
        let argv = try RunResumeTests.argv(w, started.runId)
        #expect(
            argv == [
                "claude", "--model", "opus", "--effort", "medium", "--resume",
                RunResumeTests.session, "--user",
            ])
        #expect(argv.filter { $0 == "--model" }.count == 1)
        #expect(argv.filter { $0 == "--effort" }.count == 1)
        w.agentExits()
        _ = await w.coordinator.end(of: started.runId)
    }

    /// A change of the stored values after the start does not reach the running agent: it got
    /// its command line once.
    @Test func aRunningAgentKeepsItsCommandLine() async throws {
        let w = World(modelOptions: Self.options)
        w.config.set(FrozenRunConfig(configHash: "h", agentModel: "opus"))
        _ = try await w.startRunning()
        w.config.set(FrozenRunConfig(configHash: "h", agentModel: "sonnet", agentEffort: "low"))
        let channels = try #require(w.vms.firstChannels)
        let configures = channels.sent.filter {
            if case .configureRun = $0 { return true }
            return false
        }
        #expect(configures.count == 1)
        #expect(try Self.argv(w) == ["claude", "--model", "opus", "--version"])
        w.agentExits()
    }
}
