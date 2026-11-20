import AviaryImages
import AviaryKit
import Foundation

/// Plan task 31, `retention`: GI-13 in its v1 form. v1 has no version pins, so the old version
/// is held by a running VM instead (spec 13.12). With `images.keepVersions: 2`, after five
/// builds the current, the previous and the in-use version remain; once the run ends, the next
/// build deletes the old one (retention runs after a build).
struct RetentionScenario: Scenario {
    static let builds = 5

    let info = ScenarioInfo(
        name: "retention", task: 31, boots: true,
        summary: "GI-13 v1 form: keepVersions 2 with one old version in use",
        steps: [
            CommonSteps.start,
            "Build simple.yaml variant 1 as a fresh project; boot a run VM from it and keep it "
                + "running",
            "Build variants 2 to 5: versions 1 (in use), 4 and 5 keep their folders; 2 and 3 "
                + "are deleted",
            "Stop the VM; build variant 6: only 5 and 6 remain",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none", vmBoots: "6 builds, 1 run")

    func run(_ h: Harness) async throws {
        let id = h.freshProject("retention")
        var images: [Image] = []
        images.append(try await build(h, id: id, variant: 1))
        let run = try await h.bootRun(images[0], rosetta: false, label: "retention-in-use")
        do {
            _ = try await h.waitForHello(run)
            for variant in 2...Self.builds {
                images.append(try await build(h, id: id, variant: variant))
            }
            try check(h, images, kept: [0, 3, 4], when: "after five builds with version 1 in use")
        } catch {
            _ = try? await h.stopRun(run)
            throw error
        }
        try await h.stopRun(run)
        images.append(try await build(h, id: id, variant: Self.builds + 1))
        try check(h, images, kept: [4, 5], when: "after the run ended and one more build")
    }

    func build(_ h: Harness, id: String, variant: Int) async throws -> Image {
        let request = try h.request(
            h.load(h.stage("simple", as: id, values: ["VARIANT": String(variant)])))
        return try h.builtImage(await h.buildGolden(request, label: "v\(variant)"), "v\(variant)")
    }

    /// The versions at `kept` (indexes into `images`) have their folders; the others do not.
    func check(_ h: Harness, _ images: [Image], kept: Set<Int>, when: String) throws {
        var present: [String] = []
        for (index, image) in images.enumerated() {
            guard let id = AnyImageID(rawValue: image.id) else {
                throw ScenarioFailure("\(image.id) is not an image id.")
            }
            let exists = FileManager.default.fileExists(atPath: h.store.versionFolder(id).path)
            if exists { present.append("v\(index + 1)") }
            try require(
                exists == kept.contains(index),
                "v\(index + 1) (\(image.id)) is \(exists ? "kept" : "deleted") \(when).")
        }
        h.log.event("retention", ["when": .string(when), "present": .list(present)])
    }
}
