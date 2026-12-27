import Foundation

// `harbor-place`: Aviary as a place for Harbor. It is in no gate, uses
// no model and needs no key.
//
//   AVIARY_B1_PYTHON=<python of the virtual environment> AVIARY_B1_TASK=<task folder> \
//     make test-integration SCENARIO=harbor-place
//
// The checks are in benchmarks/harbor/tests/vm_checks.py. They run on the Mac and start their own
// runs in the Aviary of this scenario, one after the other.

struct HarborPlaceScenario: HostScenario {
    let info = ScenarioInfo(
        name: "harbor-place", task: 0, boots: true,
        summary: "The checks of the Harbor place in a VM, then whole Harbor jobs with "
            + "the reference solution and the no-op agent; no model",
        steps: RunKit.steps + [
            "Build the project's image with image.rosetta: true and open network mode",
            "benchmarks/harbor/tests/vm_checks.py", "No run is left", RunKit.end,
        ],
        downloads: "two images of the task fin-saccr-rwa, about 190 MB, in the VM",
        vmBoots: "7 runs after the setup")

    func runHosted(_ host: HostContext) async throws {
        guard let python = host.environment["AVIARY_B1_PYTHON"],
            let task = host.environment["AVIARY_B1_TASK"]
        else { throw ScenarioFailure("Set AVIARY_B1_PYTHON and AVIARY_B1_TASK.") }
        let session = try await HostSession.open(host: host, agent: .bash, warmUp: ["-c", "true"])
        defer { session.closeNow() }
        let checks = Checks(log: host.log)
        let file = try WaveCKit.projectFile(session)
        let plain = try String(contentsOf: file, encoding: .utf8)
        defer { try? Data(plain.utf8).write(to: file) }
        try Data((plain + "\nimage:\n  rosetta: true\n").utf8).write(to: file)
        let image = try await WaveCKit.run(
            session, ["image", "build"], timeout: .seconds(20 * 60))
        try require(image.status == 0, "aviary image build: \(image.status) \(image.err)")

        let layout = session.layout
        let place = layout.base.appendingPathComponent("place.json")
        try JSONSerialization.data(withJSONObject: [
            "program": host.repo.cli.path, "root": layout.configRoot.path,
            "home": layout.cliHome.path, "project": layout.projectRoot.path,
        ]).write(to: place)
        let folder = host.repo.root.appendingPathComponent("benchmarks/harbor")
        var environment = session.cliEnvironment()
        environment["PYTHONPATH"] = "\(folder.path):\(folder.path)/tests"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["PYTHONUNBUFFERED"] = "1"
        environment["AVIARY_PLACE"] = place.path
        environment["AVIARY_PLACE_TASK"] = task
        // One class or check, for work on it: AVIARY_B1_ONLY=A_InVM.test_users
        let only = host.environment["AVIARY_B1_ONLY"].map { [$0] } ?? []
        let done = try runCommand(
            python, [folder.path + "/tests/vm_checks.py"] + only, environment: environment)
        print(done.output)
        checks.expect(
            done.status == 0, "checks", "every check of the place passes",
            measured: "\(done.status)")
        let left = try await session.activeRunIDs()
        checks.expect(left.isEmpty, "left", "no run is left", measured: "\(left.count)")
        try checks.finish()
    }
}
