import AviaryChanges
import AviaryKit
import AviaryStorage
import AviaryWorkspace
import Darwin
import Foundation
import Testing

@testable import AviaryRuns

/// H36 on the live workspace builder: a carried build is refused when the project folder is not
/// the one the source run started on. Real folders in a temporary tree; no VM.
@Suite struct LiveCarriedWorkspaceTests {
    private final class World {
        let root = NSTemporaryDirectory() + "aviary-carried-\(UUID().uuidString)"
        let data: DataFolder
        let forbidden: ForbiddenFolders
        let source = RunID(generator: ULIDGenerator())
        let run = RunID(generator: ULIDGenerator())
        let vm: VMID = "vm-001"

        init() throws {
            let fm = FileManager.default
            for path in [
                "home/Projects/web", "data/vms/vm-001/share",
            ] {
                try fm.createDirectory(
                    atPath: root + "/" + path, withIntermediateDirectories: true)
            }
            try Data("base\n".utf8).write(
                to: URL(fileURLWithPath: root + "/home/Projects/web/README.md"))
            data = try DataFolder.open(
                home: URL(fileURLWithPath: root + "/home", isDirectory: true),
                storageRoot: root + "/data")
            forbidden = ForbiddenFolders(
                homeFolder: root + "/home", configRoot: root + "/home/.aviary",
                dataFolder: root + "/data", systemFolders: [])
            for folder in [source, run] {
                try fm.createDirectory(
                    at: data.runFolder(folder), withIntermediateDirectories: true)
            }
            try write("data/runs/\(source.rawValue)/baseline/README.md", "base\n")
            try write("data/runs/\(source.rawValue)/checkpoints/1/README.md", "agent\n")
        }

        deinit { try? FileManager.default.removeItem(atPath: root) }

        func write(_ path: String, _ text: String) throws {
            let full = root + "/" + path
            try FileManager.default.createDirectory(
                atPath: (full as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            try Data(text.utf8).write(to: URL(fileURLWithPath: full))
        }

        var projectPath: String { root + "/home/Projects/web" }

        /// The real identity of the project folder.
        func identity() -> FolderIdentity {
            var st = stat()
            _ = stat(projectPath, &st)
            return FolderIdentity(device: UInt64(st.st_dev), inode: UInt64(st.st_ino))
        }

        func build() async throws -> RunWorkspaceOutcome {
            let share = try ShareRoot.open(
                path: projectPath, forbidden: forbidden, kind: .project)
            defer { share.close() }
            let workspaces = LiveRunWorkspaces(
                data: data, forbidden: forbidden, folderProbe: { _ in })
            return try await workspaces.buildCarriedWorkspace(
                WorkspaceCarry(source: source), project: LiveProjectShare(root: share),
                run: run, vm: vm, config: FrozenRunConfig(configHash: "h"))
        }

        var workspaceExists: Bool {
            FileManager.default.fileExists(atPath: root + "/data/vms/vm-001/share/workspace")
        }
    }

    @Test func aCarryIntoAReplacedProjectFolderIsRefused() async throws {
        let w = try World()
        let real = w.identity()
        try RunProjectIdentity.write(
            FolderIdentity(device: real.device, inode: real.inode + 1), data: w.data,
            run: w.source)
        do {
            _ = try await w.build()
            Issue.record("The carry was not refused.")
        } catch let error as AviaryError {
            #expect(error.code == .shareRefused)
            #expect(error.message.contains("moved or replaced"))
        }
    }

    @Test func aDamagedIdentityFileIsRefused() async throws {
        let w = try World()
        try w.write("data/runs/\(w.source.rawValue)/project-root.json", "{")
        do {
            _ = try await w.build()
            Issue.record("The carry was not refused.")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
        }
        #expect(!w.workspaceExists)
        #expect(
            !FileManager.default.fileExists(
                atPath: w.data.runFolder(w.run).appendingPathComponent("project-root.json").path))
    }

    @Test func aMatchingFolderIsBuilt() async throws {
        let w = try World()
        try RunProjectIdentity.write(w.identity(), data: w.data, run: w.source)
        _ = try await w.build()
        #expect(try RunProjectIdentity.read(data: w.data, run: w.run) == w.identity())
        #expect(w.workspaceExists)
    }
}
