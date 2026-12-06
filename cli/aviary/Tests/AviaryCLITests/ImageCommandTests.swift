import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

extension RunWorld {
    /// The services of the image commands: the fake daemon, a quick poll and a hand-driven
    /// signal source.
    func imageServices(
        reachable: Bool = true, signals: FakeSignalSource = FakeSignalSource(),
        pollInterval: TimeInterval = 0.01
    ) -> ImageServices {
        ImageServices(
            launcher: launcher(reachable: reachable), signals: { signals },
            pollInterval: pollInterval)
    }

    /// Parses `aviary image <arguments>` and runs the command with the fake services.
    func image(
        _ arguments: [String], reachable: Bool = true,
        signals: FakeSignalSource = FakeSignalSource(), pollInterval: TimeInterval = 0.01
    ) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["image"] + arguments)
        let services = imageServices(
            reachable: reachable, signals: signals, pollInterval: pollInterval)
        switch command {
        case let status as ImageCommand.Status:
            return await status.perform(in: context, services: services)
        case let list as ImageCommand.List:
            return await list.perform(in: context, services: services)
        case let logs as ImageCommand.Logs:
            return await logs.perform(in: context, services: services)
        case let build as ImageBuildCommand:
            return await build.perform(in: context, services: services)
        default:
            Issue.record("not an image command")
            return -1
        }
    }
}

enum ImageFixtures {
    static let buildId = "build_01J00000000000000000000000"
    static let newerId = "build_01J00000000000000000000001"

    static func build(
        _ id: String = buildId, state: BuildState = .running, failedStep: String? = nil
    ) -> BuildSummary {
        BuildSummary(
            id: id, kind: .project, projectId: "proj_1", agentId: "claude-code", trigger: .manual,
            state: state, failedStep: failedStep)
    }

    /// A log of five pieces of `cutPiece` bytes: 200 lines of 1000 bytes.
    static let longLog = String(repeating: String(repeating: "x", count: 999) + "\n", count: 200)
    /// A piece a daemon cut back to a line end: more than half the limit, less than all of it.
    static let cutPiece = 40_000

    static func current() -> ImageSummary {
        ImageSummary(
            kind: .project, agentId: "claude-code", projectId: "proj_1", version: 3,
            status: .ready, digest: "sha256:" + String(repeating: "a", count: 64),
            builtAt: 1_700_000_000_000_000)
    }
}

/// `aviary image status, list, logs` (plan task 14, ruling T14) against the fake daemon.
@Suite(.serialized) struct ImageCommandTests {
    // MARK: status

    @Test func statusPrintsTheFactsTheDaemonGives() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.imageStatus = ImageStatusReply(
                projectId: "proj_1", agentId: "claude-code", status: .buildFailed,
                current: ImageFixtures.current(), currentImageId: "img_1", inUse: 2,
                outdatedReasons: ["the guest changed"],
                activeBuild: ImageFixtures.build(),
                lastEndedBuild: ImageFixtures.build(
                    ImageFixtures.newerId, state: .failed, failedStep: "npm install"),
                runAction: "use version 3")
        }
        #expect(try await world.image(["status"]) == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        #expect(lines.first == "Status: Build failed")
        #expect(lines.contains("Project: proj_1"))
        #expect(lines.contains("Version: 3 (img_1)"))
        #expect(lines.contains("Built: 2023-11-14 22:13 UTC"))
        #expect(lines.contains("In use: 2"))
        #expect(lines.contains("Outdated: the guest changed"))
        #expect(lines.contains("Build: \(ImageFixtures.buildId) is running"))
        #expect(
            lines.contains("Last build: \(ImageFixtures.newerId) failed at step \"npm install\""))
        #expect(lines.last == "Runs: use version 3")
        let asked = world.daemon.state.withLock { $0.imageRequests }
        #expect(asked == [ImageRequest(projectRoot: world.project, agentId: "claude-code")])
    }

    @Test func statusWithoutAVersionSaysNone() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.imageStatus = ImageStatusReply(
                projectId: "proj_1", agentId: "claude-code", status: .missing,
                runAction: "start the first build and wait for it")
        }
        #expect(try await world.image(["status"]) == 0)
        #expect(world.stdout.contains("Status: Missing\n"))
        #expect(world.stdout.contains("Version: none\n"))
    }

    @Test func statusTextFromTheDaemonIsMadeSafe() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.imageStatus = ImageStatusReply(
                projectId: "proj_1", agentId: "claude-code", status: .ready,
                runAction: "use\u{1B}[31m red")
        }
        #expect(try await world.image(["status"]) == 0)
        #expect(!world.stdout.contains("\u{1B}"))
        #expect(world.stdout.contains("Runs: use red"))
    }

    @Test func statusRefusesAnAgentWithoutABundledDefinition() async throws {
        let world = try RunWorld()
        #expect(try await world.image(["status", "--agent", "other"]) == 64)
        #expect(world.daemon.state.withLock { $0.imageRequests }.isEmpty)
    }

    @Test func statusTakesCodex() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.imageStatus = ImageStatusReply(
                projectId: "proj_1", agentId: "codex", status: .missing,
                runAction: "start the first build and wait for it")
        }
        #expect(try await world.image(["status", "--agent", "codex"]) == 0)
        let asked = world.daemon.state.withLock { $0.imageRequests }
        #expect(asked == [ImageRequest(projectRoot: world.project, agentId: "codex")])
    }

    @Test func daemonErrorsKeepTheirExitCodes() async throws {
        let cases: [(AviaryError.Code, Int32)] = [
            (.configInvalid, 78), (.imageBuildFailed, 69), (.imageMissing, 69), (.notFound, 64),
            (.internal, 70),
        ]
        for (code, status) in cases {
            let world = try RunWorld()
            world.daemon.state.withLock { $0.imageError = AviaryError(code, message: "no") }
            #expect(try await world.image(["status"]) == status, "\(code)")
            #expect(world.stderr.contains("no"))
        }
    }

    @Test func aDaemonThatCannotStartGives75ForEveryCommand() async throws {
        for arguments in [
            ["status"], ["list"], ["logs"], ["logs", ImageFixtures.buildId], ["build"],
        ] {
            let world = try RunWorld()
            #expect(try await world.image(arguments, reachable: false) == 75, "\(arguments)")
            #expect(world.stderr.contains("the Aviary daemon is not available"))
        }
    }

    // MARK: list

    @Test func listPrintsBaseAndProjectImages() async throws {
        let world = try RunWorld()
        #expect(try await world.image(["list"]) == 0)
        // The fake daemon lists nothing.
        #expect(world.stdout == "Base images\n  none\n\nProject images\n  none\n")
    }

    /// Premium plan E2b: one base line per agent, sorted by agent; a base with no agent is shown
    /// under claude-code and only its newer line is kept.
    @Test func listShowsOneBaseLinePerAgent() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.images = [
                ImageSummary(kind: .base, agentId: "codex", version: 4, status: .ready),
                ImageSummary(kind: .base, agentId: "", version: 3, status: .ready),
                ImageSummary(kind: .base, agentId: "claude-code", version: 2, status: .outdated),
            ]
        }
        #expect(try await world.image(["list"]) == 0)
        let lines = world.stdout.split(separator: "\n").map(String.init)
        let bases = Array(lines[2...3])
        #expect(bases[0].hasPrefix("claude-code  3"))
        #expect(bases[1].hasPrefix("codex        4"))
        #expect(lines[4].isEmpty || lines[4] == "Project images")
        #expect(!world.stdout.contains("Outdated"))
    }

    // MARK: logs

    @Test func logsPrintsTheWholeLogOfAnEndedBuild() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.buildLogs[ImageFixtures.buildId] = Data("one\ntwo\n".utf8)
            $0.endedBuilds = [ImageFixtures.buildId]
        }
        #expect(try await world.image(["logs", ImageFixtures.buildId]) == 0)
        #expect(world.stdout == "one\ntwo\n")
    }

    @Test func logsWithoutAnIdTakesTheLatestBuildOfTheProject() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.builds = [
                ImageFixtures.build(), ImageFixtures.build(ImageFixtures.newerId, state: .failed),
            ]
            $0.buildLogs[ImageFixtures.newerId] = Data("new\n".utf8)
            $0.endedBuilds = [ImageFixtures.newerId]
        }
        #expect(try await world.image(["logs"]) == 0)
        #expect(world.stdout == "new\n")
    }

    @Test func logsWithNoBuildSaysSoAndExits64() async throws {
        let world = try RunWorld()
        #expect(try await world.image(["logs"]) == 64)
        #expect(world.stderr.contains("No build exists"))
    }

    @Test func logsOfAnUnknownBuildExits64() async throws {
        let world = try RunWorld()
        #expect(try await world.image(["logs", ImageFixtures.buildId]) == 64)
    }

    @Test func anImplausibleBuildIdIsRefusedBeforeTheDaemon() async throws {
        let world = try RunWorld()
        #expect(try await world.image(["logs", "../etc"]) == 64)
        #expect(world.daemon.state.withLock { $0.logReads }.isEmpty)
    }

    @Test func logsMakesEscapeSequencesSafe() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.buildLogs[ImageFixtures.buildId] = Data("a\u{1B}[2Jb\u{1B}]0;title\u{07}c\r\n".utf8)
            $0.endedBuilds = [ImageFixtures.buildId]
        }
        #expect(try await world.image(["logs", ImageFixtures.buildId]) == 0)
        #expect(world.stdout == "abc\n")
    }

    @Test func logsWithoutFollowStopsAtTheEndOfAVisibleLog() async throws {
        let world = try RunWorld()
        // The build still runs, and without -f the command does not wait for it.
        world.daemon.state.withLock { $0.buildLogs[ImageFixtures.buildId] = Data("so far\n".utf8) }
        #expect(try await world.image(["logs", ImageFixtures.buildId]) == 0)
        #expect(world.stdout == "so far\n")
    }

    /// C-9: a stored log the daemon hands out in pieces cut back to line ends, each more than
    /// half the limit. Without -f every piece is printed, not only the first.
    @Test func logsWithoutFollowPrintsEveryPieceOfALongLog() async throws {
        let world = try RunWorld()
        let text = ImageFixtures.longLog
        world.daemon.state.withLock {
            $0.buildLogs[ImageFixtures.buildId] = Data(text.utf8)
            $0.logChunkBytes = ImageFixtures.cutPiece
            $0.endedBuilds = [ImageFixtures.buildId]
        }
        #expect(try await world.image(["logs", ImageFixtures.buildId]) == 0)
        #expect(world.stdout == text)
    }

    /// C-9: with -f, pieces larger than half the limit are read at once, with no pause.
    @Test func followReadsLargePiecesWithoutAPause() async throws {
        let world = try RunWorld()
        let text = ImageFixtures.longLog
        world.daemon.state.withLock {
            $0.buildLogs[ImageFixtures.buildId] = Data(text.utf8)
            $0.logChunkBytes = ImageFixtures.cutPiece
            $0.endedBuilds = [ImageFixtures.buildId]
        }
        let start = Date()
        #expect(
            try await world.image(["logs", "-f", ImageFixtures.buildId], pollInterval: 5) == 0)
        #expect(Date().timeIntervalSince(start) < 4)
        #expect(world.stdout == text)
    }

    @Test func followEndsWhenTheBuildEnds() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.buildLogs[ImageFixtures.buildId] = Data("step 1\n".utf8)
        }
        let id = ImageFixtures.buildId
        let daemon = world.daemon
        let ender = Task {
            // The log grows, then the build ends.
            try? await Task.sleep(nanoseconds: 150_000_000)
            daemon.state.withLock { $0.buildLogs[id] = Data("step 1\nstep 2\n".utf8) }
            try? await Task.sleep(nanoseconds: 150_000_000)
            daemon.state.withLock { $0.endedBuilds = [id] }
        }
        #expect(try await world.image(["logs", "-f", id]) == 0)
        await ender.value
        #expect(world.stdout == "step 1\nstep 2\n")
        // It asked more than once: it followed.
        #expect(world.daemon.state.withLock { $0.logReads }.count > 2)
    }

    @Test func followKeepsACutLineUntilItIsWhole() async throws {
        let world = try RunWorld()
        let id = ImageFixtures.buildId
        world.daemon.state.withLock { $0.buildLogs[id] = Data("half".utf8) }
        let daemon = world.daemon
        let ender = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            daemon.state.withLock {
                $0.buildLogs[id] = Data("half done\n".utf8)
                $0.endedBuilds = [id]
            }
        }
        #expect(try await world.image(["logs", "-f", id]) == 0)
        await ender.value
        #expect(world.stdout == "half done\n")
    }
}
