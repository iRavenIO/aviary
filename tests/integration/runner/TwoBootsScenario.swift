import AviaryImages
import AviaryKit
import AviaryVM
import Foundation

/// Plan task 31, `two-boots`: GI-11 in its cold form. Two cold boots from the same version get
/// different machine identifiers, `/etc/machine-id` and `boot_id`, from the same disk digest.
/// The kernel address layout is not checked (plan section 10).
struct TwoBootsScenario: Scenario {
    let info = ScenarioInfo(
        name: "two-boots", task: 31, boots: true,
        summary: "GI-11 cold form: two cold boots differ in identity, not in disk",
        steps: [
            CommonSteps.start,
            "Reuse or build the probe image",
            "Twice: hash the sealed disk, boot a run VM, read machine-id and boot_id from the "
                + "probe, stop it",
            "Check: the machine identifiers, machine-ids and boot_ids differ; both hashes equal "
                + "the image's digest",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "2")

    struct Boot: Sendable {
        let machineIdentifier: Data
        let machineID: String
        let bootID: String
        let digest: String
    }

    func run(_ h: Harness) async throws {
        let image = try await h.probeImage()
        let recorded = ImageStore.plainDigest(image.digest)
        var boots: [Boot] = []
        for number in 1...2 {
            let digest = try h.digest(of: image)
            let boot = try await h.withRun(image, label: "two-boots-\(number)") { run in
                _ = try await h.waitForHello(run)
                let facts = try await run.console.waitForProbe()
                return Boot(
                    machineIdentifier: run.vm.machineIdentifier,
                    machineID: facts["machine-id"] ?? "", bootID: facts["boot-id"] ?? "",
                    digest: digest)
            }
            h.log.event(
                "identity",
                [
                    "boot": .int(Int64(number)), "machineId": .string(boot.machineID),
                    "bootId": .string(boot.bootID), "digest": .string(boot.digest),
                ])
            boots.append(boot)
        }
        let (first, second) = (boots[0], boots[1])
        try require(
            first.machineIdentifier != second.machineIdentifier,
            "Both boots had the same machine identifier.")
        try require(
            !first.machineID.isEmpty && first.machineID != "none"
                && first.machineID != second.machineID,
            "The machine-ids do not differ: \(first.machineID), \(second.machineID).")
        try require(
            !first.bootID.isEmpty && first.bootID != "none" && first.bootID != second.bootID,
            "The boot_ids do not differ: \(first.bootID), \(second.bootID).")
        try require(
            first.digest == second.digest && first.digest == recorded,
            "The disk digest at start changed: \(first.digest), \(second.digest), recorded "
                + "\(recorded ?? "none").")
    }
}

extension Harness {
    /// The SHA-256 of the sealed disk of `image`, computed now.
    func digest(of image: Image) throws -> String {
        do {
            let started = ContinuousClock.now
            let digest = try DiskOps.sha256Hex(of: try store.disk(of: image))
            log.event(
                "digest",
                [
                    "image": .string(image.id), "digest": .string(digest),
                    "seconds": .seconds(ContinuousClock.now - started),
                ])
            return digest
        } catch {
            throw failure(error, while: "Hashing the disk of \(image.id)")
        }
    }
}
