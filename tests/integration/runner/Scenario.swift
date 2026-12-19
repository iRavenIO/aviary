import Foundation

// The scenarios of plan task 20 and M2 task 17 and what each would do. `--list` and `--dry-run` print this
// without booting anything.

/// What a scenario is, for the listing and the dry run.
struct ScenarioInfo: Sendable, Equatable {
    /// The name on the command line: `aviary-integration <name>`.
    let name: String
    /// The plan task that runs it on the Mac.
    let task: Int
    /// True when it boots a VM. Such a scenario refuses without `AVIARY_ALLOW_VM=1` (R2).
    let boots: Bool
    let summary: String
    /// What it does, in order.
    let steps: [String]
    /// What it downloads, if anything (plan section 7).
    let downloads: String
    /// How many VMs it boots, roughly.
    let vmBoots: String
}

/// One scenario.
protocol Scenario: Sendable {
    var info: ScenarioInfo { get }
    /// Runs the scenario. Throws `ScenarioFailure` when a check fails.
    func run(_ harness: Harness) async throws
}

/// Every scenario, in the order of plan tasks 29 to 32, then the one that boots nothing.
enum Catalog {
    static let all: [any Scenario] = [
        SmokeScenario(),
        BuildBaseScenario(),
        BootHelloScenario(),
        StopDeletesScenario(),
        VsockA1Scenario(),
        TwoBootsScenario(),
        SealDigestScenario(),
        GoldenScenario(),
        FailuresScenario(),
        StatusSequenceScenario(),
        RetentionScenario(),
        RebuildTimingScenario(),
        RosettaScenario(),
        MeasureBootScenario(),
        ConfigValidateScenario(),
        RunVersionScenario(),
        RunShellScenario(),
        RunResizeScenario(),
        RunPipeScenario(),
        RunWorkspaceScenario(),
        RunBoundaryScenario(),
        RunStopScenario(),
        RunFilterScenario(),
        RunAttachScenario(),
        RunCastScenario(),
        ImageXPCScenario(),
        RunStateScenario(),
        GatewayScenario(),
        RunHandsOnScenario(),
        RunCheckpointScenario(),
        RunApplyUndoScenario(),
        RunHostileWorkspaceScenario(),
        ShareVisibilityScenario(),
        AccessSessionScenario(),
        AccessDenyScenario(),
        RootOnceScenario(),
        RootSessionScenario(),
        RootDenyScenario(),
        CodexChatGPTScenario(),
        MacSyncScenario(),
        PodmanSpikeScenario(),
        DesktopSshSpikeScenario(),
        ContainersScenario(),
        DirectScenario(),
        DesktopSshScenario(),
        BrowserSpikeScenario(),
    ]

    /// The names plan task 20 lists, which the listing must hold.
    static let plannedNames = [
        "smoke", "build-base", "boot-hello", "stop-deletes", "vsock-a1", "two-boots",
        "seal-digest", "golden", "failures", "status-sequence", "retention", "rebuild-timing",
        "rosetta", "measure-boot",
    ]

    /// The scenarios of M2 plan task 17, in the order of `M2_SCENARIOS`.
    static let m2Names = [
        "run-version", "run-shell", "run-resize", "run-pipe", "run-workspace", "run-boundary",
        "run-stop", "run-filter",
    ]

    /// The scenarios of M2b plan tasks 9 and 18, in the order of `M2B_SCENARIOS`.
    static let m2bNames = ["run-attach", "run-cast", "image-xpc", "run-state"]
    /// The M3 scenario (M3 plan task 22).
    static let m3Names = ["gateway"]
    /// Those of task 18.
    static let m2bWaveCNames = ["image-xpc", "run-state"]

    static func find(_ name: String) -> (any Scenario)? {
        all.first { $0.info.name == name }
    }

    /// The text of `--list`: one line per scenario.
    static func listing() -> String {
        let width = all.map(\.info.name.count).max() ?? 0
        var lines = ["Scenarios of aviary-integration (plan task 20):"]
        for scenario in all {
            let info = scenario.info
            let name = info.name.padding(toLength: width, withPad: " ", startingAt: 0)
            let boots = info.boots ? "boots VMs" : "no boot  "
            lines.append("  \(name)  task \(info.task)  \(boots)  \(info.summary)")
        }
        lines.append(
            "Scenarios that boot VMs refuse to start unless \(VMGate.variable)=1 is set.")
        return lines.joined(separator: "\n")
    }

    /// The text of `--dry-run` for one scenario. It reads the guard's sources and computes the
    /// roots, but creates nothing and boots nothing.
    static func dryRun(
        _ info: ScenarioInfo, roots: IntegrationRoots, environment: [String: String],
        load: any LoadSource, disk: any DiskSource
    ) -> String {
        var lines = ["Scenario \(info.name) (plan task \(info.task)): \(info.summary)"]
        if let refusal = VMGate.refusal(for: info, environment: environment) {
            lines.append("  Gate: would refuse now. \(refusal)")
        } else if info.boots {
            lines.append("  Gate: \(VMGate.variable)=1 is set; it would boot VMs.")
        } else {
            lines.append("  Gate: boots no VM, so it needs no \(VMGate.variable).")
        }
        lines.append("  Data root and configuration root (R3): \(roots.root.path)")
        lines.append("  Project folders: \(roots.projects.path)")
        if let refusal = roots.refusal() { lines.append("  Roots: refused. \(refusal)") }
        let free = try? disk.freeBytes(at: roots.root)
        for point in [GuardPoint.build, .boot] where info.boots {
            let reading = BootGuard.evaluate(
                point: point, freeBytes: free, load: load.oneMinuteLoad(), cpus: load.cpuCount,
                checkLoad: true)
            let freeText = free.map(gibibytes) ?? "unknown"
            let loadText = reading.load.map { String(format: "%.2f", $0) } ?? "unknown"
            let verdict = reading.refusal.map { "would refuse: \($0)" } ?? "would allow"
            lines.append(
                "  Guard before each \(point.rawValue): free \(freeText), load \(loadText) "
                    + "of \(reading.cpus) CPUs, \(verdict)")
        }
        lines.append("  VM boots: \(info.vmBoots)")
        lines.append("  Downloads: \(info.downloads)")
        lines.append("  Steps:")
        for (number, step) in info.steps.enumerated() {
            lines.append("    \(number + 1). \(step)")
        }
        return lines.joined(separator: "\n")
    }
}

/// The steps every booting scenario shares, for the dry run.
enum CommonSteps {
    static let start =
        "Check the gate, the roots, then open the data folder and run start-up recovery of the "
        + "VM manager and the build driver"
    static let guards =
        "Before every build: free disk at least 13 GB (ADR 0007) and the 1-minute load average "
        + "at most the CPU count; before every boot: free disk at least 5 GB and the same load "
        + "check; each reading goes to the result file"
    static let health =
        "Copy every console line to the results folder; fail on a health report, "
        + "\"Illegal instruction\" or a kernel Oops"
    static let end =
        "Delete every VM clone, check vms/ and images/.building/ are empty, print what is left "
        + "on disk with sizes"
}
