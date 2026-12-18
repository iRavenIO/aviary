import AviaryKit
import Foundation
import Testing
import Virtualization

@testable import AviaryVM

/// Direct mount of several folders (desktop SSH plan, D5a): the share layout `root0` ...
/// `rootN` beside `inbox`, and the strict inspection of it.
private final class RootsFixture {
    let folder: URL
    let roots: [URL]
    let share: URL
    let rootDisk: URL
    let consolePipe = Pipe()
    let socketPair: NetworkSocketPair

    init(count: Int = 3) throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(
            "aviary-roots-\(UUID().uuidString)", isDirectory: true)
        folder = base
        roots = (0..<count).map { base.appendingPathComponent("mac/r\($0)", isDirectory: true) }
        share = folder.appendingPathComponent("vm/share", isDirectory: true)
        for url in roots + [share.appendingPathComponent("inbox")] {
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

    func request(
        _ role: LinuxVMRole = .run, roots: [URL]? = nil, direct: URL? = nil
    ) throws -> LinuxVMRequest {
        LinuxVMRequest(
            role: role, cpuCount: 2, memorySize: 4 * 1024 * 1024 * 1024, rootDisk: rootDisk,
            efiVariableStore: folder.appendingPathComponent("efi-\(UUID().uuidString)"),
            sharedFolder: share, directWorkspace: direct, directRoots: roots ?? self.roots,
            consoleOutput: consolePipe.fileHandleForWriting,
            network: try socketPair.vmFileHandle())
    }

    var expectation: ConfigInspection.Expectation {
        ConfigInspection.Expectation(
            role: .run, rosetta: false, shareFolder: share, directRoots: roots)
    }

    var inbox: URL { share.appendingPathComponent("inbox") }

    func entries(_ roots: [URL]) -> [String: VZSharedDirectory] {
        var out = ["inbox": VZSharedDirectory(url: inbox, readOnly: false)]
        for (index, root) in roots.enumerated() {
            out["root\(index)"] = VZSharedDirectory(url: root, readOnly: false)
        }
        return out
    }
}

private func builder() -> LinuxConfig {
    LinuxConfig(rosettaAvailability: { .installed }, validator: { _ in })
}

private func config(_ share: VZDirectoryShare) -> VZVirtualMachineConfiguration {
    let config = VZVirtualMachineConfiguration()
    let device = VZVirtioFileSystemDeviceConfiguration(tag: ConfigInspection.shareTag)
    device.share = share
    config.directorySharingDevices = [device]
    return config
}

private func violations(
    _ share: VZDirectoryShare, _ expectation: ConfigInspection.Expectation
) -> [ConfigViolation] {
    ConfigInspection.violations(of: config(share), expecting: expectation)
        .filter { $0.rule == .share }
}

@Suite struct DirectRootsShareTests {
    @Test func eachRootIsItsOwnEntryBesideTheInbox() throws {
        let fixture = try RootsFixture()
        let built = try builder().make(try fixture.request())
        let device = try #require(
            built.configuration.directorySharingDevices.first
                as? VZVirtioFileSystemDeviceConfiguration)
        #expect(device.tag == "share")
        let multiple = try #require(device.share as? VZMultipleDirectoryShare)
        #expect(Set(multiple.directories.keys) == ["root0", "root1", "root2", "inbox"])
        for (index, root) in fixture.roots.enumerated() {
            #expect(
                multiple.directories["root\(index)"]?.url.standardizedFileURL.path
                    == root.standardizedFileURL.path)
        }
        #expect(multiple.directories.values.allSatisfy { !$0.isReadOnly })
        #expect(violations(multiple, fixture.expectation).isEmpty)
    }

    @Test func thirtyTwoRootsBuildAndThirtyThreeAreRefused() throws {
        let many = try RootsFixture(count: 32)
        _ = try builder().make(try many.request())
        let tooMany = try RootsFixture(count: 33)
        #expect(throws: AviaryError.self) { _ = try builder().make(try tooMany.request()) }
    }

    /// Negative: the request refuses what would put more than the roots on the share.
    @Test func theRequestRefusals() throws {
        let fixture = try RootsFixture()
        // A project root and several folders together.
        #expect(throws: AviaryError.self) {
            _ = try builder().make(try fixture.request(direct: fixture.roots[0]))
        }
        // A build VM never gets a share.
        #expect(throws: AviaryError.self) {
            _ = try builder().make(try fixture.request(.imageSession))
        }
        // A linked root.
        let link = fixture.folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.roots[0])
        #expect(throws: AviaryError.self) {
            _ = try builder().make(try fixture.request(roots: [link]))
        }
        // A missing root and a missing inbox.
        #expect(throws: AviaryError.self) {
            _ = try builder().make(
                try fixture.request(
                    roots: [fixture.folder.appendingPathComponent("absent")]))
        }
        try FileManager.default.removeItem(at: fixture.inbox)
        #expect(throws: AviaryError.self) { _ = try builder().make(try fixture.request()) }
    }

    // MARK: Inspection, negative tests

    @Test func theInspectionRefusesASingleFolderShare() throws {
        let fixture = try RootsFixture()
        let single = VZSingleDirectoryShare(
            directory: VZSharedDirectory(url: fixture.roots[0], readOnly: false))
        #expect(!violations(single, fixture.expectation).isEmpty)
    }

    @Test func theInspectionRefusesAnExtraEntry() throws {
        let fixture = try RootsFixture()
        var entries = fixture.entries(fixture.roots)
        entries["home"] = VZSharedDirectory(url: fixture.folder, readOnly: false)
        #expect(
            !violations(VZMultipleDirectoryShare(directories: entries), fixture.expectation).isEmpty
        )
        var more = fixture.entries(fixture.roots)
        more["root3"] = VZSharedDirectory(url: fixture.folder, readOnly: false)
        #expect(
            !violations(VZMultipleDirectoryShare(directories: more), fixture.expectation).isEmpty)
    }

    @Test func theInspectionRefusesAMissingEntry() throws {
        let fixture = try RootsFixture()
        var entries = fixture.entries(fixture.roots)
        entries["root2"] = nil
        #expect(
            !violations(VZMultipleDirectoryShare(directories: entries), fixture.expectation).isEmpty
        )
        var noInbox = fixture.entries(fixture.roots)
        noInbox["inbox"] = nil
        #expect(
            !violations(VZMultipleDirectoryShare(directories: noInbox), fixture.expectation).isEmpty
        )
    }

    @Test func theInspectionRefusesARootOverAnotherFolderOrSwapped() throws {
        let fixture = try RootsFixture()
        var moved = fixture.entries(fixture.roots)
        moved["root1"] = VZSharedDirectory(url: fixture.folder, readOnly: false)
        let found = violations(VZMultipleDirectoryShare(directories: moved), fixture.expectation)
        #expect(found.contains { $0.detail.contains("root1") })
        let swapped = fixture.entries([fixture.roots[1], fixture.roots[0], fixture.roots[2]])
        #expect(
            !violations(VZMultipleDirectoryShare(directories: swapped), fixture.expectation).isEmpty
        )
    }

    @Test func theInspectionRefusesAReadOnlyEntry() throws {
        let fixture = try RootsFixture()
        var entries = fixture.entries(fixture.roots)
        entries["root0"] = VZSharedDirectory(url: fixture.roots[0], readOnly: true)
        #expect(
            !violations(VZMultipleDirectoryShare(directories: entries), fixture.expectation).isEmpty
        )
    }

    @Test func theInspectionRefusesTheRootsLayoutForOtherRuns() throws {
        let fixture = try RootsFixture()
        let layout = VZMultipleDirectoryShare(directories: fixture.entries(fixture.roots))
        var isolated = fixture.expectation
        isolated.directRoots = []
        #expect(!violations(layout, isolated).isEmpty)
        var project = fixture.expectation
        project.directRoots = []
        project.directWorkspace = fixture.roots[0]
        #expect(!violations(layout, project).isEmpty)
        // Roots together with a project root expect no multiple share at all.
        var both = fixture.expectation
        both.directWorkspace = fixture.roots[0]
        #expect(both.directEntries == nil)
    }
}
