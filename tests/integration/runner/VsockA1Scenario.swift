import AviaryImages
import AviaryKit
import Foundation

/// Plan task 31, `vsock-a1`: the A1 security test. The host connects in and gets `hello`; an
/// unprivileged guest process can neither open nor serve a channel.
///
/// The contract with plan task 26's `aviary-a1probe`: run as an unprivileged user, it tries to
/// bind each channel port (1020 to 1023), to connect to the host on 1020 to 1027 and to the
/// guest's own ports through the local CID, prints one line per attempt, and exits 0 only when
/// every attempt was refused.
struct VsockA1Scenario: Scenario {
    let info = ScenarioInfo(
        name: "vsock-a1", task: 31, boots: true,
        summary: "A1: the host connects in; an unprivileged guest process opens no channel",
        steps: [
            CommonSteps.start,
            "Build aviary-a1probe (tag aviary_test, linux/arm64) with the local Go",
            "Build or reuse the image \(TestProjects.a1): probe.yaml with the probe and the A1 "
                + "probe as payload",
            "Boot a run VM: the host connects to the guest and gets hello",
            "At boot the probe runs aviary-a1probe as nobody and prints each attempt",
            "Check: aviary-a1probe exits 0 (every attempt refused); its lines go to the result "
                + "file",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "1, and 1 build the first time")

    func run(_ h: Harness) async throws {
        let payload = try h.buildA1Probe()
        let (image, _) = try await h.probeImage("probe", as: TestProjects.a1, payloads: [payload])
        let facts = try await h.withRun(image, label: "vsock-a1") { run in
            _ = try await h.waitForHello(run)
            return try await run.console.waitForProbe()
        }
        let lines = (facts["a1-line"] ?? "").split(separator: "\n").map(String.init)
        h.log.event("a1", ["exit": .string(facts["a1-exit"] ?? "none"), "lines": .list(lines)])
        try require(facts["a1-exit"] != nil, "The probe did not run aviary-a1probe.")
        try require(
            facts["a1-exit"] == "0",
            "aviary-a1probe exited \(facts["a1-exit"] ?? "?"): an unprivileged process reached "
                + "a channel. Its lines: \(lines.joined(separator: " | "))")
    }
}
