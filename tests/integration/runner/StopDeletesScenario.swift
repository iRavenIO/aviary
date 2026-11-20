import AviaryImages
import AviaryKit
import AviaryVM
import Foundation

/// Plan task 31, `stop-deletes`: spec 16.2 "stopping deletes the clone", and the 24 hours of
/// `advanced.keepVM` (spec 13.12).
struct StopDeletesScenario: Scenario {
    let info = ScenarioInfo(
        name: "stop-deletes", task: 31, boots: true,
        summary: "Stopping a VM deletes its clone; keepVM keeps it 24 hours",
        steps: [
            CommonSteps.start,
            "Reuse or build the probe image",
            "Boot a run VM, wait for hello, stop it: vms/<vm-id>/ is gone and the row says "
                + "stopped",
            "Boot one with keepVM: after the stop its folder is kept and deleteAfter is 24 h "
                + "after the stop; then the runner deletes the kept folder itself",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "2")

    func run(_ h: Harness) async throws {
        let image = try await h.probeImage()
        let folder = try await h.withRun(image, label: "stop-deletes") { run in
            _ = try await h.waitForHello(run)
            return run.vm.folder
        }
        try require(
            !FileManager.default.fileExists(atPath: folder.path),
            "The clone folder \(folder.path) is still there after the stop.")

        let kept = try await h.withRun(image, label: "stop-keeps", keepVM: true) { run in
            _ = try await h.waitForHello(run)
            return run
        }
        defer { try? DiskOps.deleteFolder(at: kept.vm.folder) }
        let id = kept.vm.id
        let row = try await h.read("the kept VM") { try $0.vm(id: id) }
        try require(
            FileManager.default.fileExists(atPath: kept.vm.folder.path),
            "keepVM did not keep \(kept.vm.folder.path).")
        guard let row, let stoppedAt = row.stoppedAt, let deleteAfter = row.deleteAfter else {
            throw ScenarioFailure("The row of \(id.rawValue) has no stop time or deleteAfter.")
        }
        h.log.event(
            "kept",
            [
                "vm": .string(id.rawValue), "deleteAfter": .int(deleteAfter),
                "stoppedAt": .int(stoppedAt),
            ])
        try require(
            deleteAfter - stoppedAt == VMManager.keepVMMicroseconds,
            "deleteAfter is not 24 hours after the stop of \(id.rawValue).")
        do {
            try DiskOps.deleteFolder(at: kept.vm.folder)
        } catch {
            throw failure(error, while: "Deleting the kept folder")
        }
    }
}
