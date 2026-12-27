import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// A temporary world: home, configuration folder, data folder and a system folder, all under
/// one resolved temporary folder. Nothing here touches the real home.
private struct World {
    let base: String
    let home: String
    let config: String
    let data: String
    let system: String
    let project: String
    let forbidden: ForbiddenFolders

    init() throws {
        let raw = NSTemporaryDirectory() + "aviary-share-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        base = ShareRoot.realPath(raw)!
        home = base + "/home"
        config = home + "/.aviary"
        data = base + "/data"
        system = base + "/sys"
        project = home + "/Projects/web"
        for folder in [home, config, data, system, project, system + "/inner"] {
            try FileManager.default.createDirectory(
                atPath: folder, withIntermediateDirectories: true)
        }
        forbidden = ForbiddenFolders(
            homeFolder: home, configRoot: config, dataFolder: data, systemFolders: [system])
    }

    func link(_ at: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: at, withDestinationPath: target)
    }

    func make(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

/// The refusal text of `open`, or `nil` when it opened.
private func refusal(
    _ path: String, _ world: World, kind: ShareRoot.Kind = .project, limit: Int = 200_000
) -> String? {
    do {
        let root = try ShareRoot.open(
            path: path, forbidden: world.forbidden, kind: kind, scanLimit: limit)
        root.close()
        return nil
    } catch let error as AviaryError {
        #expect(error.code == .shareRefused)
        return error.message
    } catch {
        Issue.record("not an AviaryError: \(error)")
        return "other"
    }
}

@Suite struct ShareRootTests {
    @Test func normalProjectOpensAndExposesIdentity() throws {
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        defer { root.close() }
        var st = stat()
        #expect(stat(w.project, &st) == 0)
        #expect(root.device == st.st_dev)
        #expect(root.inode == st.st_ino)
        #expect(root.url.path == w.project)
        var held = stat()
        #expect(fstat(root.descriptor, &held) == 0)
        #expect(held.st_ino == st.st_ino)
        try root.verify()
        root.close()
        #expect(root.descriptor == -1)
    }

    @Test func specSystemFoldersAreTheDefault() {
        #expect(
            ForbiddenFolders.specSystemFolders == [
                "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/private/var",
            ])
        #expect(
            ForbiddenFolders(homeFolder: "/h", configRoot: "/c", dataFolder: "/d").systemFolders
                == ForbiddenFolders.specSystemFolders)
    }

    // MARK: Each refusal with its rule

    @Test func rootFolderRefused() throws {
        let w = try World()
        defer { w.remove() }
        #expect(refusal("/", w)?.contains("is the root folder") == true)
        #expect(refusal("//", w)?.contains("is the root folder") == true)
    }

    @Test func volumesFolderRefused() throws {
        let w = try World()
        defer { w.remove() }
        guard FileManager.default.fileExists(atPath: "/Volumes") else { return }
        #expect(refusal("/Volumes", w)?.contains("/Volumes") == true)
    }

    @Test func rootOfAVolumeRefused() throws {
        let w = try World()
        defer { w.remove() }
        // The Data volume is a real mount point whose parent is on another device.
        // /System/Volumes/Data shares its parent's device, so use another mounted volume.
        let candidates = [
            "/System/Volumes/VM", "/System/Volumes/Preboot", "/System/Volumes/Update",
        ]
        guard let mount = candidates.first(where: { FileManager.default.fileExists(atPath: $0) })
        else { return }
        let none = ForbiddenFolders(
            homeFolder: w.home, configRoot: w.config, dataFolder: w.data, systemFolders: [])
        do {
            _ = try ShareRoot.open(path: mount, forbidden: none)
            Issue.record("a volume root was accepted")
        } catch let error as AviaryError {
            #expect(error.code == .shareRefused)
            #expect(error.message.contains("root of a volume"))
        }
    }

    @Test func systemFolderAndBelowRefused() throws {
        let w = try World()
        defer { w.remove() }
        #expect(refusal(w.system, w)?.contains("is the system folder") == true)
        #expect(refusal(w.system + "/inner", w)?.contains("is in the system folder") == true)
        // A link inside the system folder to a safe place is no way round it.
        try w.link(w.system + "/door", to: w.project)
        #expect(refusal(w.system + "/door", w)?.contains("symbolic link") == true)
    }

    @Test func realSpecSystemFoldersRefused() throws {
        let w = try World()
        defer { w.remove() }
        let spec = ForbiddenFolders(
            homeFolder: w.home, configRoot: w.config, dataFolder: w.data)
        for folder in ["/System", "/usr", "/Library", "/Applications", "/bin", "/sbin"]
        where FileManager.default.fileExists(atPath: folder) {
            do {
                _ = try ShareRoot.open(path: folder, forbidden: spec)
                Issue.record("\(folder) was accepted")
            } catch let error as AviaryError {
                #expect(error.code == .shareRefused)
            }
        }
        // /private/var holds the real temporary folder, so a temporary project is refused.
        do {
            _ = try ShareRoot.open(path: w.project, forbidden: spec)
            Issue.record("a folder under /private/var was accepted")
        } catch let error as AviaryError {
            #expect(error.message.contains("system folder /private/var"))
        }
    }

    @Test func homeFolderRefused() throws {
        let w = try World()
        defer { w.remove() }
        #expect(refusal(w.home, w)?.contains("is the home folder") == true)
        #expect(refusal(w.home + "/", w)?.contains("is the home folder") == true)
    }

    @Test func ancestorOfHomeRefused() throws {
        let w = try World()
        defer { w.remove() }
        #expect(refusal(w.base, w)?.contains("contains the home folder") == true)
    }

    @Test func homeReachedThroughAParentLinkRefused() throws {
        let w = try World()
        defer { w.remove() }
        try w.link(w.base + "/up", to: w.base)
        // Different text, same folder: the identity decides.
        #expect(refusal(w.base + "/up/home", w)?.contains("is the home folder") == true)
        #expect(refusal(w.base + "/up/home/Projects/../", w) != nil)
    }

    @Test func symbolicLinkToHomeRefused() throws {
        let w = try World()
        defer { w.remove() }
        try w.link(w.base + "/shortcut", to: w.home)
        let text = refusal(w.base + "/shortcut", w)
        #expect(text?.contains("symbolic link") == true)
        #expect(text?.contains(w.home) == true)
    }

    @Test func symbolicLinkToAnOrdinaryFolderRefused() throws {
        let w = try World()
        defer { w.remove() }
        try w.link(w.base + "/alias", to: w.project)
        #expect(refusal(w.base + "/alias", w)?.contains("symbolic link") == true)
    }

    @Test func parentOfConfigRootRefused() throws {
        let w = try World()
        defer { w.remove() }
        let elsewhere = ForbiddenFolders(
            homeFolder: w.home, configRoot: w.base + "/cfgparent/.aviary", dataFolder: w.data,
            systemFolders: [w.system])
        try w.make(w.base + "/cfgparent/.aviary")
        do {
            _ = try ShareRoot.open(path: w.base + "/cfgparent", forbidden: elsewhere)
            Issue.record("a parent of the configuration folder was accepted")
        } catch let error as AviaryError {
            #expect(error.message.contains("contains the configuration folder"))
        }
    }

    @Test func configFolderAndInsideRefused() throws {
        let w = try World()
        defer { w.remove() }
        try w.make(w.config + "/policy/deep")
        #expect(refusal(w.config, w)?.contains("is the configuration folder") == true)
        #expect(
            refusal(w.config + "/policy/deep", w)?.contains("inside the configuration folder")
                == true)
    }

    @Test func dataFolderInsideAndContainingRefused() throws {
        let w = try World()
        defer { w.remove() }
        try w.make(w.data + "/vms/vm1/share/workspace")
        #expect(refusal(w.data, w)?.contains("is the data folder") == true)
        // A project inside the data folder is refused.
        #expect(
            refusal(w.data + "/vms/vm1/share/workspace", w)?.contains("inside the data folder")
                == true)
        // A folder that contains the data folder.
        let nested = ForbiddenFolders(
            homeFolder: w.home, configRoot: w.config, dataFolder: w.base + "/outer/data",
            systemFolders: [w.system])
        try w.make(w.base + "/outer/data")
        do {
            _ = try ShareRoot.open(path: w.base + "/outer", forbidden: nested)
            Issue.record("a parent of the data folder was accepted")
        } catch let error as AviaryError {
            #expect(error.message.contains("contains the data folder"))
        }
    }

    @Test func workspaceInsideDataFolderAllowed() throws {
        let w = try World()
        defer { w.remove() }
        let workspace = w.data + "/vms/vm1/share/workspace"
        try w.make(workspace)
        #expect(refusal(workspace, w, kind: .workspace) == nil)
        // The allowance is for inside the data folder only.
        #expect(refusal(w.data, w, kind: .workspace)?.contains("is the data folder") == true)
        #expect(refusal(w.base, w, kind: .workspace)?.contains("contains") == true)
        #expect(refusal(w.config, w, kind: .workspace) != nil)
    }

    @Test func workspaceInsideConfigFolderStillRefused() throws {
        let w = try World()
        defer { w.remove() }
        try w.make(w.config + "/ws")
        #expect(
            refusal(w.config + "/ws", w, kind: .workspace)?.contains(
                "inside the configuration folder") == true)
    }

    // MARK: Folders and paths that are not folders

    @Test func badPathsRefused() throws {
        let w = try World()
        defer { w.remove() }
        #expect(refusal("relative/dir", w)?.contains("not an absolute path") == true)
        #expect(refusal("", w) != nil)
        #expect(refusal(w.project + "/missing", w)?.contains("does not exist") == true)
        #expect(refusal(w.project + "/..", w)?.contains("does not name a folder") == true)
        #expect(refusal(w.project + "/.", w)?.contains("does not name a folder") == true)
        let file = w.project + "/file.txt"
        FileManager.default.createFile(atPath: file, contents: Data("x".utf8))
        #expect(refusal(file, w)?.contains("not a folder") == true)
    }

    // MARK: Identity below the root, links not followed

    @Test func configReachedByALinkInsideTheProjectRefused() throws {
        // ~/.aviary is a link into the project: the project contains the configuration folder.
        let w = try World()
        defer { w.remove() }
        try FileManager.default.removeItem(atPath: w.config)
        try w.make(w.project + "/hidden/cfg")
        try w.link(w.config, to: w.project + "/hidden/cfg")
        let text = refusal(w.project, w)
        #expect(text?.contains("contains the configuration folder") == true)
    }

    @Test func dataFolderLinkedIntoTheProjectRefused() throws {
        let w = try World()
        defer { w.remove() }
        try FileManager.default.removeItem(atPath: w.data)
        try w.make(w.project + "/store")
        try w.link(w.data, to: w.project + "/store")
        #expect(refusal(w.project, w)?.contains("data folder") == true)
    }

    @Test func homeBelowTheRootRefused() throws {
        // The home folder is a link to a folder inside the root: the root contains it.
        let w = try World()
        defer { w.remove() }
        let big = w.base + "/big"
        try w.make(big + "/realhome")
        let moved = ForbiddenFolders(
            homeFolder: w.base + "/homelink", configRoot: w.config, dataFolder: w.data,
            systemFolders: [w.system])
        try w.link(w.base + "/homelink", to: big + "/realhome")
        do {
            _ = try ShareRoot.open(path: big, forbidden: moved)
            Issue.record("a folder containing the home folder was accepted")
        } catch let error as AviaryError {
            #expect(error.message.contains("contains the home folder"))
        }
    }

    @Test func linksInsideTheProjectAreNotFollowed() throws {
        let w = try World()
        defer { w.remove() }
        try w.link(w.project + "/to-config", to: w.config)
        try w.link(w.project + "/to-home", to: w.home)
        try w.link(w.project + "/to-etc", to: "/etc")
        try w.link(w.project + "/loop", to: w.project)
        #expect(refusal(w.project, w) == nil)
    }

    @Test func mountPointBelowTheRootRefused() throws {
        let w = try World()
        defer { w.remove() }
        // /System/Volumes holds the Data volume's mount point.
        guard FileManager.default.fileExists(atPath: "/System/Volumes/Data") else { return }
        let none = ForbiddenFolders(
            homeFolder: w.home, configRoot: w.config, dataFolder: w.data, systemFolders: [])
        do {
            _ = try ShareRoot.open(path: "/System/Volumes", forbidden: none)
            Issue.record("a root with a mount point was accepted")
        } catch let error as AviaryError {
            #expect(error.code == .shareRefused)
            #expect(error.message.contains("contains a mount point"))
        }
    }

    @Test func scanStopsAtTheLimitAndSaysSo() throws {
        let w = try World()
        defer { w.remove() }
        for index in 0..<10 {
            FileManager.default.createFile(
                atPath: w.project + "/f\(index)", contents: Data())
        }
        let text = refusal(w.project, w, limit: 5)
        #expect(text?.contains("more than 5 files and folders") == true)
        #expect(text?.contains("Choose the folder of one project inside it.") == true)
        #expect(refusal(w.project, w, limit: 10) == nil)
    }

    @Test func scanCountsEntriesInSubfolders() throws {
        let w = try World()
        defer { w.remove() }
        try w.make(w.project + "/a/b/c")
        for index in 0..<8 {
            FileManager.default.createFile(
                atPath: w.project + "/a/b/c/f\(index)", contents: Data())
        }
        #expect(refusal(w.project, w, limit: 5)?.contains("more than 5 files and folders") == true)
    }

    @Test func tooDeepTreeRefused() throws {
        let w = try World()
        defer { w.remove() }
        try w.make(w.project + "/a/b/c/d")
        do {
            let root = try ShareRoot.open(
                path: w.project, forbidden: w.forbidden, maxDepth: 2)
            root.close()
            Issue.record("a too deep tree was accepted")
        } catch let error as AviaryError {
            #expect(error.code == .shareRefused)
            #expect(error.message.contains("nested deeper than 2"))
        }
        let ok = try ShareRoot.open(path: w.project, forbidden: w.forbidden, maxDepth: 4)
        ok.close()
    }

    // A deep tree is walked with a loop: 95 levels pass and 105 are refused, with no crash.
    @Test func aDeepTreeIsScannedWithoutUsingTheStack() throws {
        let w = try World()
        defer { w.remove() }
        try w.make(w.project + String(repeating: "/d", count: 95))
        let ok = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        ok.close()
        try w.make(w.project + String(repeating: "/d", count: 105))
        #expect(refusal(w.project, w)?.contains("nested deeper than 100") == true)
    }

    // MARK: Swap between open and verify

    @Test func verifyPassesWhenNothingChanged() throws {
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        defer { root.close() }
        try root.verify()
        try root.verify()
    }

    private func expectVerifyRefused(_ root: ShareRoot, _ needle: String) {
        do {
            try root.verify()
            Issue.record("verify accepted a changed root")
        } catch let error as AviaryError {
            #expect(error.code == .shareRefused)
            #expect(error.message.contains(needle), "\(error.message)")
        } catch {
            Issue.record("not an AviaryError: \(error)")
        }
    }

    @Test func rootSwappedForALinkToHomeRefused() throws {
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        defer { root.close() }
        try FileManager.default.moveItem(atPath: w.project, toPath: w.project + ".moved")
        try w.link(w.project, to: w.home)
        expectVerifyRefused(root, "symbolic link")
    }

    @Test func rootSwappedForALinkToTheSameFolderRefused() throws {
        // Even a link back to the very same folder is refused: the path is now a link.
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        defer { root.close() }
        try FileManager.default.moveItem(atPath: w.project, toPath: w.project + ".moved")
        try w.link(w.project, to: w.project + ".moved")
        expectVerifyRefused(root, "symbolic link")
    }

    @Test func rootSwappedForAnotherFolderRefused() throws {
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        defer { root.close() }
        try FileManager.default.moveItem(atPath: w.project, toPath: w.project + ".moved")
        try w.make(w.project)
        expectVerifyRefused(root, "device or inode")
    }

    @Test func parentSwappedForALinkRefused() throws {
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        defer { root.close() }
        let parent = w.home + "/Projects"
        try FileManager.default.moveItem(atPath: parent, toPath: w.base + "/Projects.moved")
        try w.make(w.base + "/decoy/web")
        try w.link(parent, to: w.base + "/decoy")
        expectVerifyRefused(root, "no longer leads")
    }

    @Test func rootRemovedRefused() throws {
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        defer { root.close() }
        try FileManager.default.removeItem(atPath: w.project)
        expectVerifyRefused(root, "no longer leads")
    }

    @Test func rootRenamedAwayRefused() throws {
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        defer { root.close() }
        try FileManager.default.moveItem(atPath: w.project, toPath: w.project + ".moved")
        expectVerifyRefused(root, "no longer leads")
    }

    @Test func configLinkedIntoTheRootAfterOpenRefused() throws {
        // The share-root case as a race: ~/.aviary becomes a link into the project after open.
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        defer { root.close() }
        try FileManager.default.removeItem(atPath: w.config)
        try w.make(w.project + "/sneaky")
        try w.link(w.config, to: w.project + "/sneaky")
        // The root now contains the configuration folder: refused by identity.
        expectVerifyRefused(root, "contains the configuration folder")
    }

    @Test func verifyAfterCloseRefused() throws {
        let w = try World()
        defer { w.remove() }
        let root = try ShareRoot.open(path: w.project, forbidden: w.forbidden)
        root.close()
        expectVerifyRefused(root, "closed")
    }

    @Test func sensitiveHomeFoldersAreRefusedAsDirectRoots() throws {
        let w = try World()
        defer { w.remove() }
        for folder in [
            ".ssh", ".gnupg", ".aws", ".config", ".aviary", ".local", ".SSH", "Library", "bin",
        ] {
            try w.make(w.home + "/" + folder + "/inner/deep")
            #expect(
                w.forbidden.sensitiveFolder(forDirectRoot: w.home + "/" + folder) != nil,
                "\(folder)")
            #expect(
                w.forbidden.sensitiveFolder(forDirectRoot: w.home + "/" + folder + "/inner/deep")
                    != nil, "\(folder) inside")
        }
        #expect(w.forbidden.sensitiveFolder(forDirectRoot: w.project) == nil)
        try w.make(w.home + "/code/library")
        #expect(w.forbidden.sensitiveFolder(forDirectRoot: w.home + "/code/library") == nil)
        // Only ~/Library/Caches and ~/Library/Developer may hold a Direct root.
        for allowed in ["Library/Caches/p", "Library/Developer/p"] {
            try w.make(w.home + "/" + allowed)
            #expect(w.forbidden.sensitiveFolder(forDirectRoot: w.home + "/" + allowed) == nil)
        }
        for refused in ["Library/Keychains/p", "Library/Application Support/p", "Library/Caches"] {
            try w.make(w.home + "/" + refused)
            #expect(w.forbidden.sensitiveFolder(forDirectRoot: w.home + "/" + refused) != nil)
        }
        let root = try ShareRoot.open(path: w.home + "/.ssh/inner", forbidden: w.forbidden)
        defer { root.close() }
        #expect(root.sensitiveHomeFolder == "~/.ssh")
    }
}
