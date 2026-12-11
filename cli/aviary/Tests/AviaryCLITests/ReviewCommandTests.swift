import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import aviary

private let reviewRun = "run_01ARZ3NDEKTSV4RRFFQ69G5FAV"

/// The URLs the fake opener was asked to open.
final class OpenedURLs: Sendable {
    private let store = Mutex<[URL]>([])
    var list: [URL] { store.withLock { $0 } }
    func add(_ url: URL) { store.withLock { $0.append(url) } }
}

private func summary(
    stats: ChangeSetStats?, warning: String? = nil, total: Int? = nil
) -> ChangeSetSummary {
    let set = ChangeSet(
        id: "cs-1", runId: RunID(rawValue: reviewRun)!, checkpointN: 1, state: .pending,
        stats: stats, createdAt: 0)
    return ChangeSetSummary(
        changeSet: set, total: total ?? stats?.total ?? 0, warning: warning)
}

extension RunWorld {
    /// Runs `aviary review <id>` with an opener that records the URLs and answers `opens`.
    func review(
        _ id: String = reviewRun, opens: Bool = true, urls: OpenedURLs = OpenedURLs()
    ) async throws -> Int32 {
        let command = try AviaryCommand.parseAsRoot(["review", id])
        let review = try #require(command as? ReviewCommand)
        let services = ReviewServices(
            launcher: launcher(),
            open: { url in
                urls.add(url)
                return opens
            })
        return await review.perform(in: context, services: services)
    }
}

@Suite(.serialized) struct ReviewCommandTests {
    @Test func parsesTheRunIdAndNothingElse() throws {
        let command = try AviaryCommand.parseAsRoot(["review", "run_1"])
        #expect((command as? ReviewCommand)?.runId == "run_1")
        // With no run the command lists the runs with changes (premium plan, task C6).
        let bare = try AviaryCommand.parseAsRoot(["review"]) as? ReviewCommand
        #expect(bare?.runId == nil && bare?.list == false)
        #expect(throws: (any Error).self) {
            try AviaryCommand.parseAsRoot(["review", "run_1", "--apply"])
        }
    }

    @Test func theLineCountsEachKindAndOpensTheWindow() async throws {
        let world = try RunWorld()
        let stats = ChangeSetStats(
            added: 2, modified: 1, modeChanged: 1, deleted: 1, renamed: 1, typeChanged: 1,
            flagged: 2)
        world.daemon.changes.withLock { $0.sets[reviewRun] = [summary(stats: stats)] }
        let urls = OpenedURLs()
        #expect(try await world.review(urls: urls) == 0)
        #expect(
            world.stdout == """
                Run \(reviewRun): 7 files changed: 2 added, 1 modified, 1 deleted, 1 renamed, \
                1 mode changed, 1 type changed; 2 need attention.
                Review open in Aviary.

                """)
        #expect(urls.list.map(\.absoluteString) == ["aviary://review/\(reviewRun)"])
    }

    @Test func oneFileIsSingular() async throws {
        let world = try RunWorld()
        world.daemon.changes.withLock {
            $0.sets[reviewRun] = [summary(stats: ChangeSetStats(added: 1))]
        }
        #expect(try await world.review() == 0)
        #expect(world.stdout.contains("1 file changed: 1 added."))
    }

    @Test func noAppStillEndsWithStatusZeroAndSaysWhereToLook() async throws {
        let world = try RunWorld()
        world.daemon.changes.withLock {
            $0.sets[reviewRun] = [summary(stats: ChangeSetStats(modified: 3))]
        }
        #expect(try await world.review(opens: false) == 0)
        #expect(world.stdout.contains("3 files changed: 3 modified."))
        #expect(world.stdout.contains("Open Aviary and choose run \(reviewRun) in Runs"))
        #expect(world.stderr.isEmpty)
    }

    @Test func aRunWithoutAChangeSetHasNothingToReview() async throws {
        let world = try RunWorld()
        world.daemon.changes.withLock { $0.sets[reviewRun] = [] }
        let urls = OpenedURLs()
        #expect(try await world.review(urls: urls) == 0)
        #expect(world.stdout == "Run \(reviewRun) has no changes to review.\n")
        #expect(urls.list.isEmpty)
    }

    @Test func anUnknownRunIsAUsageErrorAndOpensNothing() async throws {
        let world = try RunWorld()
        let urls = OpenedURLs()
        #expect(try await world.review("run_missing", urls: urls) == 64)
        #expect(world.stderr.contains("No such run."))
        #expect(world.stdout.isEmpty)
        #expect(urls.list.isEmpty)
    }

    @Test func textFromTheDaemonIsMadeSafeForTheTerminal() async throws {
        let world = try RunWorld()
        let hostile = "kept \u{1B}[31mred\u{1B}]0;title\u{07} \u{202E}x\u{0}"
        world.daemon.changes.withLock {
            $0.sets[reviewRun] = [
                summary(stats: ChangeSetStats(added: 1), warning: hostile)
            ]
        }
        #expect(try await world.review() == 0)
        for scalar in world.stdout.unicodeScalars where scalar != "\n" {
            #expect(scalar.value >= 0x20 && scalar.value != 0x7F, "raw control in the output")
        }
        #expect(!world.stdout.contains("\u{1B}"))
    }

    @Test func anIdWithControlCharactersIsRefusedBeforeTheDaemon() async throws {
        let world = try RunWorld()
        #expect(try await world.review("run_\u{1B}[2J") == 64)
        #expect(world.daemon.changes.withLock { $0.asked }.isEmpty)
        #expect(world.stdout.isEmpty)
    }

    @Test func noDaemonIsStatus75() async throws {
        let world = try RunWorld()
        let command = try AviaryCommand.parseAsRoot(["review", reviewRun])
        let review = try #require(command as? ReviewCommand)
        let urls = OpenedURLs()
        let services = ReviewServices(
            launcher: world.launcher(reachable: false),
            open: { url in
                urls.add(url)
                return true
            })
        #expect(await review.perform(in: world.context, services: services) == 75)
        #expect(urls.list.isEmpty)
    }
}

@Suite struct ReviewURLTests {
    @Test func theURLNamesTheReviewHostAndTheRun() {
        #expect(ReviewURL.make(runId: reviewRun)?.absoluteString == "aviary://review/\(reviewRun)")
    }

    @Test func theIdIsOneEncodedSegment() {
        #expect(ReviewURL.make(runId: "a/b?c#d")?.absoluteString == "aviary://review/a%2Fb%3Fc%23d")
        #expect(ReviewURL.make(runId: "") == nil)
    }
}

@Suite(.serialized) struct ResultLineChangesTests {
    private func ended(_ world: RunWorld) async throws -> Int32 {
        world.daemon.state.withLock {
            $0.finalState = .completed
            $0.script = { fd in
                _ = TerminalSession.writeAll(fd, encode(.exit(code: 0, signal: 0)))
                close(fd)
            }
        }
        return try await world.run(["run", "--"])
    }

    @Test func theLineGainsTheCountAndTheReviewNote() async throws {
        let world = try RunWorld()
        world.daemon.changes.withLock {
            $0.sets["run_01"] = [summary(stats: ChangeSetStats(added: 8, modified: 4))]
        }
        #expect(try await ended(world) == 0)
        #expect(world.stderr.contains("\u{00B7} 12 files changed \u{00B7} review open in Aviary"))
    }

    @Test func noChangeSetLeavesTheLineAsItWas() async throws {
        let world = try RunWorld()
        world.daemon.changes.withLock { $0.sets["run_01"] = [] }
        #expect(try await ended(world) == 0)
        #expect(world.stderr.contains("finished in"))
        #expect(!world.stderr.contains("files changed"))
        #expect(!world.stderr.contains("review open"))
    }

    @Test func aDaemonThatCannotAnswerLeavesTheLineAsItWas() async throws {
        let world = try RunWorld()
        #expect(try await ended(world) == 0)
        #expect(world.stderr.contains("finished in"))
        #expect(!world.stderr.contains("review open"))
    }
}

@Suite(.serialized) struct ReviewMacSyncTests {
    private func noticeEvent(synced: Int, conflicts: [String], incomplete: Bool = false)
        -> Event
    {
        var event = MacCopyChange(
            runId: reviewRun, count: conflicts.count, paths: [], synced: synced,
            conflicts: conflicts, incomplete: incomplete
        ).event(at: 7)!
        event.id = 7
        return event
    }

    @Test func theSyncedCountAndTheConflictsAreShown() async throws {
        let world = try RunWorld()
        world.daemon.changes.withLock {
            $0.sets[reviewRun] = [summary(stats: ChangeSetStats(modified: 1))]
        }
        world.daemon.eventsFake.withLock {
            $0.events[reviewRun] = [
                noticeEvent(synced: 3, conflicts: ["/Users/me/project/a.txt"])
            ]
        }
        #expect(try await world.review() == 0)
        #expect(world.stdout.contains("Synced from the Mac: 3 files."))
        #expect(world.stdout.contains("Changed on both sides"))
        #expect(world.stdout.contains("  /Users/me/project/a.txt"))
        #expect(!world.stdout.contains("Some files were not checked"))
    }

    /// Stage E review, S2: a walk cut at its limit is said, not hidden.
    @Test func aCutWalkSaysSomeFilesWereNotChecked() async throws {
        let world = try RunWorld()
        world.daemon.changes.withLock {
            $0.sets[reviewRun] = [summary(stats: ChangeSetStats(modified: 1))]
        }
        world.daemon.eventsFake.withLock {
            $0.events[reviewRun] = [noticeEvent(synced: 2, conflicts: [], incomplete: true)]
        }
        #expect(try await world.review() == 0)
        #expect(
            world.stdout.contains(
                "Some files were not checked: the project is too large to watch fully."))
    }

    @Test func takeMacAsksTheDaemonForThatPath() async throws {
        let world = try RunWorld()
        let command = try AviaryCommand.parseAsRoot([
            "review", reviewRun, "--take-mac", "/Users/me/project/a.txt",
        ])
        let review = try #require(command as? ReviewCommand)
        let urls = OpenedURLs()
        let services = ReviewServices(
            launcher: world.launcher(), open: { _ in true })
        #expect(await review.perform(in: world.context, services: services) == 0)
        #expect(world.stdout.contains("Took the Mac's version of /Users/me/project/a.txt."))
        #expect(
            world.daemon.macSync.withLock { $0.taken }
                == [TakeMacVersionRequest(runId: reviewRun, path: "/Users/me/project/a.txt")])
        #expect(urls.list.isEmpty)
    }

    @Test func aRefusalFromTheDaemonIsReported() async throws {
        let world = try RunWorld()
        world.daemon.macSync.withLock {
            $0.error = AviaryError(.invalidState, message: "That file is not a conflict.")
        }
        let command = try AviaryCommand.parseAsRoot([
            "review", reviewRun, "--take-mac", "/Users/me/project/a.txt",
        ])
        let review = try #require(command as? ReviewCommand)
        let services = ReviewServices(launcher: world.launcher(), open: { _ in true })
        #expect(await review.perform(in: world.context, services: services) != 0)
        #expect(world.stderr.contains("not a conflict"))
    }
}
