import AviaryImages
import AviaryKit
import AviaryVM
import Foundation

/// Plan task 29: download the Ubuntu image through `avx-imagebuilder` (fetch, signature,
/// checksum, convert) and boot a clone of the stock image with the smoke seed, up to three
/// times, until one boot passes every check.
struct SmokeScenario: Scenario {
    static let attempts = 3
    /// Spec is silent on the smoke disk's size: 16 GiB, sparse, is enough for a boot.
    static let diskBytes = UInt64(16) << 30
    /// The runner's own limit for a first boot with cloud-init. No product timeout (B18).
    static let helloLimit: Duration = .seconds(900)

    let info = ScenarioInfo(
        name: "smoke", task: 29, boots: true,
        summary: "Download and convert the Ubuntu image, boot the stock image with the smoke seed",
        steps: [
            CommonSteps.start,
            "avx-imagebuilder fetch into downloads/\(BaseImageBuilder.osImageName)/ "
                + "(signature and checksum checked; a verified download is reused)",
            "avx-imagebuilder convert to a sparse RAW of 16 GiB in work/",
            "Write the smoke seed (tests/fixtures/images/smoke-user-data, aviary-guest-health, "
                + "the unit) as an ISO labelled cidata with hdiutil",
            "Up to 3 times: clone and boot the stock RAW with the seed read-only and a network "
                + "device with no peer (R7)",
            "Check: hello arrives (host connects to the guest, A1 direction), a heartbeat is "
                + "less than 6 s old 10 s later, console lines arrive on hvc0",
            "Stop: the VM folder is gone; the clone in images/.building/ is deleted",
            CommonSteps.guards, CommonSteps.health,
            "Delete the RAW and the seed; keep the verified download for build-base",
            CommonSteps.end,
        ],
        downloads:
            "Ubuntu 24.04 arm64 cloud image, SHA256SUMS and SHA256SUMS.gpg from "
            + "cloud-images.ubuntu.com (about 600 MB, approval point B1)",
        vmBoots: "1 to 3")

    func run(_ h: Harness) async throws {
        try h.guardian.check(.build, what: "smoke download and convert")
        let tool = HelperImageBuilder(executable: h.repo.imageBuilder)
        do {
            try tool.checkCanStart()
        } catch {
            throw failure(error, while: "Starting avx-imagebuilder")
        }
        let log = h.log
        let helperLog: ImageBuilderLog = { line in
            log.event("imagebuilder", ["text": .string(line.text)])
        }
        let downloads = h.folder.downloads.appendingPathComponent(
            BaseImageBuilder.osImageName, isDirectory: true)
        let work = h.roots.work.appendingPathComponent("smoke-\(h.stamp)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let raw = work.appendingPathComponent("stock.raw")
        let imageId = BaseImageID(generator: h.ids)
        do {
            for url in [downloads, work] {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
            let started = ContinuousClock.now
            let download = try await tool.fetch(into: downloads, log: helperLog)
            h.log.event(
                "download",
                [
                    "release": .string(download.release), "image": .string(download.image),
                    "sha256": .string(download.sha256), "bytes": .int(download.bytes),
                    "cached": .bool(download.cached),
                    "seconds": .seconds(ContinuousClock.now - started),
                ])
            let converting = ContinuousClock.now
            try await tool.convert(
                ConvertRequest(
                    source: URL(fileURLWithPath: download.imagePath), output: raw,
                    sizeBytes: Self.diskBytes), log: helperLog)
            h.log.event(
                "convert",
                [
                    "seconds": .seconds(ContinuousClock.now - converting),
                    "allocatedBytes": .int(Int64(DiskReport.allocatedBytes(raw))),
                ])
        } catch {
            throw failure(error, while: "Preparing the stock image")
        }
        let seed = try makeSeed(h, in: work, imageId: imageId)

        var last: (any Error)?
        for attempt in 1...Self.attempts {
            do {
                try await boot(h, raw: raw, seed: seed, imageId: imageId, attempt: attempt)
                h.log.event("attempt", ["number": .int(Int64(attempt)), "passed": true])
                return
            } catch {
                last = error
                h.log.event(
                    "attempt",
                    [
                        "number": .int(Int64(attempt)), "passed": false,
                        "error": .string(String(describing: error)),
                    ])
                await h.stopEverything()
            }
        }
        throw last ?? ScenarioFailure("No smoke boot passed.")
    }

    /// The smoke seed: an ISO 9660 volume labelled `cidata` with `user-data`, `meta-data`, the
    /// guest and its unit. Spec is silent: the smoke seed is made with the Mac's `hdiutil`, as
    /// spike 1 did, so the smoke boot does not depend on the base seed's pinned values.
    func makeSeed(_ h: Harness, in work: URL, imageId: BaseImageID) throws -> URL {
        let folder = work.appendingPathComponent("seed", isDirectory: true)
        let iso = work.appendingPathComponent("seed.iso")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let template = try String(
                contentsOf: h.repo.fixtures.appendingPathComponent("smoke-user-data"),
                encoding: .utf8)
            let userData = template.replacingOccurrences(
                of: "__AVIARY_IMAGE_ID__", with: imageId.rawValue)
            try Data(userData.utf8).write(to: folder.appendingPathComponent("user-data"))
            let metaData = "instance-id: \(imageId.rawValue)\nlocal-hostname: aviary-smoke\n"
            try Data(metaData.utf8).write(to: folder.appendingPathComponent("meta-data"))
            try FileManager.default.copyItem(
                at: h.repo.healthGuest, to: folder.appendingPathComponent("aviary-guest"))
            try FileManager.default.copyItem(
                at: h.repo.guestUnit, to: folder.appendingPathComponent("aviary-guest.service"))
        } catch {
            throw failure(error, while: "Writing the smoke seed")
        }
        let result = try runCommand(
            "/usr/bin/hdiutil",
            [
                "makehybrid", "-iso", "-joliet", "-default-volume-name", "cidata", "-o", iso.path,
                folder.path,
            ])
        try require(result.status == 0, "hdiutil could not write the seed: \(result.output)")
        return iso
    }

    func boot(_ h: Harness, raw: URL, seed: URL, imageId: BaseImageID, attempt: Int) async throws {
        let label = "smoke-\(attempt)"
        try h.guardian.check(.boot, what: label)
        let buildId = BuildID(generator: h.ids)
        let buildFolder = h.folder.buildFolder(buildId)
        defer {
            try? DiskOps.deleteFolder(at: buildFolder)
        }
        let watch = h.hooks.watch(label)
        defer { watch.close() }
        let profile = Harness.runProfile
        // The stock image takes a seed, so the VM has the base build role: the only role with a
        // read-only seed disk (B13).
        let request = VMStartRequest(
            role: .baseBuild, imageId: .base(imageId), sourceDisk: raw, buildId: buildId,
            seedDisk: seed, cpuCount: profile.cpus, memorySize: profile.memoryBytes)
        let requestedAt = ContinuousClock.now
        let vm: StartedVM
        do {
            vm = try await h.manager.start(request, sinks: VMSinks(console: { watch.take($0) }))
        } catch {
            throw failure(error, while: "Starting \(label)")
        }
        h.hooks.recordBoot(vm, label: label, rosettaShare: false)
        let channels = vm.channels
        let hello: GuestHello
        do {
            hello = try await withLimit(Self.helloLimit, "The hello of \(label)") {
                try await channels.waitForHello()
            }
        } catch {
            _ = try? await h.manager.stop(vm.id)
            throw failure(error, while: "Waiting for the hello of \(label)")
        }
        h.log.event(
            "hello",
            [
                "vm": .string(vm.id.rawValue),
                "seconds": .seconds(ContinuousClock.now - requestedAt),
                "guestVersion": .string(hello.guestVersion), "imageId": .string(hello.imageId),
            ])
        try await Task.sleep(for: .seconds(10))
        let age = await channels.heartbeatAge()
        h.log.event("heartbeat", ["ageSeconds": age.map { .seconds($0) } ?? "none"])
        let stopReason = try? await h.manager.stop(vm.id)
        h.log.event(
            "stop", ["reason": .string(stopReason.map { String(describing: $0) } ?? "failed")])
        try require(age.map { $0 < .seconds(6) } ?? false, "No recent heartbeat from \(label).")
        try require(watch.count > 0, "No console line arrived from \(label).")
        try require(
            !FileManager.default.fileExists(atPath: vm.folder.path),
            "Stopping \(label) left \(vm.folder.path).")
        try? DiskOps.deleteFolder(at: buildFolder)
        try require(
            !FileManager.default.fileExists(atPath: buildFolder.path),
            "The clone of \(label) in \(buildFolder.path) was not deleted.")
        let health = h.findings.all.filter { $0.hasPrefix(label + ":") }
        try require(
            health.isEmpty, "The console of \(label) shows: \(health.joined(separator: "; "))")
    }
}
