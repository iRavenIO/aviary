import AviaryImages
import AviaryKit
import AviaryVM
import Foundation
import Virtualization

/// Plan task 31, `rosetta` (ruling Q11; spec 8.2 Rosetta row, which spec 17 gives no test id).
/// A VM booted from an image with `image.rosetta: true` has the `rosetta` device and runs the
/// x86-64 test program; a VM from the same image without the key has no device and the program
/// does not run; the build VMs had no file system device (MC-2, read strictly).
struct RosettaScenario: Scenario {
    let info = ScenarioInfo(
        name: "rosetta", task: 31, boots: true,
        summary: "image.rosetta gives run VMs the Rosetta share; x86-64 runs only there",
        steps: [
            CommonSteps.start,
            "Check that Rosetta is installed on this Mac (Aviary never installs it)",
            "Build the x86-64 test program from tests/fixtures/images/rosetta-hello with "
                + "GOOS=linux GOARCH=amd64 (no download)",
            "Build or reuse \(TestProjects.rosetta) (rosetta.yaml) and \(TestProjects.noRosetta) "
                + "(no-rosetta.yaml), both with the probe and the program",
            "Check every build VM had fileSystemDevices=0 (its boot record)",
            "Boot from the Rosetta image: fileSystemDevices=1, the probe sees the rosetta "
                + "device, Rosetta is registered and the program prints linux/amd64",
            "Boot from the other image: fileSystemDevices=0, no device, and the program fails",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "2, and 2 builds the first time")

    func run(_ h: Harness) async throws {
        try require(
            VZLinuxRosettaDirectoryShare.availability == .installed,
            "Rosetta is not installed on this Mac; install it with softwareupdate "
                + "--install-rosetta (Aviary does not install it).")
        let program = try h.buildX86Hello()
        let (withKey, withEffective) = try await h.probeImage(
            "rosetta", as: TestProjects.rosetta, payloads: [program])
        let (without, withoutEffective) = try await h.probeImage(
            "no-rosetta", as: TestProjects.noRosetta, payloads: [program])
        try require(withEffective.rosetta, "rosetta.yaml does not set image.rosetta.")
        try require(!withoutEffective.rosetta, "no-rosetta.yaml sets image.rosetta.")

        // Every boot record of a build VM in this run shows its file system devices. When
        // both images were reused, their builds ran in an earlier run and its result file
        // holds those records; the VM manager's inspection refuses a build VM with a share
        // either way (task 6).
        let buildBoots = h.log.allLines.filter {
            $0.contains("\"event\":\"boot\"") && $0.contains("\"role\":\"goldenBuild\"")
        }
        for line in buildBoots {
            try require(
                line.contains("fileSystemDevices=0"), "A build VM had a file system device: \(line)"
            )
        }
        h.log.event("build-vms", ["checked": .int(Int64(buildBoots.count))])

        let on = try await h.withRun(withKey, rosetta: true, label: "rosetta-on") { run in
            _ = try await h.waitForHello(run)
            let facts = try await run.console.waitForProbe()
            return (run.vm.configurationSummary, facts)
        }
        h.log.event(
            "rosetta-on",
            [
                "summary": .string(on.0),
                "facts": .list(on.1.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }),
            ])
        try require(
            on.0.contains("fileSystemDevices=1"), "The Rosetta VM has no file system device.")
        try require(
            on.1["rosetta-device"] == "yes", "The Rosetta VM's guest sees no rosetta device.")
        try require(on.1["rosetta-registered"] == "yes", "Rosetta is not registered in the guest.")
        try require(
            on.1["x86-64"] == "ok:aviary-it-x86-hello linux/amd64",
            "The x86-64 program did not run with Rosetta: \(on.1["x86-64"] ?? "no result").")

        let off = try await h.withRun(without, rosetta: false, label: "rosetta-off") { run in
            _ = try await h.waitForHello(run)
            let facts = try await run.console.waitForProbe()
            return (run.vm.configurationSummary, facts)
        }
        h.log.event(
            "rosetta-off",
            [
                "summary": .string(off.0),
                "facts": .list(off.1.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }),
            ])
        try require(
            off.0.contains("fileSystemDevices=0"),
            "The VM without the key has a file system device.")
        try require(
            off.1["rosetta-device"] == "no", "The VM without the key sees a rosetta device.")
        try require(
            off.1["x86-64"]?.hasPrefix("failed:") == true,
            "The x86-64 program ran without Rosetta: \(off.1["x86-64"] ?? "no result").")
    }
}
