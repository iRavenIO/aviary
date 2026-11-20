import AviaryImages
import AviaryKit
import AviaryVM
import Darwin
import Foundation

/// Plan task 31, `seal-digest`: GI-7. Writes to a sealed image's files fail, and its digest is
/// unchanged after 10 runs.
struct SealDigestScenario: Scenario {
    static let boots = 10

    let info = ScenarioInfo(
        name: "seal-digest", task: 31, boots: true,
        summary: "GI-7: sealed files refuse writes; the digest holds after 10 boots",
        steps: [
            CommonSteps.start,
            "Reuse or build the probe image; hash its sealed disk",
            "Try to write the sealed disk, to create a file in its folder and to change its "
                + "mode: each must fail",
            "10 times: boot a run VM from a fresh clone, wait for hello, stop it",
            "Hash the sealed disk again: it equals the first hash and the recorded digest",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "10")

    func run(_ h: Harness) async throws {
        let image = try await h.probeImage()
        let before = try h.digest(of: image)
        try require(
            before == ImageStore.plainDigest(image.digest),
            "The sealed disk's hash \(before) differs from the recorded digest.")
        try Self.checkWritesFail(h, image: image)
        for number in 1...Self.boots {
            try await h.withRun(image, label: "seal-digest-\(number)") { run in
                _ = try await h.waitForHello(run)
            }
        }
        let after = try h.digest(of: image)
        try require(after == before, "The digest changed after \(Self.boots) boots: \(after).")
        try Self.checkWritesFail(h, image: image)
    }

    static func checkWritesFail(_ h: Harness, image: Image) throws {
        let disk: URL
        let folder: URL
        do {
            disk = try h.store.disk(of: image)
            folder = try h.store.versionFolder(of: image)
        } catch {
            throw failure(error, while: "Finding the sealed files of \(image.id)")
        }
        var results: [String] = []
        let write = open(disk.path, O_WRONLY | O_NOFOLLOW)
        if write >= 0 { close(write) }
        results.append(
            "open for writing: \(write >= 0 ? "allowed" : String(cString: strerror(errno)))")
        let created = open(
            folder.appendingPathComponent("aviary-it-write-test").path,
            O_WRONLY | O_CREAT | O_EXCL, 0o600)
        if created >= 0 {
            close(created)
            unlink(folder.appendingPathComponent("aviary-it-write-test").path)
        }
        results.append(
            "create in folder: \(created >= 0 ? "allowed" : String(cString: strerror(errno)))")
        let changed = chmod(disk.path, 0o644)
        results.append("chmod: \(changed == 0 ? "allowed" : String(cString: strerror(errno)))")
        h.log.event("sealed-writes", ["image": .string(image.id), "results": .list(results)])
        try require(write < 0, "The sealed disk \(disk.path) opened for writing.")
        try require(created < 0, "A file could be created in the sealed folder \(folder.path).")
        try require(changed != 0, "The mode of the sealed disk could be changed.")
    }
}
