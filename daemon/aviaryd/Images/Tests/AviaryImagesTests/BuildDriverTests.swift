import AviaryConfig
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryImages

/// The report of a build that ran, or a recorded test failure.
private func report(_ outcome: GoldenBuildOutcome) -> BuildReport? {
    if case .built(let report) = outcome { return report }
    Issue.record("Expected a build, got \(outcome)")
    return nil
}

/// Builds once with the default image and returns the new version.
private func buildFirstVersion(_ h: BuildHarness) async throws -> Image {
    let first = try #require(
        report(try await h.builder.build(h.request(image: BuildHarness.image()))))
    #expect(first.outcome == .built)
    return try #require(first.image)
}

private func status(_ h: BuildHarness, key: String) async throws -> ImageStatus {
    let versions = try await h.versions()
    let builds = try await h.builds()
    return ImageStatusReport.evaluate(
        versions: versions, builds: builds, currentKey: key, maxAgeDays: 14, now: h.wall.now,
        vms: []
    ).status
}

@Suite(.timeLimit(.minutes(1))) struct BuildDriverTests {
    // MARK: Success

    @Test func theSuccessPathFillsEveryManifestField() async throws {
        let h = try await BuildHarness()
        let image = try BuildHarness.image()
        let outcome = try await h.builder.build(h.request(image: image))
        let built = try #require(report(outcome))
        #expect(built.outcome == .built)
        let version = try #require(built.image)
        #expect(version.current)
        #expect(version.state == .ready)
        #expect(version.version == 1)
        #expect(version.path == "images/project/\(version.id)")

        let key = try ImageKey.compute(
            ImageKey.Inputs(
                image: image, baseImageDigest: try #require(h.base.digest),
                guestBinarySHA256: h.guest.sha256))
        let versionFolder = try ImageStore(folder: h.folder).versionFolder(of: version)
        let disk = versionFolder.appendingPathComponent(VMManager.diskFileName)
        let manifest = try ImageManifest.read(fromFolder: versionFolder)
        #expect(manifest.id == version.id)
        #expect(manifest.version == 1)
        #expect(manifest.digest == (try DiskOps.sha256Hex(of: disk)))
        #expect(manifest.digest == version.digest)
        #expect(manifest.imageKey == key)
        #expect(version.imageKey == key)
        #expect(
            manifest.base
                == ImageManifest.BaseReference(
                    id: h.base.id, version: 1, digest: try #require(h.base.digest)))
        #expect(manifest.configSchema == 1)
        #expect(manifest.configHash == String(repeating: "a", count: 64))
        #expect(manifest.builtAt == version.builtAt)
        #expect(manifest.buildId == built.buildId.rawValue)
        #expect(manifest.durationMs >= 0)
        #expect(manifest.guestVersion == "0.1.0+cccccccccccc")
        #expect(manifest.agentVersion == "2.1.0", "the agent version comes from the base image")
        #expect(manifest.packages.installed.map(\.name) == ["bash", "zlib1g"])
        #expect(manifest.packages.installed.map(\.architecture) == ["arm64", "arm64"])
        #expect(manifest.packages.runtimes == ["node": "22.11.0"])
        // The real modes and bits from the guest, not a placeholder.
        #expect(
            manifest.setuid == [
                ImageManifest.SetuidFile(
                    path: "/usr/bin/crontab", mode: "2755", setuid: false, setgid: true),
                ImageManifest.SetuidFile(
                    path: "/usr/bin/passwd", mode: "4755", setuid: true, setgid: false),
                ImageManifest.SetuidFile(
                    path: "/usr/bin/sudo", mode: "4755", setuid: true, setgid: false),
            ])
        #expect(manifest.log == built.logBlob)
        let stored = try #require(version.manifest)
        #expect(
            stored == (try JSONDecoder().decode(RecordJSON.self, from: manifest.canonicalJSON())))

        // The log: console, step output and the driver's notes, with timestamps.
        let log = try h.logText(built.logBlob)
        #expect(log.contains(" console: Booting the fake guest\n"))
        #expect(log.contains(" step 1 stdout: ran image.packages.apt\n"))
        #expect(log.contains(" step 2 stderr: no newline\n"), "a partial line ends with its step")
        #expect(log.contains("aviaryd: Sealing version 1"))
        #expect(log.hasPrefix("2026-") || log.hasPrefix("2027-"))

        // Sealed in place; the build folder is gone.
        #expect(isImmutable(versionFolder))
        #expect(isImmutable(disk))
        #expect(h.children(versionFolder) == [VMManager.diskFileName, ImageManifest.fileName])
        #expect(h.children(h.folder.buildingImages).isEmpty)

        // The build row.
        let row = try #require(try await h.build(built.buildId))
        #expect(row.state == .succeeded)
        #expect(row.imageId == version.id)
        #expect(row.logBlob == built.logBlob)
        #expect(row.imageKey == key)
        #expect(row.startedAt != nil && row.endedAt != nil)
        #expect(row.failedStep == nil)

        // What the guest was told, in order.
        let session = try #require(h.host.last)
        #expect(
            session.stepNames == [
                "image.packages.apt", "install-runtime", "fetch-tool", "image.verify[0]",
                "agent.verify",
            ])
        #expect(
            session.sent.first.map { if case .configureBuild = $0 { true } else { false } } == true)
        #expect(
            Array(session.sent.suffix(3)) == [
                .collectManifest, .cleanImage(CleanImage(projectPath: BuildHarness.projectPath)),
                .poweroff,
            ])
        if case .provisionStep(let agent) = session.sent[5] {
            #expect(agent.script == "claude --version")
            #expect(agent.timeoutMs == 30 * 60 * 1000)
            #expect(agent.index == 5)
        } else {
            Issue.record("the agent's verify command is the last step")
        }
        #expect(session.stopCalls == 0)
        await h.remove()
    }

    @Test func configureBuildHoldsNoCredentialAndTheBuildVMNoShare() async throws {
        let h = try await BuildHarness()
        _ = try await buildFirstVersion(h)
        let session = try #require(h.host.last)
        guard case .configureBuild(let configure) = session.sent.first else {
            Issue.record("configureBuild comes first")
            return
        }
        #expect(configure.caCertificate == "")
        #expect(configure.environment.isEmpty)
        #expect(configure.buildId == session.request.buildId?.rawValue)
        let request = session.request
        #expect(request.role == .goldenBuild)
        #expect(request.seedDisk == nil)
        #expect(request.rosetta == false)
        #expect(request.runId == nil)
        #expect(request.imageId == .base(try #require(BaseImageID(rawValue: h.base.id))))
        #expect(request.sourceDisk == (try ImageStore(folder: h.folder).disk(of: h.base)))
        #expect(request.diskSize == 1 << 20, "the clone is grown to image.disk")
        #expect(request.cpuCount == 2, "builds use the Small profile")
        #expect(request.memorySize == 4 * gib)
        await h.remove()
    }

    // MARK: Step 1

    @Test func theSameKeyTwiceSkipsTheSecondBuild() async throws {
        let h = try await BuildHarness()
        let first = try await buildFirstVersion(h)
        let again = try await h.builder.build(h.request(image: BuildHarness.image()))
        guard case .reused(let reused) = again else {
            Issue.record("Expected the ready version to be reused, got \(again)")
            return
        }
        #expect(reused.id == first.id)
        #expect(reused.current)
        #expect(h.host.sessions.count == 1, "no second VM")
        #expect(try await h.builds().count == 1, "no second build row")
        #expect(try await h.versions().count == 1)
        await h.remove()
    }

    /// Builds version 1 with the default image, then version 2 with another verify command.
    /// Version 1 is superseded afterwards.
    private func buildTwoVersions(_ h: BuildHarness) async throws -> (Image, Image) {
        let first = try await buildFirstVersion(h)
        let second = try #require(
            report(
                try await h.builder.build(
                    h.request(image: BuildHarness.image(verify: ["other"]), keepVersions: 5))))
        #expect(second.outcome == .built)
        let versions = try await h.versions()
        #expect(versions.first { $0.id == first.id }?.state == .superseded)
        return (first, try #require(second.image))
    }

    @Test func aConfigurationChangedBackMakesTheEarlierVersionCurrentAgain() async throws {
        let h = try await BuildHarness()
        let (first, second) = try await buildTwoVersions(h)
        let again = try await h.builder.build(h.request(image: BuildHarness.image()))
        guard case .reused(let reused) = again else {
            Issue.record("Expected version 1 to be reused, got \(again)")
            await h.remove()
            return
        }
        #expect(reused.id == first.id)
        #expect(reused.current)
        #expect(reused.state == .ready)
        let versions = try await h.versions()
        #expect(versions.first { $0.id == first.id }?.current == true)
        #expect(versions.first { $0.id == first.id }?.state == .ready)
        #expect(versions.first { $0.id == second.id }?.current == false)
        #expect(versions.first { $0.id == second.id }?.state == .superseded)
        #expect(versions.count == 2, "nothing was built")
        #expect(h.host.sessions.count == 2, "no third VM")
        await h.remove()
    }

    @Test func aQueuedBuildReusesASupersededVersionAtItsTurn() async throws {
        let h = try await BuildHarness()
        let request = h.request(image: try BuildHarness.image(), keepVersions: 5)
        guard case .build(let first) = try await h.builder.resolve(request),
            case .build(let late) = try await h.builder.resolve(request)
        else {
            Issue.record("Both requests resolve to a build while nothing is built")
            await h.remove()
            return
        }
        let built = try await h.driver.submit(first)
        #expect(built.outcome == .built)
        let other = try #require(
            report(
                try await h.builder.build(
                    h.request(image: BuildHarness.image(verify: ["other"]), keepVersions: 5))))
        #expect(other.outcome == .built)
        // Version 1 is superseded now. The late job's turn comes and the driver itself reuses it.
        let skipped = try await h.driver.submit(late)
        #expect(skipped.outcome == .reused)
        #expect(skipped.image?.id == built.image?.id)
        #expect(h.host.sessions.count == 2, "no third VM")
        let current = try await h.versions().first(where: \.current)
        #expect(current?.id == built.image?.id)
        #expect(current?.state == .ready)
        await h.remove()
    }

    @Test func aSupersededVersionWhoseFolderIsGoneIsRebuilt() async throws {
        let h = try await BuildHarness()
        let (first, _) = try await buildTwoVersions(h)
        try DiskOps.deleteFolder(at: try ImageStore(folder: h.folder).versionFolder(of: first))
        let again = try #require(
            report(try await h.builder.build(h.request(image: BuildHarness.image()))))
        #expect(again.outcome == .built)
        #expect(again.image?.id != first.id)
        #expect(h.host.sessions.count == 3)
        await h.remove()
    }

    @Test func aVersionBeingDeletedIsNeverReused() async throws {
        let h = try await BuildHarness()
        let (first, _) = try await buildTwoVersions(h)
        let id = first.id
        try await h.database.write { db in
            try db.execute(
                sql: "UPDATE images SET state = 'deleting' WHERE id = ?", arguments: [id])
        }
        let again = try #require(
            report(
                try await h.builder.build(
                    h.request(image: BuildHarness.image(), keepVersions: 5))))
        #expect(again.outcome == .built)
        #expect(again.image?.id != first.id)
        // Retention after the build finishes the deletion that was under way.
        let left = try await h.versions().first { $0.id == id }
        #expect(left == nil || left?.state == .deleting)
        #expect(try await h.versions().first(where: \.current)?.id == again.image?.id)
        await h.remove()
    }

    @Test func aQueuedBuildWhoseKeyWasBuiltMeanwhileIsSkippedAtItsTurn() async throws {
        let h = try await BuildHarness()
        let request = h.request(image: try BuildHarness.image())
        guard case .build(let first) = try await h.builder.resolve(request),
            case .build(let second) = try await h.builder.resolve(request)
        else {
            Issue.record("Both requests resolve to a build while nothing is built")
            return
        }
        let built = try await h.driver.submit(first)
        #expect(built.outcome == .built)
        let skipped = try await h.driver.submit(second)
        #expect(skipped.outcome == .reused)
        #expect(skipped.image?.id == built.image?.id)
        #expect(h.host.sessions.count == 1)
        let row = try #require(try await h.build(second.buildId))
        #expect(row.state == .succeeded)
        #expect(row.imageId == built.image?.id)
        #expect(try h.logText(row.logBlob).contains("nothing is built"))
        await h.remove()
    }

    @Test func noImageSectionUsesTheBaseAndBuildsNothing() async throws {
        let h = try await BuildHarness()
        let outcome = try await h.builder.build(h.request(image: nil))
        #expect(outcome == .usesBase(h.base))
        #expect(h.host.sessions.isEmpty)
        #expect(try await h.builds().isEmpty)
        let choice = try await ImageStore(folder: h.folder).bootChoice(
            database: h.database, projectId: "demo", agentId: "claude-code", image: nil,
            guest: h.guest, maxAgeDays: 14, now: h.wall.now)
        #expect(choice == .boot(image: h.base, warning: nil))
        await h.remove()
    }

    /// Work plan T.9: the base is in the database, but its files are gone. Neither a run nor a
    /// build uses it, and both name the image and the command that builds it again.
    @Test func aBaseWhoseFilesAreGoneIsMissing() async throws {
        let h = try await BuildHarness()
        try FileManager.default.removeItem(
            at: h.folder.baseImageFolder(try #require(BaseImageID(rawValue: h.base.id))))
        let command = "aviary image build --agent claude-code"
        for image in [nil, try BuildHarness.image()] {
            do throws(AviaryError) {
                _ = try await h.builder.resolve(h.request(image: image))
                Issue.record("A build on a base with no files must be refused")
            } catch {
                #expect(error.code == .imageMissing)
                #expect(error.message.contains(h.base.id))
                #expect(error.message.contains(command))
            }
        }
        let choice = try await h.driver.store.bootChoice(
            database: h.database, projectId: "demo", agentId: "claude-code", image: nil,
            guest: h.guest, maxAgeDays: 14, now: h.wall.now)
        guard case .fail(let message) = choice else {
            Issue.record("a base with no files was chosen: \(choice)")
            return
        }
        #expect(message.contains(h.base.id))
        #expect(message.contains(command))
        await h.remove()
    }

    @Test func noBaseImageRefusesTheBuild() async throws {
        let h = try await BuildHarness()
        let baseID = h.base.id
        try await h.database.write { db in
            try db.execute(sql: "UPDATE images SET current = 0 WHERE id = ?", arguments: [baseID])
        }
        let image = try BuildHarness.image()
        do throws(AviaryError) {
            _ = try await h.builder.build(h.request(image: image))
            Issue.record("A build with no base image must be refused")
        } catch {
            #expect(error.code == .imageMissing)
        }
        #expect(try await h.builds().isEmpty)
        await h.remove()
    }

    // MARK: Free space

    @Test func freeSpaceBelowThirteenGigabytesRefusesWithTheMessage() async throws {
        let h = try await BuildHarness()
        h.free.set(13 * gib - 1)
        let image = try BuildHarness.image()
        do throws(AviaryError) {
            _ = try await h.builder.build(h.request(image: image))
            Issue.record("A build below 13 GB free must be refused")
        } catch {
            #expect(error.code == .capacity)
            #expect(error.message.contains("A build needs at least 13.0 GB free"))
            #expect(error.message.contains(FreeSpace.whatToDelete))
        }
        #expect(h.host.sessions.isEmpty)
        #expect(try await h.builds().isEmpty, "a refusal records no build")

        // Space that runs out while the build waits refuses it at its turn.
        h.free.set(50 * gib)
        guard
            case .build(let job) = try await h.builder.resolve(
                h.request(image: BuildHarness.image()))
        else {
            Issue.record("resolves to a build")
            return
        }
        h.free.set(12 * gib)
        let refused = try await h.driver.submit(job)
        #expect(refused.outcome == .failed)
        #expect(refused.failedStep == BuildDriver.freeSpaceStep)
        #expect(h.host.sessions.isEmpty)
        let row = try #require(try await h.build(job.buildId))
        #expect(row.state == .failed)
        #expect(try h.logText(row.logBlob).contains("13.0 GB"))
        await h.remove()
    }

    // MARK: Failures

    @Test func aStepExitingOneGivesBuildFailedAndLeavesThePreviousVersionCurrent() async throws {
        let h = try await BuildHarness()
        let first = try await buildFirstVersion(h)
        h.host.set(GuestScript(exitCodes: ["broken": 1]))
        let image = try BuildHarness.image(steps: [("broken", "exit 1"), ("after", "echo")])
        let failed = try #require(report(try await h.builder.build(h.request(image: image))))
        #expect(failed.outcome == .failed)
        #expect(failed.failedStep == "broken")
        #expect(failed.message == "The step exited with code 1.")

        let versions = try await h.versions()
        #expect(versions.map(\.id) == [first.id], "no partial image is listed")
        #expect(versions.first?.current == true)
        #expect(h.children(h.folder.projectImages) == [first.id])
        #expect(h.children(h.folder.buildingImages).isEmpty, "no folder is left")

        let row = try #require(try await h.build(failed.buildId))
        #expect(row.state == .failed)
        #expect(row.failedStep == "broken")
        #expect(row.imageId == nil)
        #expect(row.endedAt != nil)
        let log = try h.logText(row.logBlob)
        #expect(log.contains("ran broken"))
        #expect(log.contains("The build failed at step \"broken\": The step exited with code 1."))
        #expect(log.contains("the previous version, if any, stays current"))

        let session = try #require(h.host.last)
        #expect(!session.stepNames.contains("after"), "the build stops at the failing step")
        #expect(!session.sent.contains(.collectManifest))
        #expect(session.stopCalls == 1, "the VM is stopped")
        #expect(try await status(h, key: try #require(row.imageKey)) == .buildFailed)
        await h.remove()
    }

    @Test func aCancelMidStepGivesTheSame() async throws {
        let h = try await BuildHarness()
        let first = try await buildFirstVersion(h)
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let image = try BuildHarness.image(steps: [("slow", "sleep 600")])
        let request = h.request(image: image)
        let task = Task { try await h.builder.build(request) }
        #expect(await eventually { h.host.sessions.count == 2 })
        let session = try #require(h.host.last)
        #expect(await eventually { session.stepNames.contains("slow") })
        task.cancel()
        let cancelled = try #require(report(try await task.value))
        #expect(cancelled.outcome == .cancelled)
        #expect(cancelled.failedStep == "slow")

        let versions = try await h.versions()
        #expect(versions.map(\.id) == [first.id])
        #expect(versions.first?.current == true)
        #expect(h.children(h.folder.buildingImages).isEmpty)
        let row = try #require(try await h.build(cancelled.buildId))
        #expect(row.state == .cancelled)
        #expect(row.failedStep == "slow")
        #expect(try h.logText(row.logBlob).contains("The build was cancelled at step \"slow\"."))
        #expect(session.stopCalls == 1)
        #expect(try await status(h, key: try #require(row.imageKey)) == .buildFailed)
        await h.remove()
    }

    /// The pause for the log is written into the build's log, and a cancel still ends the VM.
    @Test func aBuildPausedForTheLogSaysSoAndCanBeCancelled() async throws {
        let h = try await BuildHarness()
        _ = try await buildFirstVersion(h)
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let request = h.request(image: try BuildHarness.image(steps: [("slow", "sleep 600")]))
        let task = Task { try await h.builder.build(request) }
        #expect(await eventually { h.host.sessions.count == 2 })
        let session = try #require(h.host.last)
        #expect(await eventually { session.stepNames.contains("slow") })
        session.pause(for: .log)
        try await Task.sleep(for: .seconds(2))
        task.cancel()
        let cancelled = try #require(report(try await task.value))
        #expect(cancelled.outcome == .cancelled)
        #expect(session.stopCalls == 1)
        let row = try #require(try await h.build(cancelled.buildId))
        #expect(try h.logText(row.logBlob).contains("Paused: Aviary could not write its log."))
        await h.remove()
    }

    /// The text names the real failure and where the Resume is.
    @Test func thePauseTextNamesTheFailure() {
        let text = { BuildDriver.pauseText([.log], logFailure: $0) ?? "" }
        #expect(text("a write did not return").contains("slow write"))
        #expect(text("the disk is nearly full: 1 bytes free").contains("the disk is full"))
        #expect(text("disk I/O error").contains("write error: disk I/O error"))
        for failure in [nil, "a write did not return", "disk I/O error"] {
            #expect(text(failure).contains("aviary image resume"))
        }
        #expect(BuildDriver.pauseText([.disk], logFailure: nil)?.contains("Resume") == false)
    }

    @Test func aDaemonDeathMidBuildIsFailedAsInterruptedAtTheRestart() async throws {
        let h = try await BuildHarness()
        let first = try await buildFirstVersion(h)
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let request = h.request(image: try BuildHarness.image(steps: [("slow", "sleep 600")]))
        let dying = Task { try await h.builder.build(request) }
        #expect(await eventually { h.host.sessions.count == 2 })
        let session = try #require(h.host.last)
        #expect(await eventually { session.stepNames.contains("slow") })
        let cut = try #require(
            try await h.database.read { db in try db.runningImageBuilds() }.first)
        let buildFolder = h.folder.buildFolder(try #require(BuildID(rawValue: cut.id)))
        #expect(exists(buildFolder.appendingPathComponent(BuildLog.fileName)))

        // A new daemon on the same folder: the old one's build is still marked running.
        let restarted = BuildHarness.makeDriver(
            folder: h.folder, database: h.database, host: h.host, clock: h.clock, wall: h.wall,
            free: h.free, notes: h.notes)
        let marked = try await restarted.recoverAfterRestart()
        #expect(marked == [cut.id])
        let row = try #require(try await h.database.read { db in try db.imageBuild(id: cut.id) })
        #expect(row.state == .failed)
        #expect(row.failedStep == "interrupted: aviaryd stopped")
        let log = try h.logText(row.logBlob)
        #expect(log.contains("ran image.packages.apt"), "the log so far is kept")
        #expect(log.hasSuffix("aviaryd: interrupted: aviaryd stopped\n"))
        #expect(!exists(buildFolder), "no folder")
        let versions = try await h.versions()
        #expect(versions.map(\.id) == [first.id])
        #expect(versions.first?.current == true)
        #expect(try await status(h, key: try #require(row.imageKey)) == .buildFailed)

        dying.cancel()
        _ = try? await dying.value
        await h.remove()
    }

    @Test func aStepThatNeverAnswersFailsAtItsTimeout() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let task = Task {
            try await h.builder.build(h.request(image: BuildHarness.image(steps: [("slow", "x")])))
        }
        #expect(await eventually { h.host.last?.stepNames.contains("slow") == true })
        #expect(await eventually { h.clock.sleepers(atLeast: .seconds(30 * 60)) > 0 })
        h.clock.advance(by: .seconds(30 * 60))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(h.host.last?.stopCalls == 0, "the step timeout plus its grace has not passed yet")
        h.clock.advance(by: .seconds(60))
        let failed = try #require(report(try await task.value))
        #expect(failed.outcome == .failed)
        #expect(failed.failedStep == "slow")
        #expect(failed.message == "No answer came within 31 min.")
        let log = try h.logText(failed.logBlob)
        #expect(log.contains(GuestChannels.noResponseMessage), "no response is only logged (Q9)")
        #expect(try await h.versions().isEmpty)
        await h.remove()
    }

    @Test func noHelloTimeoutFailsTheBuildOnItsOwn() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(helloDelay: .seconds(4 * 3600)))
        let task = Task { try await h.builder.build(h.request(image: BuildHarness.image())) }
        #expect(await eventually { h.clock.sleepers(atLeast: .seconds(3 * 3600)) > 0 })
        h.clock.advance(by: .seconds(4 * 3600))
        let built = try #require(report(try await task.value))
        #expect(built.outcome == .built, "a guest that answers late still builds")
        let log = try h.logText(built.logBlob)
        #expect(log.contains("No time limit applies"))
        #expect(log.contains(GuestChannels.noResponseMessage))
        await h.remove()
    }

    @Test func eachGuestRefusalStopsTheBuildAtItsStep() async throws {
        let cases: [(GuestScript, String)] = [
            (
                GuestScript(configureAnswer: .status(GuestStatus(state: "configureFailed"))),
                "configureBuild"
            ),
            (
                GuestScript(manifestAnswer: .status(GuestStatus(state: "manifestFailed"))),
                "collectManifest"
            ),
            (GuestScript(cleanAnswer: "cleanFailed"), "cleanImage"),
            (GuestScript(poweroff: .forced), "poweroff"),
        ]
        for (script, step) in cases {
            let h = try await BuildHarness()
            h.host.set(script)
            let failed = try #require(
                report(try await h.builder.build(h.request(image: BuildHarness.image()))))
            #expect(failed.outcome == .failed, "\(step)")
            #expect(failed.failedStep == step)
            #expect(try await h.versions().isEmpty, "\(step)")
            #expect(h.children(h.folder.buildingImages).isEmpty, "\(step)")
            #expect(h.children(h.folder.projectImages).isEmpty, "\(step)")
            await h.remove()
        }

        let h = try await BuildHarness()
        h.host.set(failStart: true)
        let failed = try #require(
            report(try await h.builder.build(h.request(image: BuildHarness.image()))))
        #expect(failed.failedStep == "start VM")
        #expect(failed.message == "The fake VM did not start.")
        #expect(h.children(h.folder.buildingImages).isEmpty)
        await h.remove()
    }

    @Test func keepVMKeepsTheFailedBuildsDiskForTwentyFourHours() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(exitCodes: ["broken": 2]))
        let image = try BuildHarness.image(steps: [("broken", "exit 2")])
        let failed = try #require(
            report(try await h.builder.build(h.request(image: image, keepVM: true))))
        #expect(failed.outcome == .failed)
        let buildFolder = h.folder.buildFolder(failed.buildId)
        #expect(exists(buildFolder.appendingPathComponent(VMManager.diskFileName)))
        #expect(try h.logText(failed.logBlob).contains("kept for 24 hours"))

        #expect(try await h.driver.sweepBuildFolders().isEmpty)
        h.wall.advance(byMicroseconds: 24 * 3600 * 1_000_000)
        #expect(try await h.driver.sweepBuildFolders() == [failed.buildId.rawValue])
        #expect(!exists(buildFolder))
        await h.remove()
    }

    // MARK: Retention and restart

    @Test func retentionKeepsTheCurrentThePreviousAndVersionsInUse() async throws {
        let h = try await BuildHarness()
        var built: [Image] = []
        for index in 0..<3 {
            let image = try BuildHarness.image(verify: ["check \(index)"])
            let result = try #require(report(try await h.builder.build(h.request(image: image))))
            built.append(try #require(result.image))
            if index == 0 {
                // A running VM booted from version 1 keeps it.
                let id = built[0].id
                try await h.database.write { db in
                    try VM(
                        id: db.allocateVMID(), kind: .run, imageId: AnyImageID(rawValue: id),
                        guest: .linux, state: .running, createdAt: 1
                    ).insert(db)
                }
            }
        }
        #expect(Set(try await h.versions().map(\.id)) == Set(built.map(\.id)))

        try await h.database.write { db in
            try db.execute(sql: "UPDATE vms SET state = 'stopped'")
        }
        let fourth = try #require(
            report(try await h.builder.build(h.request(image: BuildHarness.image(verify: ["4"])))))
        let remaining = try await h.versions().map(\.id)
        #expect(remaining == [try #require(fourth.image?.id), built[2].id])
        #expect(h.children(h.folder.projectImages).sorted() == remaining.sorted())
        await h.remove()
    }

    @Test func theRestartDeletesAVersionFolderThatNoRowRecords() async throws {
        let h = try await BuildHarness()
        let kept = try await buildFirstVersion(h)
        let orphan = h.folder.projectImageFolder(ImageID(generator: ULIDGenerator()))
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: orphan.appendingPathComponent(VMManager.diskFileName))
        try DiskOps.seal(folder: orphan)
        let stray = h.folder.buildFolder(BuildID(generator: ULIDGenerator()))
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)

        #expect(try await h.driver.recoverAfterRestart().isEmpty)
        #expect(!exists(orphan))
        #expect(!exists(stray), "a build folder with no build row goes")
        #expect(h.children(h.folder.projectImages) == [kept.id])
        await h.remove()
    }

    // MARK: Queue

    @Test func buildsRunOneAtATimeFirstInFirstOut() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let firstRequest = h.request(image: try BuildHarness.image(steps: [("slow", "x")]))
        let first = Task { try await h.builder.build(firstRequest) }
        #expect(await eventually { h.host.last?.stepNames.contains("slow") == true })

        h.host.set(GuestScript())
        let secondRequest = h.request(image: try BuildHarness.image(steps: [("quick", "x")]))
        let second = Task { try await h.builder.build(secondRequest) }
        #expect(await eventually { await h.driver.queue.waitingCount == 1 })
        let queued = try await h.builds().filter { $0.state == .queued }
        #expect(queued.count == 1, "the second build is recorded as queued")
        #expect(h.host.sessions.count == 1, "and starts no VM while the first runs")

        first.cancel()
        _ = try await first.value
        let done = try #require(report(try await second.value))
        #expect(done.outcome == .built)
        #expect(h.host.sessions.count == 2)
        await h.remove()
    }

    @Test func aBuildCancelledInTheQueueIsRecordedAsCancelled() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let first = Task {
            try await h.builder.build(h.request(image: BuildHarness.image(steps: [("slow", "x")])))
        }
        #expect(await eventually { h.host.last?.stepNames.contains("slow") == true })
        let waiting = Task {
            try await h.builder.build(h.request(image: BuildHarness.image(steps: [("b", "x")])))
        }
        #expect(await eventually { await h.driver.queue.waitingCount == 1 })
        waiting.cancel()
        let cancelled = try #require(report(try await waiting.value))
        #expect(cancelled.outcome == .cancelled)
        #expect(cancelled.failedStep == nil)
        #expect(h.host.sessions.count == 1)
        #expect(try await h.build(cancelled.buildId)?.state == .cancelled)
        first.cancel()
        _ = try await first.value
        await h.remove()
    }
}

@Suite(.timeLimit(.minutes(1))) struct GuestAnswersTests {
    @Test func aDeadlineThatHasPassedEndsTheWaitAtOnce() async {
        let answers = GuestAnswers(clock: TestClock())
        guard case .timedOut = await answers.next(timeout: .zero) else {
            Issue.record("a passed deadline times out")
            return
        }
        guard case .timedOut = await answers.next(timeout: .seconds(-5)) else {
            Issue.record("a negative wait times out")
            return
        }
    }

    @Test func anAnswerWaitingInTheQueueComesBeforeTheDeadline() async {
        let answers = GuestAnswers(clock: TestClock())
        answers.put(.ready)
        guard case .message(.ready) = await answers.next(timeout: .zero) else {
            Issue.record("the queued answer comes first")
            return
        }
        answers.finish()
        guard case .ended = await answers.next(timeout: .seconds(60)) else {
            Issue.record("a finished stream ends the wait")
            return
        }
    }

    @Test func theDeadlineEndsAWaitThatHasBegun() async {
        let clock = TestClock()
        let answers = GuestAnswers(clock: clock)
        let waiting = Task { await answers.next(timeout: .seconds(30)) }
        #expect(await eventually { clock.sleepers(atLeast: .seconds(30)) == 1 })
        clock.advance(by: .seconds(30))
        guard case .timedOut = await waiting.value else {
            Issue.record("the deadline ends the wait")
            return
        }
        answers.put(.ready)
        guard case .message(.ready) = await answers.next(timeout: .seconds(1)) else {
            Issue.record("an answer after a timeout is not lost")
            return
        }
    }
}
