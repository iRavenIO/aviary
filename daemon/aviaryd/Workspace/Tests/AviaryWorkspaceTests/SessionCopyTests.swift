import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// The project copy of an image session (premium plan E4e): the copy rules of a run's
/// workspace, made under the session's build folder, never under `runs/`.
@Suite struct SessionCopyTests {
    private struct World {
        let tree: TempTree
        let data: DataFolder
        let forbidden: ForbiddenFolders
        let session = BuildID(generator: ULIDGenerator())
        let vm: VMID = "vm-001"

        init() throws {
            tree = try TempTree("session")
            try tree.folder("home/Projects/web")
            try tree.folder("outside")
            try tree.write("outside/secret.txt", "outside\n")
            let home = URL(fileURLWithPath: tree.full("home"), isDirectory: true)
            data = try DataFolder.open(home: home, storageRoot: tree.full("data"))
            try tree.folder("data/vms/vm-001/share")
            try tree.folder("data/images/.building/\(session.rawValue)")
            try tree.folder("sys")
            forbidden = ForbiddenFolders(
                homeFolder: tree.full("home"), configRoot: tree.full("home/.aviary"),
                dataFolder: tree.full("data"), systemFolders: [tree.full("sys")])
        }

        var build: String { "data/images/.building/\(session.rawValue)" }

        func copy(exclude: [String] = []) throws -> CloneWalk.Report {
            let project = try ShareRoot.open(
                path: tree.full("home/Projects/web"), forbidden: forbidden, kind: .project)
            let share = try ShareRoot.open(
                path: tree.full("data/vms/vm-001/share"), forbidden: forbidden, kind: .workspace)
            return try SessionCopy(data: data, exclude: exclude).build(
                project: project, share: share, session: session, vm: vm)
        }
    }

    @Test func copiesWithTheRunRulesAndLeavesNoCopyFolder() throws {
        let world = try World()
        try world.tree.write("home/Projects/web/README.md", "hello\n")
        try world.tree.write("home/Projects/web/.env", "TOKEN=secret\n")
        try world.tree.write("home/Projects/web/node_modules/pkg/index.js", "module")
        try world.tree.write(
            "home/Projects/web/.git/config", "[remote \"o\"]\n\turl = https://me:pw@h/r.git\n")
        let before = world.tree.digest("home/Projects/web")
        try world.copy()

        let workspace = "data/vms/vm-001/share/workspace"
        #expect(world.tree.read("\(workspace)/README.md") == "hello\n")
        #expect(!world.tree.exists("\(workspace)/.env"))
        #expect(!world.tree.exists("\(workspace)/node_modules"))
        #expect(!(world.tree.read("\(workspace)/.git/config") ?? "").contains("pw@"))
        #expect(world.tree.digest("home/Projects/web") == before)
        // Nothing under runs/, and the copy folder is gone from the build folder.
        #expect(world.tree.names("data/runs").isEmpty)
        #expect(!world.tree.exists("\(world.build)/\(SessionCopy.folderName)"))
    }

    /// Negative: a link in the project that points outside it is copied as a link, never
    /// followed; nothing of its target reaches the share.
    @Test func aLinkOutOfTheProjectIsNotFollowed() throws {
        let world = try World()
        try world.tree.link("home/Projects/web/escape", to: world.tree.full("outside"))
        try world.tree.link(
            "home/Projects/web/file", to: world.tree.full("outside/secret.txt"))
        try world.copy()
        let workspace = "data/vms/vm-001/share/workspace"
        #expect(world.tree.isLink("\(workspace)/escape"))
        #expect(world.tree.isLink("\(workspace)/file"))
        #expect(world.tree.linkTarget("\(workspace)/escape") == world.tree.full("outside"))
        // The share holds only the links: no folder and no file content from outside.
        var found = false
        let walker = FileManager.default.enumerator(atPath: world.tree.full(workspace))
        while let name = walker?.nextObject() as? String {
            if name.hasSuffix("secret.txt") { found = true }
        }
        #expect(!found)
    }

    /// Negative: a share that is not the share folder of the VM is refused, and nothing is made.
    @Test func anotherFolderAsTheShareIsRefused() throws {
        let world = try World()
        try world.tree.folder("data/vms/vm-002/share")
        let project = try ShareRoot.open(
            path: world.tree.full("home/Projects/web"), forbidden: world.forbidden, kind: .project)
        let share = try ShareRoot.open(
            path: world.tree.full("data/vms/vm-002/share"), forbidden: world.forbidden,
            kind: .workspace)
        #expect(throws: AviaryError.self) {
            try SessionCopy(data: world.data).build(
                project: project, share: share, session: world.session, vm: world.vm)
        }
        #expect(!world.tree.exists("data/vms/vm-001/share/workspace"))
        #expect(!world.tree.exists("data/vms/vm-002/share/workspace"))
        #expect(!world.tree.exists("\(world.build)/\(SessionCopy.folderName)"))
    }

    /// A failed copy (the share already holds a workspace) leaves no copy folder behind.
    @Test func aFailedCopyLeavesNoCopyFolder() throws {
        let world = try World()
        try world.tree.write("home/Projects/web/a.txt", "a")
        try world.tree.folder("data/vms/vm-001/share/workspace")
        #expect(throws: AviaryError.self) { try world.copy() }
        #expect(!world.tree.exists("\(world.build)/\(SessionCopy.folderName)"))
        #expect(world.tree.names("data/vms/vm-001/share/workspace").isEmpty)
    }
}
