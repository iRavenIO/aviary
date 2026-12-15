import AviaryKit
import Foundation
import Testing
import Virtualization

@testable import AviaryVM

/// Direct mount (spec 9.12, shared folder plan W2): the share layout and the delete guard.
private final class DirectFixture {
    let folder: URL
    let project: URL
    let share: URL
    let rootDisk: URL
    let consolePipe = Pipe()
    let socketPair: NetworkSocketPair

    init() throws {
        let fm = FileManager.default
        folder = fm.temporaryDirectory.appendingPathComponent(
            "aviary-direct-\(UUID().uuidString)", isDirectory: true)
        project = folder.appendingPathComponent("project", isDirectory: true)
        share = folder.appendingPathComponent("vm/share", isDirectory: true)
        for url in [project, share.appendingPathComponent("inbox")] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        rootDisk = folder.appendingPathComponent("disk.raw")
        fm.createFile(atPath: rootDisk.path, contents: nil)
        let handle = try FileHandle(forWritingTo: rootDisk)
        try handle.truncate(atOffset: 64 * 1024 * 1024)
        try handle.close()
        socketPair = try NetworkSocketPair()
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func request(_ role: LinuxVMRole = .run, direct: URL?) throws -> LinuxVMRequest {
        LinuxVMRequest(
            role: role, cpuCount: 2, memorySize: 4 * 1024 * 1024 * 1024, rootDisk: rootDisk,
            efiVariableStore: folder.appendingPathComponent("efi-\(UUID().uuidString)"),
            sharedFolder: share, directWorkspace: direct,
            consoleOutput: consolePipe.fileHandleForWriting,
            network: try socketPair.vmFileHandle())
    }

    var expectation: ConfigInspection.Expectation {
        ConfigInspection.Expectation(
            role: .run, rosetta: false, shareFolder: share, directWorkspace: project)
    }
}

private func builder() -> LinuxConfig {
    LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in })
}

private func shareDevice(_ share: VZDirectoryShare) -> VZVirtioFileSystemDeviceConfiguration {
    let device = VZVirtioFileSystemDeviceConfiguration(tag: ConfigInspection.shareTag)
    device.share = share
    return device
}

private func shareViolations(
    _ config: VZVirtualMachineConfiguration, _ expectation: ConfigInspection.Expectation
) -> [ConfigViolation] {
    ConfigInspection.violations(of: config, expecting: expectation).filter { $0.rule == .share }
}

@Suite struct DirectMountShareTests {
    @Test func aDirectRunSharesTheProjectAsWorkspaceAndTheInboxFromItsOwnFolder() throws {
        let fixture = try DirectFixture()
        let built = try builder().make(try fixture.request(direct: fixture.project))
        let devices = built.configuration.directorySharingDevices
        #expect(devices.count == 1)
        let device = try #require(devices.first as? VZVirtioFileSystemDeviceConfiguration)
        #expect(device.tag == "share")
        let multiple = try #require(device.share as? VZMultipleDirectoryShare)
        #expect(Set(multiple.directories.keys) == ["workspace", "inbox"])
        #expect(
            multiple.directories["workspace"]?.url.standardizedFileURL.path
                == fixture.project.standardizedFileURL.path)
        #expect(
            multiple.directories["inbox"]?.url.standardizedFileURL.path
                == fixture.share.appendingPathComponent("inbox").standardizedFileURL.path)
        #expect(multiple.directories.values.allSatisfy { !$0.isReadOnly })
        #expect(shareViolations(built.configuration, fixture.expectation).isEmpty)
    }

    @Test func anIsolatedRunKeepsTheSingleFolderShare() throws {
        let fixture = try DirectFixture()
        let built = try builder().make(try fixture.request(direct: nil))
        let device = try #require(
            built.configuration.directorySharingDevices.first
                as? VZVirtioFileSystemDeviceConfiguration)
        let single = try #require(device.share as? VZSingleDirectoryShare)
        #expect(
            single.directory.url.standardizedFileURL.path == fixture.share.standardizedFileURL.path)
    }

    @Test func aBuildVMNeverGetsADirectMount() throws {
        let fixture = try DirectFixture()
        #expect(throws: AviaryError.self) {
            _ = try builder().make(try fixture.request(.imageSession, direct: fixture.project))
        }
    }

    @Test func aMissingInboxOrALinkedProjectIsRefused() throws {
        let fixture = try DirectFixture()
        let link = fixture.folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.project)
        #expect(throws: AviaryError.self) {
            _ = try builder().make(try fixture.request(direct: link))
        }
        try FileManager.default.removeItem(at: fixture.share.appendingPathComponent("inbox"))
        #expect(throws: AviaryError.self) {
            _ = try builder().make(try fixture.request(direct: fixture.project))
        }
    }

    // MARK: Inspection, negative tests

    private func config(_ share: VZDirectoryShare) -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.directorySharingDevices = [shareDevice(share)]
        return config
    }

    @Test func theInspectionRefusesASingleFolderShareForADirectRun() throws {
        let fixture = try DirectFixture()
        let single = VZSingleDirectoryShare(
            directory: VZSharedDirectory(url: fixture.project, readOnly: false))
        #expect(!shareViolations(config(single), fixture.expectation).isEmpty)
    }

    @Test func theInspectionRefusesAnExtraEntry() throws {
        let fixture = try DirectFixture()
        let extra = VZMultipleDirectoryShare(directories: [
            "workspace": VZSharedDirectory(url: fixture.project, readOnly: false),
            "inbox": VZSharedDirectory(
                url: fixture.share.appendingPathComponent("inbox"), readOnly: false),
            "home": VZSharedDirectory(url: fixture.folder, readOnly: false),
        ])
        #expect(!shareViolations(config(extra), fixture.expectation).isEmpty)
    }

    @Test func theInspectionRefusesAWorkspaceOverAnotherFolder() throws {
        let fixture = try DirectFixture()
        let moved = VZMultipleDirectoryShare(directories: [
            "workspace": VZSharedDirectory(url: fixture.folder, readOnly: false),
            "inbox": VZSharedDirectory(
                url: fixture.share.appendingPathComponent("inbox"), readOnly: false),
        ])
        let found = shareViolations(config(moved), fixture.expectation)
        #expect(found.contains { $0.detail.contains("workspace") })
    }

    @Test func theInspectionRefusesAReadOnlyEntry() throws {
        let fixture = try DirectFixture()
        let readOnly = VZMultipleDirectoryShare(directories: [
            "workspace": VZSharedDirectory(url: fixture.project, readOnly: true),
            "inbox": VZSharedDirectory(
                url: fixture.share.appendingPathComponent("inbox"), readOnly: false),
        ])
        #expect(!shareViolations(config(readOnly), fixture.expectation).isEmpty)
    }

    @Test func theInspectionRefusesADirectShareOnAnIsolatedRun() throws {
        let fixture = try DirectFixture()
        var isolated = fixture.expectation
        isolated.directWorkspace = nil
        let multiple = VZMultipleDirectoryShare(directories: [
            "workspace": VZSharedDirectory(url: fixture.project, readOnly: false),
            "inbox": VZSharedDirectory(
                url: fixture.share.appendingPathComponent("inbox"), readOnly: false),
        ])
        #expect(!shareViolations(config(multiple), isolated).isEmpty)
    }
}

@Suite(.serialized) struct ProtectedRootsTests {
    private func folders() throws -> (base: URL, project: URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-protected-\(UUID().uuidString)", isDirectory: true)
        let project = base.appendingPathComponent("work/project", isDirectory: true)
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent("src"), withIntermediateDirectories: true)
        return (base, project)
    }

    @Test func deletingTheProjectItsInsideOrAFolderHoldingItIsRefused() throws {
        let (base, project) = try folders()
        defer { try? FileManager.default.removeItem(at: base) }
        let roots = ProtectedRoots.shared
        roots.protect(project.path)
        defer { roots.release(project.path) }
        for target in [
            project, project.appendingPathComponent("src"),
            base.appendingPathComponent("work"), base,
        ] {
            #expect(throws: AviaryError.self) { try DiskOps.deleteFolder(at: target) }
            #expect(FileManager.default.fileExists(atPath: target.path))
        }
    }

    @Test func aLinkOrDotsDoNotHideTheProject() throws {
        let (base, project) = try folders()
        defer { try? FileManager.default.removeItem(at: base) }
        ProtectedRoots.shared.protect(project.path)
        defer { ProtectedRoots.shared.release(project.path) }
        let dotted = URL(fileURLWithPath: project.path + "/src/..")
        #expect(throws: AviaryError.self) { try DiskOps.deleteFolder(at: dotted) }
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base)
        let throughLink = link.appendingPathComponent("work/project/src")
        #expect(throws: AviaryError.self) { try DiskOps.deleteFolder(at: throughLink) }
        #expect(FileManager.default.fileExists(atPath: project.appendingPathComponent("src").path))
    }

    @Test func anotherFolderIsDeletedAndAReleasedRootIsNoLongerGuarded() throws {
        let (base, project) = try folders()
        defer { try? FileManager.default.removeItem(at: base) }
        let other = base.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        ProtectedRoots.shared.protect(project.path)
        try DiskOps.deleteFolder(at: other)
        #expect(!FileManager.default.fileExists(atPath: other.path))
        ProtectedRoots.shared.protect(project.path)
        ProtectedRoots.shared.release(project.path)
        #expect(throws: AviaryError.self) { try DiskOps.deleteFolder(at: project) }
        ProtectedRoots.shared.release(project.path)
        try DiskOps.deleteFolder(at: project)
        #expect(!FileManager.default.fileExists(atPath: project.path))
    }

    // MARK: The data root rule, with no live run (W2 review)

    @Test func aFolderOutsideTheDataRootIsRefusedWithNoLiveRun() throws {
        let (base, project) = try folders()
        defer { try? FileManager.default.removeItem(at: base) }
        let data = base.appendingPathComponent("data", isDirectory: true)
        let vm = data.appendingPathComponent("vms/vm-1", isDirectory: true)
        try FileManager.default.createDirectory(at: vm, withIntermediateDirectories: true)
        for target in [
            project, data, URL(fileURLWithPath: data.path + "/vms/.."),
            URL(fileURLWithPath: vm.path + "/../../../work/project"),
        ] {
            #expect(throws: AviaryError.self) { try DiskOps.deleteFolder(at: target, inside: data) }
            #expect(FileManager.default.fileExists(atPath: target.path))
        }
        try DiskOps.deleteFolder(at: vm, inside: data)
        #expect(!FileManager.default.fileExists(atPath: vm.path))
    }

    @Test func aLinkInsideTheDataRootIsNotFollowedOut() throws {
        let (base, project) = try folders()
        defer { try? FileManager.default.removeItem(at: base) }
        let data = base.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(
            at: data.appendingPathComponent("vms"), withIntermediateDirectories: true)
        let link = data.appendingPathComponent("vms/vm-1")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: project)
        #expect(throws: AviaryError.self) { try DiskOps.deleteFolder(at: link, inside: data) }
        let through = data.appendingPathComponent("vms/vm-1/src")
        #expect(throws: AviaryError.self) { try DiskOps.deleteFolder(at: through, inside: data) }
        #expect(FileManager.default.fileExists(atPath: project.appendingPathComponent("src").path))
    }
}
