import AviaryKit
import Foundation
import Testing

@testable import AviaryVM

/// A kept run disk survives a restart and is taken over exactly once.
struct KeptDiskTests {
    private let oldRun = RunID(generator: ULIDGenerator())
    private let newRun = RunID(generator: ULIDGenerator())
    private let image = AnyImageID.golden(ImageID(generator: ULIDGenerator()))

    private func request(
        _ h: Harness, run: RunID, take: KeptDisk? = nil, image: AnyImageID? = nil,
        role: LinuxVMRole = .run
    ) -> VMStartRequest {
        VMStartRequest(
            role: role, imageId: image ?? self.image, sourceDisk: h.sourceDisk, cpuCount: 2,
            memorySize: 2 << 30, runId: run, takeOver: take)
    }

    /// A VM of `oldRun` that a dead daemon left, with `marker` written into its disk.
    private func leftBehind(
        _ h: Harness, keeping: Bool = true, state: VMState = .stopped, kind: VMKind = .run,
        protocolNote: String? = "\(GuestProtocol.current)"
    ) async throws -> VMID {
        let run = oldRun
        let image = image
        let now = h.wall.function()
        let row = try await h.records.insertVM { id in
            VM(
                id: id, kind: kind, imageId: image, guest: .linux, state: state, runId: run,
                createdAt: now)
        }
        let folder = try h.folder.vmFolder(row.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try (Data("conversation".utf8) + Data(count: 4096 - 12))
            .write(to: folder.appendingPathComponent("disk.raw"))
        if let protocolNote {
            try Data(protocolNote.utf8).write(
                to: folder.appendingPathComponent(VMManager.guestProtocolFileName))
        }
        if keeping { _ = h.records.keptRuns.withLock { $0.insert(run) } }
        return row.id
    }

    /// The disks of `vms/` that hold the old run's data.
    private func disks(_ h: Harness) -> [String] {
        let root = h.folder.root.path
        let paths = (try? FileManager.default.subpathsOfDirectory(atPath: root)) ?? []
        return paths.filter {
            $0.hasSuffix("disk.raw")
                && FileManager.default.contents(atPath: "\(root)/\($0)")?.starts(
                    with: Data("conversation".utf8)) == true
        }
    }

    private func path(_ h: Harness, _ id: VMID) throws -> String {
        try h.folder.vmFolder(id).appendingPathComponent("disk.raw").path
    }

    private func refusal(_ h: Harness, _ request: VMStartRequest) async -> String {
        do {
            _ = try await h.manager.start(request)
            return "started"
        } catch {
            return error.message
        }
    }

    @Test func recoveryKeepsOnlyTheNamedRunsDisks() async throws {
        let h = try Harness()
        let kept = try await leftBehind(h, state: .running)
        #expect(await h.manager.hasStoppedDisk(kept))
        #expect(await !h.manager.hasStoppedDisk(VMID(rawValue: "vm-999999")))
        let other = try await h.manager.start(request(h, run: newRun))
        // The first manager writes into the folder until its VM runs. A daemon that recovers never
        // meets such a write, since the other one is gone.
        let isRunning = await eventually {
            h.log.events.contains {
                if case .state(other.id, .running) = $0 { true } else { false }
            }
        }
        #expect(isRunning)
        let second = VMManager(
            folder: h.folder, records: h.records, driverFactory: h.factory,
            config: LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in }),
            budget: h.budget, freeBytes: h.free.function, clock: h.clock,
            wallClock: h.wall.function, events: h.log.handler)
        _ = try await second.recoverAfterRestart(keeping: [oldRun])
        #expect(FileManager.default.fileExists(atPath: try path(h, kept)))
        let left = (try? FileManager.default.subpathsOfDirectory(atPath: other.folder.path)) ?? []
        #expect(
            !FileManager.default.fileExists(atPath: other.folder.path),
            "left: \(left) events: \(h.log.events)")
        let row = try #require(try await h.row(kept))
        #expect(row.deleteAfter == h.wall.function() + VMManager.keepVMMicroseconds)
        _ = try await h.manager.stop(other.id)
        await h.remove()
    }

    @Test func withoutTheSetRecoveryDeletesAsBefore() async throws {
        let h = try Harness()
        let left = try await leftBehind(h, state: .running)
        _ = try await h.manager.recoverAfterRestart()
        #expect(!FileManager.default.fileExists(atPath: try h.folder.vmFolder(left).path))
        await h.remove()
    }

    @Test func theDiskIsMovedOnceAndTheSecondTakerIsRefused() async throws {
        let h = try Harness()
        let source = try await leftBehind(h)
        let take = KeptDisk(vm: source, run: oldRun)
        let vm = try await h.manager.start(request(h, run: newRun, take: take))
        #expect(disks(h) == [String(vm.disk.path.dropFirst(h.folder.root.path.count + 1))])
        #expect(!FileManager.default.fileExists(atPath: try h.folder.vmFolder(source).path))
        #expect(await refusal(h, request(h, run: newRun, take: take)).contains("no disk file"))
        #expect(disks(h).count == 1)
        _ = try await h.manager.stop(vm.id)
        await h.remove()
    }

    @Test func everyRefusalHasItsOwnMessageAndLeavesTheDisk() async throws {
        let h = try Harness()
        let take = { [oldRun] (vm: VMID) in KeptDisk(vm: vm, run: oldRun) }
        func expect(_ text: String, _ request: VMStartRequest, disks count: Int = 1) async {
            let message = await refusal(h, request)
            #expect(message.contains(text), "\(message)")
        }
        let running = try await leftBehind(h, state: .running)
        await expect("not stopped", request(h, run: newRun, take: take(running)))
        let good = try await leftBehind(h)
        await expect(
            "another run",
            request(h, run: newRun, take: KeptDisk(vm: good, run: newRun)))
        await expect(
            "image is another",
            request(
                h, run: newRun, take: take(good),
                image: .golden(ImageID(generator: ULIDGenerator()))))
        await expect(
            "Only the VM of a run",
            request(h, run: newRun, take: take(good), role: .imageSession))
        h.records.keptRuns.withLock { $0 = [] }
        await expect("not marked", request(h, run: newRun, take: take(good)))
        _ = h.records.keptRuns.withLock { $0.insert(oldRun) }
        for note in [nil, "\(GuestProtocol.oldestAccepted - 1)", "\(GuestProtocol.current + 1)"] {
            let vm = try await leftBehind(h, protocolNote: note)
            await expect("guest protocol", request(h, run: newRun, take: take(vm)))
            #expect(FileManager.default.fileExists(atPath: try path(h, vm)))
        }
        #expect(FileManager.default.fileExists(atPath: try path(h, good)))
        #expect(FileManager.default.fileExists(atPath: try path(h, running)))
        await h.remove()
    }

    /// A guest before protocol 18 does not clean a disk that
    /// boots again, so its disk is not taken over. Refused before the disk is moved.
    @Test func onlyADiskOfProtocol18OrNewerIsTaken() async throws {
        let h = try Harness()
        let old = try await leftBehind(h, protocolNote: "17")
        let why = await refusal(
            h, request(h, run: newRun, take: KeptDisk(vm: old, run: oldRun)))
        #expect(why.contains("too old"))
        #expect(disks(h) == ["vms/\(old.rawValue)/disk.raw"])
        let new = try await leftBehind(h, protocolNote: "18")
        let vm = try await h.manager.start(
            request(h, run: newRun, take: KeptDisk(vm: new, run: oldRun)))
        #expect(!FileManager.default.fileExists(atPath: try h.folder.vmFolder(new).path))
        #expect(FileManager.default.fileExists(atPath: vm.disk.path))
        _ = try await h.manager.stop(vm.id)
        await h.remove()
    }

    @Test func linksAndOtherThingsAreNotTaken() async throws {
        let h = try Harness()
        let outside = h.home.appendingPathComponent("outside.raw")
        try Data("secret".utf8).write(to: outside)
        func taken(_ source: VMID) async -> String {
            await refusal(h, request(h, run: newRun, take: KeptDisk(vm: source, run: oldRun)))
        }
        let files = FileManager.default
        for make in [
            { (disk: String) in
                try files.createSymbolicLink(atPath: disk, withDestinationPath: outside.path)
            },
            { disk in try files.linkItem(atPath: outside.path, toPath: disk) },
            { disk in try files.createDirectory(atPath: disk, withIntermediateDirectories: false) },
        ] {
            let source = try await leftBehind(h)
            try files.removeItem(atPath: try path(h, source))
            try make(try path(h, source))
            #expect(await taken(source).contains("link or not a plain file"))
        }
        // The VM's folder is a link to a folder elsewhere.
        let source = try await leftBehind(h)
        let folder = try h.folder.vmFolder(source)
        let elsewhere = h.home.appendingPathComponent("elsewhere")
        try files.moveItem(at: folder, to: elsewhere)
        try files.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        #expect(await taken(source).contains("not a plain folder"))
        #expect(files.fileExists(atPath: elsewhere.appendingPathComponent("disk.raw").path))
        #expect(files.contents(atPath: outside.path) == Data("secret".utf8))
        await h.remove()
    }

    @Test func aMoveOutOfTheDataFolderIsRefused() async throws {
        let h = try Harness()
        let outside = h.home.appendingPathComponent("outside.raw")
        try Data("x".utf8).write(to: outside)
        let inside = h.folder.root.appendingPathComponent("disk.raw")
        #expect(throws: AviaryError.self) {
            try DiskOps.moveDisk(from: outside, to: inside, inside: h.folder.root)
        }
        #expect(FileManager.default.fileExists(atPath: outside.path))
        await h.remove()
    }

    @Test(arguments: VMManager.TakeOverStep.allCases)
    func aCrashAtAnyStepLeavesExactlyOneDisk(_ step: VMManager.TakeOverStep) async throws {
        let h = try Harness()
        let source = try await leftBehind(h)
        let (reached, signal) = AsyncStream<Void>.makeStream()
        let (never, hold) = AsyncStream<Void>.makeStream()
        await h.manager.onTakeOverStep { at in
            guard at == step else { return }
            signal.yield()
            for await _ in never {}
        }
        let start = request(h, run: newRun, take: KeptDisk(vm: source, run: oldRun))
        let crashed = Task { [manager = h.manager] in
            // A start that never gets to the step must end the wait below, not hang it.
            defer { signal.finish() }
            _ = try await manager.start(start)
        }
        var stopped = false
        for await _ in reached {
            stopped = true
            break
        }
        #expect(stopped, "the start never got to \(step)")
        // The next daemon.
        let next = VMManager(
            folder: h.folder, records: h.records, driverFactory: h.factory,
            config: LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in }),
            budget: h.budget, freeBytes: h.free.function, clock: h.clock,
            wallClock: h.wall.function, events: h.log.handler)
        _ = try await next.recoverAfterRestart(keeping: [oldRun, newRun])
        #expect(disks(h).count == 1, "\(disks(h))")
        hold.finish()
        _ = try? await crashed.value
        await h.remove()
    }

    @Test func aFailedStartPutsTheDiskBack() async throws {
        let h = try Harness()
        let source = try await leftBehind(h)
        h.factory.set(failStart: true)
        let message = await refusal(
            h, request(h, run: newRun, take: KeptDisk(vm: source, run: oldRun)))
        #expect(message != "started")
        #expect(disks(h).count == 1)
        #expect(FileManager.default.fileExists(atPath: try path(h, source)))
        await h.remove()
    }
}
