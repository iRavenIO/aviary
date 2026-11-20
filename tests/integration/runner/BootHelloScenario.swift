import AviaryImages
import AviaryKit
import AviaryVM
import Foundation

/// The project ids of the shared test images. A project id ends in six hex digits (schema
/// pattern of `project.id`). Each image is built once and reused by key
/// (spec 8.4 step 1) by every later scenario.
enum TestProjects {
    static let probe = "it-probe-000001"
    static let a1 = "it-a1-000002"
    static let rosetta = "it-rosetta-000003"
    static let noRosetta = "it-no-rosetta-000004"
    static let gi1 = "it-gi1-000005"
    static let noImage = "it-no-image-000006"
}

extension Harness {
    /// Boots a run VM from `image`, runs `body`, and stops the VM whatever happens.
    func withRun<T: Sendable>(
        _ image: Image, rosetta: Bool = false, label: String, keepVM: Bool = false,
        _ body: (RunVM) async throws -> T
    ) async throws -> T {
        let run = try await bootRun(image, rosetta: rosetta, label: label, keepVM: keepVM)
        let value: T
        do {
            value = try await body(run)
        } catch {
            _ = try? await stopRun(run)
            throw error
        }
        try await stopRun(run)
        return value
    }

    /// The probe image of the boot scenarios (`probe.yaml` with the probe steps).
    func probeImage() async throws -> Image {
        try await probeImage("probe", as: TestProjects.probe).0
    }
}

/// Plan task 31, `boot-hello`: three boots of a clone of a Golden Image; the time from
/// `start()` to `hello` against the 10 s of spec 16.2.
struct BootHelloScenario: Scenario {
    static let boots = 3
    static let target: Duration = .seconds(10)

    let info = ScenarioInfo(
        name: "boot-hello", task: 31, boots: true,
        summary: "Three boots of the probe image; time from start() to hello against 10 s",
        steps: [
            CommonSteps.start,
            "Build the probe image (probe.yaml with the probe steps) from the base, or reuse it",
            "Three times: boot a run VM from a fresh clone, wait for hello, stop it",
            "Record each time from the call of start() to hello; fail when one is over 10 s "
                + "(spec 16.2)",
            CommonSteps.guards, CommonSteps.health, CommonSteps.end,
        ],
        downloads: "none (the probe image build needs no network)",
        vmBoots: "3, and 1 build the first time")

    func run(_ h: Harness) async throws {
        let image = try await h.probeImage()
        var times: [Duration] = []
        for number in 1...Self.boots {
            let elapsed = try await h.withRun(image, label: "boot-hello-\(number)") { run in
                try await h.waitForHello(run).1
            }
            times.append(elapsed)
        }
        h.log.event(
            "hello-times",
            [
                "seconds": .list(times.map { String(format: "%.3f", $0.secondsValue) }),
                "targetSeconds": .int(10),
            ])
        let slow = times.filter { $0 > Self.target }
        try require(
            slow.isEmpty,
            "\(slow.count) of \(Self.boots) boots took longer than 10 s to hello: "
                + times.map { String(format: "%.1f s", $0.secondsValue) }.joined(separator: ", "))
    }
}
