import AviaryKit
import AviaryTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import aviary

extension RunWorld {
    /// Parses `aviary image golden <arguments>` and runs it with the fake daemon. `answers` are
    /// the lines the person types; `signals` gives one source per call.
    func golden(
        _ arguments: [String], answers: [String] = [],
        signals: @escaping @Sendable () -> any SessionSignalSource = { FakeSignalSource() },
        exitWait: TimeInterval = 0.3
    ) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["image", "golden"] + arguments)
        var context = context
        let typed = Mutex(answers)
        context.readLine = {
            typed.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        }
        let services = ImageServices(
            launcher: launcher(), signals: signals, pollInterval: 0.01,
            standard: StandardDescriptors(
                input: stdinPipe.a, output: stdoutPipe.b, error: stderrPipe.b),
            exitWait: exitWait)
        switch command {
        case let new as ImageGoldenCommand.New:
            return await new.perform(in: context, services: services)
        case let edit as ImageGoldenCommand.Edit:
            return await edit.perform(in: context, services: services)
        case let list as ImageGoldenCommand.List:
            return await list.perform(in: context, services: services)
        case let tag as ImageGoldenCommand.Tag:
            return await tag.perform(in: context, services: services)
        case let delete as ImageGoldenCommand.Delete:
            return await delete.perform(in: context, services: services)
        default:
            Issue.record("not a golden image command")
            return -1
        }
    }
}

enum GoldenFixtures {
    static let first = CustomImageID(rawValue: "cimg_01J00000000000000000000001")!
    static let second = CustomImageID(rawValue: "cimg_01J00000000000000000000002")!
    static let third = CustomImageID(rawValue: "cimg_01J00000000000000000000003")!

    static func image(
        _ id: CustomImageID, tag: String?, version: String, path: String = "/p"
    ) -> CustomImageSummary {
        CustomImageSummary(
            id: id, agentId: "claude-code", projectId: "proj_1", projectPath: path,
            tag: tag.flatMap(CustomImageTag.init), version: version, sizeBytes: 1_500_000_000,
            createdAt: 1_700_000_000_000_000, inUse: false)
    }

    static let made = CreateCustomImageReply(imageId: first, version: "v0.0.1")
}

/// `aviary image golden` against the fake daemon.
@Suite(.serialized, .ownThreads) struct ImageGoldenCommandTests {
    // MARK: new and edit

    @Test func newWithYesCreatesAfterTheShellEnds() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock { $0.creates = [GoldenFixtures.made] }
        let status = try await world.golden(["new", "--tag", "py311", "--yes"])
        #expect(status == 0)
        let fake = world.daemon.golden.withLock { $0 }
        #expect(fake.started.count == 1)
        #expect(fake.started.first?.mode == .new)
        #expect(fake.started.first?.tag?.rawValue == "py311")
        #expect(fake.started.first?.projectRoot == world.project)
        #expect(fake.shells.count == 1)
        #expect(fake.createRequests.map(\.allowFoundFiles) == [false])
        #expect(fake.cancelled.isEmpty)
        #expect(world.stdout.contains("v0.0.1"))
        #expect(world.stdout.contains(GoldenFixtures.first.rawValue))
    }

    @Test func aTypedYesCreates() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock { $0.creates = [GoldenFixtures.made] }
        let status = try await world.golden(["new"], answers: ["y"])
        #expect(status == 0)
        #expect(world.stderr.contains("Create golden image?"))
        #expect(world.daemon.golden.withLock { $0.createRequests.count } == 1)
    }

    /// Negative: with no answer the session is cancelled and nothing is created.
    @Test func noAnswerCancelsTheSession() async throws {
        let world = try RunWorld()
        let status = try await world.golden(["new"])
        #expect(status == 0)
        let fake = world.daemon.golden.withLock { $0 }
        #expect(fake.createRequests.isEmpty)
        #expect(fake.cancelled == [fake.sessionId.rawValue])
        #expect(world.stderr.contains("No golden image was made"))
    }

    /// Negative: a tag the rule refuses never reaches the daemon.
    @Test(arguments: ["Bad", "a/b", "a..b", "-a", "", String(repeating: "a", count: 33), "é"])
    func aBadTagIsRefusedBeforeAnyCall(tag: String) async throws {
        let world = try RunWorld()
        let status = try await world.golden(
            ["new"] + (tag.isEmpty ? ["--tag", ""] : ["--tag=" + tag]) + ["--yes"])
        #expect(status == 64)
        #expect(world.connections.withLock { $0 } == 0)
        #expect(world.daemon.golden.withLock { $0.started.isEmpty })
    }

    /// Negative: an agent id of the wrong form never reaches the daemon.
    @Test func aBadAgentIsRefusedBeforeAnyCall() async throws {
        let world = try RunWorld()
        let status = try await world.golden(["new", "--agent", "Claude Code", "--yes"])
        #expect(status == 64)
        #expect(world.connections.withLock { $0 } == 0)
    }

    @Test func foundFilesNeedASecondAnswerAndAreShownSafely() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock {
            $0.creates = [
                CreateCustomImageReply(foundFiles: ["/root/.aws/credentials\u{1B}[2J"]),
                GoldenFixtures.made,
            ]
        }
        let status = try await world.golden(["new", "--yes"], answers: ["yes"])
        #expect(status == 0)
        #expect(
            world.daemon.golden.withLock { $0.createRequests.map(\.allowFoundFiles) }
                == [false, true])
        #expect(world.stderr.contains("/root/.aws/credentials"))
        #expect(!world.stderr.contains("\u{1B}"))
        #expect(world.stderr.contains("Create golden image anyway?"))
    }

    /// Negative: --yes does not cover found files; with no answer the session is cancelled.
    @Test func yesDoesNotCoverFoundFiles() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock {
            $0.creates = [CreateCustomImageReply(foundFiles: ["/root/.netrc"])]
        }
        let status = try await world.golden(["new", "--yes"])
        #expect(status == 0)
        let fake = world.daemon.golden.withLock { $0 }
        #expect(fake.createRequests.map(\.allowFoundFiles) == [false])
        #expect(fake.cancelled == [fake.sessionId.rawValue])
    }

    /// Negative: a privilege fault fails the command; nothing is saved.
    @Test func aPrivilegeFaultFails() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock {
            $0.creates = [CreateCustomImageReply(privilegeFault: "sudoers\u{7}")]
        }
        let status = try await world.golden(["new", "--yes"])
        #expect(status == 70)
        #expect(world.stderr.contains("root rights"))
        #expect(!world.stderr.contains("\u{7}"))
    }

    /// Negative: a session that fails to start is cancelled; its message is cleaned.
    @Test func aSessionThatFailsIsCancelled() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock {
            $0.statuses = [
                ImageSessionStatusReply(state: .starting),
                ImageSessionStatusReply(state: .failed, message: "no space\u{1B}[31m"),
            ]
        }
        let status = try await world.golden(["new", "--yes"])
        #expect(status == 70)
        let fake = world.daemon.golden.withLock { $0 }
        #expect(fake.statusCalls == 2)
        #expect(fake.shells.isEmpty)
        #expect(fake.cancelled == [fake.sessionId.rawValue])
        #expect(world.stderr.contains("no space"))
        #expect(!world.stderr.contains("\u{1B}"))
    }

    /// Negative: a termination while the shell is open cancels the session and creates nothing.
    @Test func aTerminationInTheShellCancels() async throws {
        let world = try RunWorld()
        world.daemon.state.withLock {
            $0.script = { fd in
                var buffer = [UInt8](repeating: 0, count: 4096)
                while Darwin.read(fd, &buffer, buffer.count) > 0 {}
                close(fd)
            }
        }
        /// Sends the termination as soon as the shell's session listens, so no clock decides
        /// whether it arrives.
        final class TerminateOnStart: SessionSignalSource, @unchecked Sendable {
            func start(_ deliver: @escaping @Sendable (SessionSignal) -> Void) {
                Task.detached { deliver(.terminate) }
            }
            func stop() {}
        }
        let waiting = FakeSignalSource()
        let shell = TerminateOnStart()
        let calls = Mutex(0)
        // No wait for the shell's exit: the session gives up on it at once.
        let status = try await world.golden(
            ["new", "--yes"],
            signals: {
                calls.withLock {
                    $0 += 1
                    return $0
                } == 1 ? waiting as any SessionSignalSource : shell
            }, exitWait: 0)
        #expect(status == 128 + SIGTERM)
        let fake = world.daemon.golden.withLock { $0 }
        #expect(fake.createRequests.isEmpty)
        #expect(fake.cancelled == [fake.sessionId.rawValue])
    }

    @Test func editByTagStartsFromTheNewestOfTheSeries() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock {
            $0.images = [
                GoldenFixtures.image(GoldenFixtures.first, tag: "py", version: "v0.1.10"),
                GoldenFixtures.image(GoldenFixtures.second, tag: "py", version: "v0.1.2"),
                GoldenFixtures.image(GoldenFixtures.third, tag: "node", version: "v0.2.0"),
            ]
            $0.creates = [GoldenFixtures.made]
        }
        let status = try await world.golden(["edit", "py", "--yes"])
        #expect(status == 0)
        let fake = world.daemon.golden.withLock { $0 }
        #expect(fake.listed.first?.projectRoot == world.project)
        #expect(fake.started.first?.mode == .edit)
        #expect(fake.started.first?.sourceId == GoldenFixtures.first)
    }

    @Test func editByIdNeedsNoList() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock { $0.creates = [GoldenFixtures.made] }
        let status = try await world.golden(
            ["edit", GoldenFixtures.second.rawValue, "--yes"], answers: [])
        #expect(status == 0)
        let fake = world.daemon.golden.withLock { $0 }
        #expect(fake.listed.isEmpty)
        #expect(fake.started.first?.sourceId == GoldenFixtures.second)
    }

    /// Negative: an unknown tag starts nothing.
    @Test func editOfAnUnknownTagStartsNothing() async throws {
        let world = try RunWorld()
        let status = try await world.golden(["edit", "nope", "--yes"])
        #expect(status == 64)
        #expect(world.stderr.contains("No golden image has the tag nope"))
        #expect(world.daemon.golden.withLock { $0.started.isEmpty })
    }

    /// Negative: text that is neither an id nor a tag never reaches the daemon.
    @Test func editOfNeitherIdNorTagIsRefused() async throws {
        let world = try RunWorld()
        let status = try await world.golden(["edit", "Not;A Tag", "--yes"])
        #expect(status == 64)
        #expect(world.connections.withLock { $0 } == 0)
    }

    // MARK: list, tag, delete

    @Test func listShowsTheVersionsAndCleansText() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock {
            $0.images = [
                GoldenFixtures.image(
                    GoldenFixtures.first, tag: "py", version: "v0.0.1", path: "/p\u{1B}[2Jx"),
                GoldenFixtures.image(GoldenFixtures.second, tag: nil, version: "v0.1.0"),
            ]
        }
        let status = try await world.golden(["list", "--all"])
        #expect(status == 0)
        #expect(world.daemon.golden.withLock { $0.listed.first?.projectRoot } == nil)
        let out = world.stdout
        #expect(out.contains("v0.0.1"))
        #expect(out.contains("1.5 GB"))
        #expect(out.contains(GoldenFixtures.second.rawValue))
        #expect(!out.contains("\u{1B}"))
        // Newest first within one agent and project.
        let lines = out.split(separator: "\n")
        #expect(
            lines.firstIndex { $0.contains("v0.1.0") }! < lines.firstIndex {
                $0.contains("v0.0.1")
            }!)
    }

    @Test func listOfNoImagesSaysSo() async throws {
        let world = try RunWorld()
        #expect(try await world.golden(["list"]) == 0)
        #expect(world.stdout.contains("No golden images."))
        #expect(world.daemon.golden.withLock { $0.listed.first?.projectRoot } == world.project)
    }

    @Test func tagRenamesAndRemoves() async throws {
        let world = try RunWorld()
        #expect(try await world.golden(["tag", GoldenFixtures.first.rawValue, "web"]) == 0)
        #expect(try await world.golden(["tag", GoldenFixtures.first.rawValue, "--remove"]) == 0)
        let renamed = world.daemon.golden.withLock { $0.renamed }
        #expect(renamed.map(\.newTag?.rawValue) == ["web", nil])
        #expect(renamed.allSatisfy { $0.imageId == GoldenFixtures.first })
    }

    /// Negative: a bad tag, a bad id, or both a tag and --remove never reach the daemon.
    @Test(arguments: [
        ["tag", "cimg_01J00000000000000000000001", "Web"],
        ["tag", "img_01J00000000000000000000001", "web"],
        ["tag", "cimg_01J00000000000000000000001", "web", "--remove"],
        ["tag", "cimg_01J00000000000000000000001"],
    ])
    func tagRefusesBadInput(arguments: [String]) async throws {
        let world = try RunWorld()
        #expect(try await world.golden(arguments) == 64)
        #expect(world.connections.withLock { $0 } == 0)
    }

    @Test func deleteWithYesDeletes() async throws {
        let world = try RunWorld()
        #expect(try await world.golden(["delete", GoldenFixtures.first.rawValue, "--yes"]) == 0)
        #expect(world.daemon.golden.withLock { $0.deleted } == [GoldenFixtures.first.rawValue])
    }

    /// Negative: without --yes and no terminal, nothing is deleted.
    @Test func deleteWithoutATerminalRefuses() async throws {
        let world = try RunWorld()
        #expect(try await world.golden(["delete", GoldenFixtures.first.rawValue]) == 64)
        #expect(world.stderr.contains("--yes"))
        #expect(world.connections.withLock { $0 } == 0)
    }

    /// Negative: a daemon refusal of a delete (in use) is one result line and status 70 or 78.
    @Test func deleteInUseReportsTheDaemonsSentence() async throws {
        let world = try RunWorld()
        world.daemon.golden.withLock {
            $0.changeError = AviaryError(.invalidState, message: "The image is in use.")
        }
        let status = try await world.golden(["delete", GoldenFixtures.first.rawValue, "--yes"])
        #expect(status != 0)
        #expect(world.stderr.contains("The image is in use."))
    }
}
