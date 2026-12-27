import AviaryImages
import AviaryKit
import AviaryStorage
import Foundation

extension Harness {
    /// The status of a project's image for the effective image section `image`, as
    /// `aviary image status` computes it.
    func status(_ projectId: String, image: EffectiveImage) async throws -> ImageStatusReport {
        let base = try await currentBase()
        guard let digest = ImageStore.plainDigest(base.digest) else {
            throw ScenarioFailure("The base image \(base.id) has no digest.")
        }
        let key: String
        do {
            key = try ImageKey.compute(
                ImageKey.Inputs(
                    image: image, baseImageDigest: digest, guestBinarySHA256: guest.sha256))
        } catch {
            throw failure(error, while: "Computing the image key")
        }
        let line = Self.line(projectId)
        let (versions, builds, vms) = try await read("the image status") { db in
            (try db.images(in: line), try db.imageBuilds(in: line), try db.vmsLeftRunning())
        }
        let report = ImageStatusReport.evaluate(
            versions: versions, builds: builds, currentKey: key,
            maxAgeDays: ImageSettings.defaultMaxAgeDays, now: Date().epochMicroseconds, vms: vms)
        log.event(
            "status",
            [
                "project": .string(projectId), "status": .string(report.status.label),
                "inUse": .int(Int64(report.inUse)),
                "reasons": .list(report.outdatedReasons.map(\.rawValue).sorted()),
            ])
        return report
    }

    /// A project id unique to this run, for scenarios that need a fresh image line.
    func freshProject(_ name: String) -> String {
        "it-\(name)-" + String(format: "%06x", UInt32.random(in: 0...0xFF_FFFF))
    }
}

/// `golden`: a Golden Image is built, reused for the same configuration, and out of date after a
/// change of an image key but not of a run key. The build VM gets no share, and a scan of the
/// finished disk from a boot finds nothing of the project.
struct GoldenScenario: Scenario {
    let info = ScenarioInfo(
        name: "golden", task: 31, boots: true,
        summary: "A Golden Image: build, reuse, status after a change, a clean disk",
        steps: [
            CommonSteps.start,
            "Build gi1.yaml (apt package, a runtime by script, a tool checked "
                + "by SHA-256, image.verify for each) with the probe; the build passes its "
                + "verify steps; the manifest names the base, the configuration hash, the guest "
                + "and the apt package",
            "The same configuration again is not built: the same version stays current, "
                + "no build row is added, the digest is unchanged",
            "no-image.yaml uses the base image and builds nothing",
            "Status: an image key changed (one more verify entry) makes the image "
                + "Outdated",
            "Status: run.vm.cpus changed keeps the same key and the image Ready",
            "Every build VM had no file system device (boot record); a run VM booted "
                + "from the image finds no path under the project path, no /var/lib/aviary, "
                + "no shell history",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads:
            "In the build VM: the apt package tree and the package lists, the Lua source "
            + "tarball and the shfmt binary named in gi1.yaml (a few MB)",
        vmBoots: "1 build, 1 run")

    func run(_ h: Harness) async throws {
        // The build.
        let project = try h.load(try h.stage("gi1", as: TestProjects.gi1))
        let probe = try ProbeKit.steps(
            probeFolder: h.repo.fixtures.appendingPathComponent("probe", isDirectory: true),
            projectPath: project.staged.folder.path, payloads: [])
        let request = try h.request(project, extraSteps: probe)
        guard let effective = request.image else {
            throw ScenarioFailure("gi1.yaml has no image section.")
        }
        let first = try h.builtImage(await h.buildGolden(request, label: "gi1"), "gi1")
        let manifest = try h.manifest(of: first)
        let base = try await h.currentBase()
        h.log.event(
            "gi1",
            [
                "image": .string(first.id), "version": .int(Int64(first.version)),
                "digest": .string(first.digest ?? ""), "base": .string(manifest.base?.id ?? ""),
                "packages": .int(Int64(manifest.packages.installed.count)),
            ])
        try require(manifest.base?.id == base.id, "The manifest does not name the base \(base.id).")
        try require(manifest.configHash == project.configHash, "The manifest's configHash differs.")
        try require(
            manifest.guestVersion == h.guest.version, "The manifest's guest version differs.")
        try require(
            manifest.packages.installed.contains { $0.name == "tree" },
            "The manifest does not list the apt package tree.")
        try require(ImageStore.plainDigest(first.digest) != nil, "The new version has no digest.")

        // The same configuration again.
        let buildsBefore = try await h.builds(TestProjects.gi1).count
        let again = try await h.buildGolden(request, label: "gi1-again")
        guard case .reused(let reused) = again else {
            throw ScenarioFailure("The same configuration was built again: \(again).")
        }
        let buildsAfter = try await h.builds(TestProjects.gi1).count
        try require(reused.id == first.id, "Another version became current: \(reused.id).")
        try require(reused.digest == first.digest, "The current version's digest changed.")
        try require(buildsAfter == buildsBefore, "A build row was added for the unchanged image.")

        // A project without an image section.
        let plain = try h.load(try h.stage("no-image", as: TestProjects.noImage))
        try require(plain.image == nil, "no-image.yaml was read with an image section.")
        let none = try await h.buildGolden(try h.request(plain), label: "no-image")
        guard case .usesBase(let used) = none, used.id == base.id else {
            throw ScenarioFailure("A project with no image section did not use the base: \(none).")
        }
        try require(
            try await h.builds(TestProjects.noImage).isEmpty,
            "A build was recorded for the project with no image section.")

        // The status after a change.
        let current = try await h.status(TestProjects.gi1, image: effective)
        try require(current.status == .ready, "gi1 is \(current.status.label), not Ready.")
        var changed = effective
        changed.verify.append("true")
        let outdated = try await h.status(TestProjects.gi1, image: changed)
        try require(
            outdated.status == .outdated && outdated.outdatedReasons.contains(.keyChanged),
            "An image key change left the image \(outdated.status.label).")
        let runChange = try h.load(
            try h.stage("gi1", as: TestProjects.gi1, values: ["RUN_CPUS": "3"]))
        guard var runImage = runChange.image else {
            throw ScenarioFailure("gi1.yaml lost its image section.")
        }
        runImage.steps.append(contentsOf: probe)
        try require(
            runChange.configHash != project.configHash,
            "run.vm.cpus did not change the configuration.")
        let stillReady = try await h.status(TestProjects.gi1, image: runImage)
        try require(
            stillReady.status == .ready,
            "A run key change made the image \(stillReady.status.label) (GI-6).")
        _ = try h.stage("gi1", as: TestProjects.gi1)

        // A boot of the sealed image scans its disk.
        let facts = try await h.withRun(first, label: "gi3-scan") { run in
            _ = try await h.waitForHello(run)
            return try await run.console.waitForProbe()
        }
        try require(facts["gi3"] == "ok", "GI-3 scan: \(facts["gi3"] ?? "no result").")
    }
}
