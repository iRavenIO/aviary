import AviaryImages
import AviaryKit
import Foundation

/// Plan task 31, `status-sequence`: GI-12 through `aviary image status`. The statuses Missing,
/// Building, Ready, Building, Build failed, Outdated in turn, with the In use count.
///
/// Spec is silent on a base update in v1's suite: the last step that makes the image Outdated
/// is a configuration change with no build, since the optional second base build of approval
/// point B3 may not run. The base update form needs that build.
struct StatusSequenceScenario: Scenario {
    static let expected = ["Missing", "Building", "Ready", "Building", "Build failed", "Outdated"]
    static let buildingLimit: Duration = .seconds(600)

    let info = ScenarioInfo(
        name: "status-sequence", task: 31, boots: true,
        summary: "GI-12 through aviary image status",
        steps: [
            CommonSteps.start,
            "Stage simple.yaml as a fresh project; aviary image status (Debug options --root, "
                + "--data-root, --guest-binary, run in the project folder) says Missing",
            "Start the build; the command says Building while it runs, then Ready",
            "Stage failing-step.yaml; start its build: Building, then Build failed",
            "Stage simple.yaml with another variant and build nothing: Outdated",
            "Record each status with its In use count",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "2 builds")

    func run(_ h: Harness) async throws {
        let id = h.freshProject("status")
        var seen: [String] = []
        let staged = try h.stage("simple", as: id)
        seen.append(try status(h, staged))
        try await buildWhileWatching(h, try h.request(h.load(staged)), staged, into: &seen)
        seen.append(try status(h, staged))

        let failing = try h.stage("failing-step", as: id)
        try await buildWhileWatching(h, try h.request(h.load(failing)), failing, into: &seen)
        seen.append(try status(h, failing))

        let changed = try h.stage("simple", as: id, values: ["VARIANT": "3"])
        seen.append(try status(h, changed))

        h.log.event("sequence", ["seen": .list(seen), "expected": .list(Self.expected)])
        try require(
            seen == Self.expected,
            "aviary image status showed \(seen.joined(separator: ", ")); GI-12 wants "
                + Self.expected.joined(separator: ", ") + ".")
    }

    /// Runs the build in a task and adds "Building" once the command shows it.
    func buildWhileWatching(
        _ h: Harness, _ request: GoldenBuildRequest, _ staged: StagedProject,
        into seen: inout [String]
    ) async throws {
        try h.guardian.check(.build, what: "status build")
        let golden = h.golden
        let task = Task { try await golden.build(request) }
        let building = try await withLimit(Self.buildingLimit, "The Building status") {
            while true {
                let now = try status(h, staged)
                if now == "Building" { return now }
                try await Task.sleep(for: .seconds(1))
            }
        }
        seen.append(building)
        let outcome = try await task.value
        h.log.event(
            "build",
            ["project": .string(staged.id), "outcome": .string(String(describing: outcome))])
    }

    /// The `Status:` line of `aviary image status`, recorded with its In use line.
    func status(_ h: Harness, _ staged: StagedProject) throws -> String {
        let result = try runCommand(
            h.repo.cli.path,
            [
                "image", "status", "--root", h.roots.root.path, "--data-root", h.roots.root.path,
                "--guest-binary", h.repo.healthGuest.path,
            ], directory: staged.folder)
        let lines = result.output.split(separator: "\n").map(String.init)
        let status = lines.first { $0.hasPrefix("Status: ") }.map { String($0.dropFirst(8)) }
        let inUse = lines.first { $0.hasPrefix("In use: ") } ?? "In use: ?"
        h.log.event(
            "cli-status",
            [
                "exit": .int(Int64(result.status)), "status": .string(status ?? "none"),
                "inUse": .string(inUse),
            ])
        guard let status else {
            throw ScenarioFailure(
                "aviary image status printed no status (exit \(result.status)): \(result.output)")
        }
        return status
    }
}
