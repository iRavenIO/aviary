import AviaryKit
import AviaryVM
import Darwin
import Foundation
import Virtualization

/// The cases of plan task 6 that need the virtualization entitlement (later ruling:
/// `validate()` needs it, so they run here): the framework accepts each role's configuration,
/// and the Rosetta share. It builds and validates each configuration and never starts a VM, so
/// it needs no `AVIARY_ALLOW_VM`.
struct ConfigValidateScenario: Scenario {
    let info = ScenarioInfo(
        name: "config-validate", task: 6, boots: false,
        summary: "The framework's validate() accepts each role's configuration (no boot)",
        steps: [
            "Check the roots; make a work folder under work/ with sparse disk files",
            "For a run VM, a Golden Image build VM and a base image build VM (with a read-only "
                + "seed): build the configuration with LinuxConfig, which inspects it and calls "
                + "the framework's validate()",
            "A run VM of an image with image.rosetta: true: validated with exactly one file "
                + "system device, tag rosetta, over the Rosetta share",
            "A Golden Image build VM of an image with image.rosetta: true: no file system "
                + "device (MC-2)",
            "Check each summary for the B14 disk modes and the balloon; inspection finds no "
                + "violation",
            "Delete the work folder; no VM is started",
        ],
        downloads: "none", vmBoots: "none")

    struct Case {
        let name: String
        let role: LinuxVMRole
        let rosetta: Bool
        let fileSystemDevices: Int
    }

    static let cases = [
        Case(name: "run", role: .run, rosetta: false, fileSystemDevices: 0),
        Case(name: "run-rosetta", role: .run, rosetta: true, fileSystemDevices: 1),
        Case(name: "golden-build", role: .goldenBuild, rosetta: false, fileSystemDevices: 0),
        Case(name: "golden-build-rosetta", role: .goldenBuild, rosetta: true, fileSystemDevices: 0),
        Case(name: "base-build", role: .baseBuild, rosetta: false, fileSystemDevices: 0),
    ]

    func run(_ h: Harness) async throws {
        try Self.validateAll(work: h.roots.work, log: h.log)
    }

    /// The scenario without the harness: it opens no database and needs no guest binary.
    static func validateAll(work: URL, log: ResultLog) throws {
        let folder = work.appendingPathComponent(
            "validate-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw failure(error, while: "Creating \(folder.path)")
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let rosetta = VZLinuxRosettaDirectoryShare.availability
        log.event("rosetta", ["installed": .bool(rosetta == .installed)])
        try require(
            rosetta == .installed,
            "Rosetta is not installed on this Mac, so the Rosetta case cannot be validated.")
        let root = folder.appendingPathComponent("root.raw")
        let seed = folder.appendingPathComponent("seed.iso")
        try makeSparse(root, bytes: 1 << 30)
        try makeSparse(seed, bytes: 1 << 20)
        var failures: [String] = []
        for item in cases {
            do {
                let summary = try validate(item, root: root, seed: seed, folder: folder)
                log.event(
                    "validated",
                    [
                        "case": .string(item.name), "role": .string(item.role.rawValue),
                        "summary": .string(summary),
                    ])
            } catch {
                log.event(
                    "refused",
                    ["case": .string(item.name), "error": .string(String(describing: error))])
                failures.append("\(item.name): \(error)")
            }
        }
        try require(failures.isEmpty, failures.joined(separator: "; "))
    }

    static func validate(_ item: Case, root: URL, seed: URL, folder: URL) throws -> String {
        let pair: NetworkSocketPair
        do {
            pair = try NetworkSocketPair()
        } catch {
            throw failure(error, while: "Making the network socket pair")
        }
        defer {
            pair.closeVMEnd()
            pair.closeHostEnd()
        }
        let console = Pipe()
        let request = LinuxVMRequest(
            role: item.role, cpuCount: 2, memorySize: 4 << 30, rootDisk: root,
            efiVariableStore: folder.appendingPathComponent("\(item.name).efi"),
            seedDisk: item.role == .baseBuild ? seed : nil, rosetta: item.rosetta,
            consoleOutput: console.fileHandleForWriting, network: try pair.vmFileHandle())
        let built: LinuxVMConfiguration
        do {
            built = try LinuxConfig().make(request)
        } catch {
            throw failure(error, while: "Building the \(item.name) configuration")
        }
        let config = built.configuration
        let violations = ConfigInspection.violations(of: config, expecting: built.expectation)
        try require(violations.isEmpty, "inspection found \(violations)")
        try require(
            config.directorySharingDevices.count == item.fileSystemDevices,
            "\(config.directorySharingDevices.count) file system devices, not \(item.fileSystemDevices)"
        )
        if item.fileSystemDevices == 1 {
            let device =
                config.directorySharingDevices.first as? VZVirtioFileSystemDeviceConfiguration
            try require(
                device?.tag == ConfigInspection.rosettaTag, "the device's tag is not rosetta")
            try require(device?.share is VZLinuxRosettaDirectoryShare, "the share is not Rosetta's")
        }
        for part in ["caching=cached", "synchronization=fsync", "balloon=1"] {
            try require(built.summary.contains(part), "the summary lacks \(part): \(built.summary)")
        }
        return built.summary
    }

    static func makeSparse(_ url: URL, bytes: off_t) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0, ftruncate(fd, bytes) == 0 else {
            if fd >= 0 { close(fd) }
            throw ScenarioFailure("Could not make the sparse file \(url.path).")
        }
        close(fd)
    }
}
