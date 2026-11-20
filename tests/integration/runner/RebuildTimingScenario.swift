import AviaryImages
import AviaryKit
import Foundation

/// Plan task 31, `rebuild-timing`: spec 17.11 (L7495-7496), a Golden Image rebuild after
/// adding one apt package takes at most 3 minutes, excluding download time.
///
/// Spec is silent on how to take the download time out. The runner measures the whole rebuild,
/// downloads included, so a pass holds for the spec's figure too; a failure says so.
struct RebuildTimingScenario: Scenario {
    static let target: Duration = .seconds(180)

    let info = ScenarioInfo(
        name: "rebuild-timing", task: 31, boots: true,
        summary: "17.11: rebuild after adding one apt package within 3 minutes",
        steps: [
            CommonSteps.start,
            "Build apt-one.yaml (apt package tree) as a fresh project",
            "Stage apt-two.yaml (tree and pv) and time its build from the request to the "
                + "activation",
            "Fail when the rebuild took more than 180 s (downloads included)",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "In the build VM: package lists and the apt packages tree and pv (under 1 MB "
            + "each; approval point B3)",
        vmBoots: "2 builds")

    func run(_ h: Harness) async throws {
        let id = h.freshProject("rebuild")
        _ = try h.builtImage(
            await h.buildGolden(
                try h.request(h.load(h.stage("apt-one", as: id))), label: "apt-one"),
            "apt-one")
        let request = try h.request(h.load(h.stage("apt-two", as: id)))
        let started = ContinuousClock.now
        let image = try h.builtImage(await h.buildGolden(request, label: "apt-two"), "apt-two")
        let elapsed = ContinuousClock.now - started
        h.log.event(
            "rebuild",
            ["image": .string(image.id), "seconds": .seconds(elapsed), "targetSeconds": .int(180)])
        try require(
            elapsed <= Self.target,
            String(
                format: "The rebuild took %.0f s, more than 180 s (downloads included).",
                elapsed.secondsValue))
    }
}
