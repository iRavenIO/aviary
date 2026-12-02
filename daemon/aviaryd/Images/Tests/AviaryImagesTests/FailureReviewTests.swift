import AviaryConfig
import AviaryKit
import AviaryStorage
import AviaryTelemetry
import AviaryVM
import Darwin
import Foundation
import GRDB
import Synchronization
import Testing

@testable import AviaryImages

// Review tests of plan task 23: build and VM failure paths. A test marked with a finding id
// (R23-n, R22-4) failed before its fix. The other tests strengthen coverage of GI-9 and
// ADR 0007.

// MARK: Fakes

/// The guest end of one control connection: says hello, reads the host's messages and calls
/// `onPoweroff` when `poweroff` arrives.
private final class ReviewGuest: Sendable {
    private let fd: Int32

    init(fd: Int32, onPoweroff: @escaping @Sendable () -> Void) {
        self.fd = fd
        let hello = GuestControlMessage.hello(
            GuestHello(
                protocolNumber: GuestProtocol.current, guestVersion: "0.1.0",
                os: "Ubuntu 24.04 LTS", bootTime: 1, imageId: ""))
        if let bytes = try? hello.frame().encoded() {
            _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        }
        DispatchQueue.global().async {
            var decoder = FrameDecoder()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let got = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if got < 0, errno == EINTR { continue }
                if got <= 0 { break }
                var input = buffer[0..<got]
                while let frame = try? decoder.next(from: &input) {
                    if let message = try? HostControlMessage.decode(frame: frame),
                        message == .poweroff
                    {
                        onPoweroff()
                    }
                }
            }
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }
}

private final class ReviewConnector: GuestConnector {
    private let onPoweroff: @Sendable () -> Void
    private let guests = Mutex<[ReviewGuest]>([])

    init(onPoweroff: @escaping @Sendable () -> Void) {
        self.onPoweroff = onPoweroff
    }

    func connect(to port: GuestPort) async throws(AviaryError) -> any GuestConnection {
        guard port == .control else {
            throw AviaryError(.invalidState, message: "The review guest does not listen there.")
        }
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw AviaryError(.internal, message: "socketpair failed")
        }
        let guest = ReviewGuest(fd: fds[1], onPoweroff: onPoweroff)
        guests.withLock { $0.append(guest) }
        return FileDescriptorConnection(adopting: fds[0])
    }
}

/// What the review driver does.
private enum ReviewDriverMode: Sendable {
    /// The framework reports an error stop as soon as the guest gets `poweroff`.
    case errorOnPoweroff
    /// `start()` waits until its task is cancelled.
    case startWaitsForCancel
}

private final class ReviewDriver: VMDriver {
    let fake: ReviewConnector
    var connector: any GuestConnector { fake }
    private let mode: ReviewDriverMode
    private let onStop: @Sendable (VMDriverStop) -> Void
    private let starts = Mutex(0)

    init(mode: ReviewDriverMode, onStop: @escaping @Sendable (VMDriverStop) -> Void) {
        self.mode = mode
        self.onStop = onStop
        fake = ReviewConnector(onPoweroff: {
            if mode == .errorOnPoweroff {
                onStop(.error("Virtualization.framework stopped the VM with an error."))
            }
        })
    }

    var startCalls: Int { starts.withLock { $0 } }

    func start() async throws(AviaryError) {
        starts.withLock { $0 += 1 }
        if mode == .startWaitsForCancel {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                throw AviaryError(.invalidState, message: "The start was cancelled.")
            }
        }
    }

    func stop() async throws(AviaryError) { onStop(.forced) }
    func pause() async throws(AviaryError) {}
    func resume() async throws(AviaryError) {}
}

private final class ReviewDriverFactory: VMDriverFactory {
    private let mode: ReviewDriverMode
    private let drivers = Mutex<[ReviewDriver]>([])

    init(mode: ReviewDriverMode) { self.mode = mode }

    var all: [ReviewDriver] { drivers.withLock { $0 } }

    func makeDriver(
        for configuration: LinuxVMConfiguration,
        onStop: @escaping @Sendable (VMDriverStop) -> Void
    ) throws(AviaryError) -> any VMDriver {
        let driver = ReviewDriver(mode: mode, onStop: onStop)
        drivers.withLock { $0.append(driver) }
        return driver
    }
}

/// An image builder whose `fetch` waits until the test opens it, so a test can act while a base
/// build is in its preparation.
private final class GatedImageBuilder: ImageBuilderTool {
    let inner = FakeImageBuilder()
    private let state = Mutex((entered: false, open: false))

    var entered: Bool { state.withLock { $0.entered } }
    func open() { state.withLock { $0.open = true } }

    func checkCanStart() throws(AviaryError) { try inner.checkCanStart() }

    func fetch(into folder: URL, log: @escaping ImageBuilderLog) async throws(AviaryError)
        -> OSImageDownload
    {
        state.withLock { $0.entered = true }
        while !state.withLock({ $0.open }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return try await inner.fetch(into: folder, log: log)
    }

    func convert(_ request: ConvertRequest, log: @escaping ImageBuilderLog)
        async throws(AviaryError)
    {
        try await inner.convert(request, log: log)
    }

    func seed(_ request: SeedRequest, log: @escaping ImageBuilderLog) async throws(AviaryError) {
        try await inner.seed(request, log: log)
    }
}

// MARK: Helpers

private func reviewReport(_ outcome: GoldenBuildOutcome) -> BuildReport? {
    if case .built(let report) = outcome { return report }
    Issue.record("Expected a build, got \(outcome)")
    return nil
}

private func reviewManager(_ h: BuildHarness, _ factory: ReviewDriverFactory) -> VMManager {
    VMManager(
        folder: h.folder, records: DatabaseVMRecords(database: h.database),
        driverFactory: factory,
        config: LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in }),
        budget: MemoryBudget(totalBytes: 64 * gib), freeBytes: { 50 * gib }, clock: TestClock())
}

private func runRequest(_ h: BuildHarness) throws -> VMStartRequest {
    VMStartRequest(
        role: .run, imageId: .base(try #require(BaseImageID(rawValue: h.base.id))),
        sourceDisk: try ImageStore(folder: h.folder).disk(of: h.base), cpuCount: 2,
        memorySize: 4 * gib)
}

private func baseBuildRow(_ id: BuildID, state: BuildState) -> ImageBuild {
    ImageBuild(
        id: id.rawValue, kind: .base, agentId: "claude-code", baseDefinition: "ubuntu-24.04",
        trigger: .manual, state: state)
}

@Suite(.timeLimit(.minutes(1))) struct FailureReviewTests {
    // MARK: Findings

    /// R23-1. Spec 8.4 step 8 and the ruling "one sender of poweroff": only a clean power-off
    /// lets a build seal its disk. `VMManager.performStop` reports `.poweredOff` for any stop
    /// that arrives inside the grace, a framework error included, so the build seals a disk
    /// whose VM crashed while shutting down.
    @Test func r23_1_anErrorStopInsideThePoweroffGraceIsNotACleanPowerOff() async throws {
        let h = try await BuildHarness()
        let factory = ReviewDriverFactory(mode: .errorOnPoweroff)
        let manager = reviewManager(h, factory)
        let vm = try await manager.start(try runRequest(h))
        _ = try await vm.channels.waitForHello()
        let reason = try await manager.stop(vm.id)
        #expect(reason != .poweredOff)
        #expect(ManagedBuildVM.outcome(of: reason) == .forced)
        await h.remove()
    }

    /// R23-2. A base build's staging folder has no `image_builds` row while its preparation runs
    /// (the row is written only by `driver.submit`). `sweepStaging`, which every base build calls
    /// at its start, deletes it from under the running preparation.
    @Test func r23_2_theStagingSweepLeavesAPreparationThatRuns() async throws {
        let h = try await BaseHarness()
        let tool = GatedImageBuilder()
        let builder = BaseImageBuilder(
            driver: h.driver, tool: tool, resources: h.resources, guest: h.guest)
        let first = Task { try await builder.build(h.request()) }
        #expect(await eventually { tool.entered })
        let staging = h.children(builder.stagingRoot)
        #expect(staging.count == 1, "the running preparation's staging folder")

        // What a second base build does first (BaseImages.swift:645).
        let swept = await builder.sweepStaging()
        tool.open()
        let outcome = try await first.value
        #expect(swept.isEmpty)
        #expect(outcome.report.outcome == .built, "\(outcome.report.message ?? "")")
        await h.remove()
    }

    /// R23-3. `sweepStaging` reads each build row with `try?`, so a read that fails counts as
    /// "no row" and the folder is deleted. A cancelled task makes the read fail, and the sweep
    /// then deletes the staging folder of a build that is running.
    @Test func r23_3_aFailedReadNeverDeletesTheStagingOfARunningBuild() async throws {
        let h = try await BaseHarness()
        let id = BuildID(generator: ULIDGenerator())
        try await h.database.write { db in try baseBuildRow(id, state: .running).insert(db) }
        let staging = h.builder.stagingFolder(id)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("seed".utf8).write(to: staging.appendingPathComponent("seed.iso"))

        let builder = h.builder
        let sweep = Task { () async -> [String] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await builder.sweepStaging()
        }
        let swept = await sweep.value
        #expect(swept.isEmpty)
        #expect(exists(staging))
        await h.remove()
    }

    /// R23-4. Spec 8.4: a cancelled build keeps its log and is recorded. A base build cancelled
    /// in its preparation writes its row from the cancelled task, and the database refuses a
    /// write from a cancelled task, so no row is left.
    @Test func r23_4_aBaseBuildCancelledInItsPreparationIsRecorded() async throws {
        let h = try await BaseHarness()
        let tool = GatedImageBuilder()
        let builder = BaseImageBuilder(
            driver: h.driver, tool: tool, resources: h.resources, guest: h.guest)
        let task = Task { try await builder.build(h.request()) }
        #expect(await eventually { tool.entered })
        task.cancel()
        tool.open()
        let outcome = try await task.value
        #expect(outcome.report.outcome == .cancelled)
        #expect(h.children(builder.stagingRoot).isEmpty)
        let rows = try await h.builds()
        #expect(rows.map(\.state) == [.cancelled])
        #expect(rows.first?.logBlob != nil)
        #expect(h.notes.all.isEmpty, "\(h.notes.all)")
        await h.remove()
    }

    /// R23-5. A VM start cancelled while the VM starts runs `undo` in the cancelled task. Its
    /// `updateVM(.stopped)` is refused, so the `vms` row stays `booting` until the next restart:
    /// the VM counts as in use, which keeps its image from retention and adds to In use.
    @Test func r23_5_aCancelledStartLeavesNoVMRowRunning() async throws {
        let h = try await BuildHarness()
        let factory = ReviewDriverFactory(mode: .startWaitsForCancel)
        let manager = reviewManager(h, factory)
        let request = try runRequest(h)
        let task = Task { try await manager.start(request) }
        #expect(await eventually { factory.all.first?.startCalls == 1 })
        task.cancel()
        let result = await task.result
        #expect(throws: (any Error).self) { try result.get() }
        #expect(await manager.runningVMs.isEmpty)
        let left = try await h.database.read { db in try db.vmsLeftRunning() }
        #expect(left.isEmpty, "\(left.map(\.state))")
        await h.remove()
    }

    /// R23-6. Spec 6.4: at restart the builds a dead daemon cut are marked failed; spec 8.6: a
    /// build that runs makes the status Building. A base build writes no `image_builds` row until
    /// its download, conversion and seed are done, so during that time the status does not say
    /// Building, and a daemon death then leaves nothing to mark failed. The same missing row is
    /// what lets R23-2 happen.
    @Test func r23_6_aBaseBuildInItsPreparationIsRecorded() async throws {
        let h = try await BaseHarness()
        let tool = GatedImageBuilder()
        let builder = BaseImageBuilder(
            driver: h.driver, tool: tool, resources: h.resources, guest: h.guest)
        let task = Task { try await builder.build(h.request()) }
        #expect(await eventually { tool.entered })
        let rows = try await h.builds()
        #expect(rows.count == 1)
        #expect(rows.first.map { $0.state == .queued || $0.state == .running } == true)
        tool.open()
        _ = try await task.value
        await h.remove()
    }

    /// R23-7. Spec 8.4: "A failed, cancelled or interrupted build ... deletes its folder (or
    /// keeps the build VM's disk for 24 hours with advanced.keepVM)". The restart deletes the
    /// folder of an interrupted build whatever `keepVM` said, since the setting is not recorded.
    @Test func r23_7_anInterruptedBuildWithKeepVMKeepsItsDisk() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let request = h.request(
            image: try BuildHarness.image(steps: [("slow", "sleep 600")]), keepVM: true)
        let dying = Task { try await h.builder.build(request) }
        #expect(await eventually { h.host.last?.stepNames.contains("slow") == true })
        let cut = try #require(
            try await h.database.read { db in try db.runningImageBuilds() }.first)
        let disk = h.folder.buildFolder(try #require(BuildID(rawValue: cut.id)))
            .appendingPathComponent(VMManager.diskFileName)
        #expect(exists(disk))

        let restarted = BuildHarness.makeDriver(
            folder: h.folder, database: h.database, host: h.host, clock: h.clock, wall: h.wall,
            free: h.free, notes: h.notes)
        _ = try await restarted.recoverAfterRestart()
        #expect(exists(disk))
        dying.cancel()
        _ = try? await dying.value
        await h.remove()
    }

    /// R23-8. Retention marks a version `deleting`, deletes its folder, then deletes its row, in
    /// three steps. A daemon death after the mark leaves the row and the whole sealed folder; the
    /// restart deletes only folders with no row, so both stay until a later build of the same
    /// line happens to retry them.
    @Test func r23_8_theRestartFinishesADeleteThatADaemonDeathCut() async throws {
        let h = try await BuildHarness()
        let first = try #require(
            reviewReport(try await h.builder.build(h.request(image: BuildHarness.image()))))
        let old = try #require(first.image)
        let second = try #require(
            reviewReport(
                try await h.builder.build(h.request(image: BuildHarness.image(verify: ["two"])))))
        #expect(second.outcome == .built)
        let oldFolder = try ImageStore(folder: h.folder).versionFolder(of: old)
        let oldID = old.id
        // The state just after retention's mark (BuildDriver.swift:867-875), then the death.
        try await h.database.write { db in
            try db.execute(
                sql: "UPDATE images SET state = 'deleting', current = 0 WHERE id = ?",
                arguments: [oldID])
        }
        _ = try await h.driver.recoverAfterRestart()
        let ids = try await h.versions().map(\.id)
        #expect(!ids.contains(oldID))
        #expect(!exists(oldFolder))
        await h.remove()
    }

    /// R23-9. ADR 0007: "A build does not start when free space is below ... Each refusal says
    /// what can be deleted." A build refused at its turn for space is stored as a failed build,
    /// so the image shows Build failed and a run with no earlier version is told to fix the
    /// image section, not to free space.
    @Test func r23_9_aSpaceRefusalAtTheTurnTellsTheRunWhatToDelete() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let firstRequest = h.request(image: try BuildHarness.image(steps: [("slow", "x")]))
        let first = Task { try await h.builder.build(firstRequest) }
        #expect(await eventually { h.host.last?.stepNames.contains("slow") == true })

        let image = try BuildHarness.image(steps: [("quick", "x")])
        let secondRequest = h.request(image: image)
        let second = Task { try await h.builder.build(secondRequest) }
        #expect(await eventually { await h.driver.queue.waitingCount == 1 })
        h.free.set(12 * gib)
        first.cancel()
        _ = try await first.value
        let refused = try #require(reviewReport(try await second.value))
        #expect(refused.failedStep == BuildDriver.freeSpaceStep)

        let key = try ImageKey.compute(
            ImageKey.Inputs(
                image: image, baseImageDigest: try #require(h.base.digest),
                guestBinarySHA256: h.guest.sha256))
        let status = ImageStatusReport.evaluate(
            versions: try await h.versions(), builds: try await h.builds(), currentKey: key,
            maxAgeDays: 14, now: h.wall.now, vms: [])
        #expect(status.status != .buildFailed, "a capacity refusal is not a failed build")
        if case .fail(let message) = status.run {
            #expect(message.contains(FreeSpace.whatToDelete), "\(message)")
            #expect(!message.contains("Fix the image section"), "\(message)")
        } else {
            Issue.record("Expected a failed run, got \(status.run)")
        }
        #expect(AutoRebuild.triggerAtNextUse(status, autoRebuild: true) == nil)
        await h.remove()
    }

    /// R23-10. Golden retention reads the VMs once, then marks. A VM that took a version into
    /// use after the read keeps it: the mark checks the `vms` table in its own transaction.
    @Test func r23_10_theGoldenMarkKeepsAVersionAVMTookIntoUse() async throws {
        let h = try await BuildHarness()
        let first = try #require(
            reviewReport(try await h.builder.build(h.request(image: BuildHarness.image()))))
        let v1 = try #require(first.image)
        _ = try #require(
            reviewReport(
                try await h.builder.build(h.request(image: BuildHarness.image(verify: ["two"])))))
        let v1ID = v1.id
        let now = h.wall.now
        let vm = try await h.database.write { db -> VM in
            let vm = VM(
                id: try db.allocateVMID(), kind: .run, imageId: AnyImageID(rawValue: v1ID),
                guest: .linux, state: .running, createdAt: now)
            try vm.insert(db)
            return vm
        }
        let marked = try await h.database.write { db in
            try BuildDriver.markGoldenForDeletion(db, id: v1ID)
        }
        #expect(!marked, "a version a VM uses is not marked")
        #expect(try await h.versions().first { $0.id == v1ID }?.state == .superseded)

        try await h.database.write { db in try db.updateVM(id: vm.id, state: .stopped) }
        let markedLater = try await h.database.write { db in
            try BuildDriver.markGoldenForDeletion(db, id: v1ID)
        }
        #expect(markedLater, "once the VM stopped, the version can go")
        await h.remove()
    }

    /// R23-11, B18 and ADR 0007: a build VM paused for disk space is not failed by its step
    /// timeout; the step clock stops while the VM is paused.
    @Test func r23_11_aPausedBuildVMIsNotFailedByItsStepTimeout() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let request = h.request(image: try BuildHarness.image(steps: [("slow", "x")]))
        let task = Task { try await h.builder.build(request) }
        #expect(await eventually { h.host.last?.stepNames.contains("slow") == true })
        #expect(await eventually { h.clock.sleepers(atLeast: .seconds(30 * 60)) > 0 })
        let session = try #require(h.host.last)

        session.pause()
        h.clock.advance(by: .seconds(31 * 60 + 1))
        #expect(
            await eventually { h.clock.sleepers(atLeast: .seconds(30 * 60)) > 0 },
            "the wait goes on while the VM is paused")
        #expect(session.stopCalls == 0)
        h.clock.advance(by: .seconds(4 * 3600))
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.stopCalls == 0, "hours of pause do not fail the step")

        session.resume()
        #expect(await eventually { h.clock.sleepers(atLeast: .seconds(30 * 60)) > 0 })
        h.clock.advance(by: .seconds(31 * 60))
        let failed = try #require(reviewReport(try await task.value))
        #expect(failed.outcome == .failed, "after the resume the step timeout runs on")
        #expect(failed.failedStep == "slow")
        await h.remove()
    }

    /// R23-12. A Golden build clones its base at its turn. Base retention keeps the base a
    /// queued or running build was resolved with, until that build ends.
    @Test func r23_12_baseRetentionKeepsTheBaseAQueuedBuildClones() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let running = Task {
            try await h.builder.build(h.request(image: BuildHarness.image(steps: [("slow", "x")])))
        }
        #expect(await eventually { h.host.last?.stepNames.contains("slow") == true })
        let queued = Task {
            try await h.builder.build(
                h.request(image: BuildHarness.image(steps: [("quick", "x")])))
        }
        #expect(await eventually { await h.driver.queue.waitingCount == 1 })

        // A base rebuild makes a new base current; its retention runs.
        let newBase = try await BuildHarness.installBase(in: h.folder, database: h.database)
        let newID = newBase.id
        try await h.database.write { db in try db.activateImage(id: newID) }
        let resources = BaseImageResources(bundleContents: h.home.appendingPathComponent("none"))
        let bases = BaseImageBuilder(
            driver: h.driver, tool: FakeImageBuilder(), resources: resources, guest: h.guest)
        let line = ImageLine.base(
            baseDefinition: "ubuntu-24.04", agentId: "claude-code", guest: .linux)
        let oldFolder = try ImageStore(folder: h.folder).versionFolder(of: h.base)
        #expect(await bases.applyRetention(line).isEmpty)
        #expect(exists(oldFolder), "the base the two builds clone stays")

        running.cancel()
        queued.cancel()
        _ = try await running.value
        _ = try await queued.value
        #expect(await bases.applyRetention(line) == [h.base.id], "once they ended it goes")
        #expect(!exists(oldFolder))
        await h.remove()
    }

    /// R23-13. An image builder that a dead daemon left running is ended at the next start
    /// (the staging sweep), while a helper of this process and a reused pid are left alone.
    @Test func r23_13_theSweepEndsAnImageBuilderADeadDaemonLeft() async throws {
        let h = try await BaseHarness()
        let records = HelperOrphans.self
        let folder = BaseImageBuilder.helperRecordsFolder(in: h.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        func sleeper() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["30"]
            try process.run()
            return process
        }
        func write(_ record: HelperOrphans.Record) throws {
            try JSONEncoder().encode(record).write(
                to: folder.appendingPathComponent("\(record.pid).json"))
        }
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run()
        finished.waitUntilExit()
        let deadOwner = finished.processIdentifier
        let me = getpid()
        let myStart = try #require(records.start(of: me))

        let orphan = try sleeper()
        let ours = try sleeper()
        let reused = try sleeper()
        defer {
            for process in [orphan, ours, reused] where process.isRunning { process.terminate() }
        }
        for (process, owner, ownerStart, shift) in [
            (orphan, deadOwner, HelperOrphans.Start(seconds: 1, micros: 1), UInt64(0)),
            (ours, me, myStart, 0),
            (reused, deadOwner, HelperOrphans.Start(seconds: 1, micros: 1), 1),
        ] {
            let pid = process.processIdentifier
            var start = try #require(records.start(of: pid))
            start.seconds -= shift
            try write(
                HelperOrphans.Record(
                    pid: pid, start: start, executable: try #require(records.executable(of: pid)),
                    owner: owner, ownerStart: ownerStart))
        }

        let tool = HelperImageBuilder(
            executable: URL(fileURLWithPath: "/usr/bin/false"),
            sandboxProfile: URL(fileURLWithPath: "/nonexistent/imagebuilder.sb"),
            inputs: URL(fileURLWithPath: "/"), processRecords: folder)
        let builder = BaseImageBuilder(
            driver: h.driver, tool: tool, resources: h.resources, guest: h.guest)
        _ = await builder.sweepStaging()
        #expect(await eventually { !orphan.isRunning }, "the orphan is ended")
        #expect(ours.isRunning, "a helper of this process is left alone")
        #expect(reused.isRunning, "a pid whose start time differs is never signalled")
        #expect(h.notes.all.contains { $0.contains("\(orphan.processIdentifier)") })
        let left = h.children(folder)
        #expect(left == ["\(ours.processIdentifier).json"], "\(left)")
        await h.remove()
    }

    /// R23-13. Each image builder run keeps a record while it runs and removes it after.
    @Test func r23_13_anImageBuilderRunIsRecordedWhileItRuns() async throws {
        let scripts = try ScriptFolder()
        let helper = try scripts.script("avx-imagebuilder", "sleep 1\nexit 0")
        let folder = scripts.url.appendingPathComponent("records", isDirectory: true)
        let tool = scripts.tool(helper, processRecords: folder)
        let work = scripts.url.appendingPathComponent("work", isDirectory: true)
        let run = Task { try await tool.run(["fetch"], work: work, output: work, log: { _ in }) }
        let names: @Sendable () -> [String] = {
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        }
        #expect(await eventually { names().count == 1 })
        let file = folder.appendingPathComponent(try #require(names().first))
        let record = try JSONDecoder().decode(
            HelperOrphans.Record.self, from: try Data(contentsOf: file))
        #expect(record.owner == getpid())
        #expect(
            record.executable == HelperImageBuilder.real(helper.path),
            "the record names the helper, which sandbox-exec runs in its own process")
        _ = try await run.value
        #expect(names().isEmpty)
    }

    /// R23-14. A cancel that lands while the build is marked running ends it as cancelled, not
    /// as failed at step "start": the database refuses that write from the cancelled task.
    @Test func r23_14_aCancelWhileMarkingTheBuildRunningIsACancel() async throws {
        let h = try await BuildHarness()
        let calls = Mutex(0)
        // The second free-space reading is the one at the build's turn, just before the build
        // is marked running: the build's task is cancelled there.
        let free: @Sendable () throws(AviaryError) -> UInt64 = {
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            if call == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            return 50 * gib
        }
        let driver = BuildDriver(
            folder: h.folder, database: h.database, host: h.host, freeBytes: free,
            clock: h.clock, wallClock: h.wall.function, notes: { text in h.notes.add(text) })
        let builder = GoldenImageBuilder(driver: driver, guest: h.guest)
        let request = h.request(image: try BuildHarness.image())
        let report = try #require(
            reviewReport(try await Task { try await builder.build(request) }.value))
        #expect(report.outcome == .cancelled, "\(report.failedStep ?? "") \(report.message ?? "")")
        let row = try #require(try await h.build(report.buildId))
        #expect(row.state == .cancelled)
        #expect(h.children(h.folder.buildingImages).isEmpty)
        await h.remove()
    }

    /// R22-4. Step output and `stepResult` travel on two channels. The last lines of a failing
    /// step that reach the host after its `stepResult` still go into the build log.
    @Test func r22_4_theLastLinesOfAFailingStepReachTheLog() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(exitCodes: ["broken": 2], lateOutput: ["broken"]))
        let failed = try #require(
            reviewReport(
                try await h.builder.build(
                    h.request(image: try BuildHarness.image(steps: [("broken", "exit 2")])))))
        #expect(failed.outcome == .failed)
        #expect(failed.failedStep == "broken")
        let log = try h.logText(failed.logBlob)
        #expect(log.contains("the last line of broken"), "\(log)")
        await h.remove()
    }

    /// R23-7, VM side: the restart keeps the folder of a VM started with `advanced.keepVM` and
    /// sets its `deleteAfter` 24 hours on, as after any stop (spec 13.12).
    @Test func r23_7_theRestartKeepsTheFolderOfAKeptVM() async throws {
        let h = try await BuildHarness()
        let factory = ReviewDriverFactory(mode: .errorOnPoweroff)
        let manager = reviewManager(h, factory)
        var request = try runRequest(h)
        request.keepVM = true
        let vm = try await manager.start(request)
        let other = try await manager.start(try runRequest(h))
        // The daemon dies: a new manager over the same folder and database recovers.
        let restarted = reviewManager(h, ReviewDriverFactory(mode: .errorOnPoweroff))
        let recovered = try await restarted.recoverAfterRestart()
        #expect(Set(recovered) == [vm.id, other.id])
        #expect(exists(vm.folder), "the kept VM's folder stays")
        #expect(!exists(other.folder))
        let row = try #require(try await h.database.read { db in try db.vm(id: vm.id) })
        let stoppedAt = try #require(row.stoppedAt)
        #expect(row.deleteAfter == stoppedAt + VMManager.keepVMMicroseconds)
        await vm.channels.close()
        await other.channels.close()
        await h.remove()
    }

    // MARK: Coverage that holds today

    /// GI-9: while a build runs, no part of it is listed, booted or in the version folders.
    @Test func noPartOfARunningBuildIsListedBootedOrInTheVersionFolders() async throws {
        let h = try await BuildHarness()
        let first = try #require(
            reviewReport(try await h.builder.build(h.request(image: BuildHarness.image()))))
        let v1 = try #require(first.image)
        h.host.set(GuestScript(stalledSteps: ["slow"]))
        let image = try BuildHarness.image(steps: [("slow", "x")])
        let request = h.request(image: image)
        let task = Task { try await h.builder.build(request) }
        #expect(await eventually { h.host.last?.stepNames.contains("slow") == true })

        #expect(try await h.versions().map(\.id) == [v1.id])
        #expect(h.children(h.folder.projectImages) == [v1.id])
        let choice = try await ImageStore(folder: h.folder).bootChoice(
            database: h.database, projectId: "demo", agentId: "claude-code", image: image,
            guest: h.guest, maxAgeDays: 14, now: h.wall.now)
        #expect(choice == .boot(image: v1, warning: .building))

        task.cancel()
        _ = try await task.value
        #expect(try await h.versions().map(\.id) == [v1.id])
        #expect(h.children(h.folder.buildingImages).isEmpty)
        await h.remove()
    }

    /// Activation is one transaction: when its last part fails, the new row, the change of the
    /// current version and the end of the build all roll back, and the installed folder goes.
    @Test func anActivationThatFailsChangesNothing() async throws {
        let h = try await BuildHarness()
        let first = try #require(
            reviewReport(try await h.builder.build(h.request(image: BuildHarness.image()))))
        let v1 = try #require(first.image)
        h.host.set(GuestScript(helloDelay: .seconds(60)))
        let request = h.request(image: try BuildHarness.image(verify: ["two"]))
        let task = Task { try await h.builder.build(request) }
        #expect(await eventually { h.clock.sleepers(atLeast: .seconds(60)) > 0 })
        // The build's own row goes, so `endBuild` inside the activation throws.
        let running = try #require(
            try await h.database.read { db in try db.runningImageBuilds() }.first)
        let runningID = running.id
        try await h.database.write { db in
            try db.execute(sql: "DELETE FROM image_builds WHERE id = ?", arguments: [runningID])
        }
        h.clock.advance(by: .seconds(60))
        let failed = try #require(reviewReport(try await task.value))
        #expect(failed.outcome == .failed)
        #expect(failed.failedStep == "activate")
        let versions = try await h.versions()
        #expect(versions.map(\.id) == [v1.id])
        #expect(versions.first?.current == true)
        #expect(versions.first?.state == .ready)
        #expect(h.children(h.folder.projectImages) == [v1.id])
        #expect(h.children(h.folder.buildingImages).isEmpty)
        await h.remove()
    }

    /// A cancel while the build waits for the guest's hello stops at `hello` and leaves nothing.
    @Test func aCancelWhileWaitingForHelloStopsThereAndLeavesNothing() async throws {
        let h = try await BuildHarness()
        h.host.set(GuestScript(helloDelay: .seconds(3600)))
        let request = h.request(image: try BuildHarness.image())
        let task = Task { try await h.builder.build(request) }
        #expect(await eventually { h.clock.sleepers(atLeast: .seconds(3600)) > 0 })
        task.cancel()
        let cancelled = try #require(reviewReport(try await task.value))
        #expect(cancelled.outcome == .cancelled)
        #expect(cancelled.failedStep == "hello")
        #expect(try await h.versions().isEmpty)
        #expect(h.children(h.folder.buildingImages).isEmpty)
        #expect(h.children(h.folder.projectImages).isEmpty)
        #expect(h.host.last?.stopCalls == 1)
        await h.remove()
    }

    /// A version folder the build did not create is never deleted by the build's failure path.
    @Test func aVersionFolderTheBuildDidNotCreateIsLeftAlone() async throws {
        let h = try await BuildHarness()
        guard
            case .build(let job) = try await h.builder.resolve(
                h.request(image: try BuildHarness.image()))
        else {
            Issue.record("Expected a build job")
            await h.remove()
            return
        }
        let foreign = h.driver.store.versionFolder(job.imageId)
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        let marker = foreign.appendingPathComponent("not-ours")
        try Data("x".utf8).write(to: marker)

        let failed = try await h.driver.submit(job)
        #expect(failed.outcome == .failed)
        #expect(failed.failedStep == "seal")
        #expect(exists(marker), "the folder that was there stays")
        #expect(try await h.versions().isEmpty)
        #expect(h.children(h.folder.buildingImages).isEmpty)
        await h.remove()
    }

    /// A symbolic link in `images/.building/` named like a build never leads the sweep to delete
    /// what it points at.
    @Test func aLinkNamedLikeABuildNeverLeadsTheSweepOutside() async throws {
        let h = try await BuildHarness()
        let outside = h.home.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let marker = outside.appendingPathComponent("keep")
        try Data("x".utf8).write(to: marker)
        let link = h.folder.buildFolder(BuildID(generator: ULIDGenerator()))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        _ = try? await h.driver.sweepBuildFolders()
        #expect(exists(marker))
        await h.remove()
    }

    /// ADR 0007 thresholds at their edges.
    @Test func theFreeSpaceLimitsHoldAtTheirEdges() {
        #expect(throws: AviaryError.self) {
            try FreeSpace.checkBuild(freeBytes: 13 * gib - 1)
        }
        #expect(throws: Never.self) { try FreeSpace.checkBuild(freeBytes: 13 * gib) }
        #expect(throws: AviaryError.self) { try FreeSpace.checkRun(freeBytes: 5 * gib - 1) }
        #expect(FreeSpace.shouldPause(freeBytes: 2 * gib - 1))
        #expect(!FreeSpace.shouldPause(freeBytes: 2 * gib))
        do {
            try FreeSpace.checkBuild(freeBytes: 1)
        } catch {
            #expect(error.message.contains(FreeSpace.whatToDelete))
        }
    }
}
