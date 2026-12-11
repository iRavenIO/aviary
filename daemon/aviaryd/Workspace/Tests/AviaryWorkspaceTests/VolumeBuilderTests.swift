import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// The further folders of ruling L5, in a temporary world. Nothing here touches the real home
/// or the real data folder.
private struct VolumeWorld {
    let tree: TempTree
    let data: DataFolder
    let forbidden: ForbiddenFolders
    let run = RunID(generator: ULIDGenerator())
    let vm: VMID = "vm-001"

    init() throws {
        tree = try TempTree("volumes")
        try tree.folder("home/Projects/web")
        try tree.folder("home/Shared/lib")
        try tree.folder("home/Shared/docs")
        let home = URL(fileURLWithPath: tree.full("home"), isDirectory: true)
        data = try DataFolder.open(home: home, storageRoot: tree.full("data"))
        try tree.folder("data/vms/vm-001/share")
        try tree.folder("data/runs")
        try tree.folder("sys/inner")
        forbidden = ForbiddenFolders(
            homeFolder: tree.full("home"), configRoot: tree.full("home/.aviary"),
            dataFolder: tree.full("data"), systemFolders: [tree.full("sys")])
    }

    var projectPath: String { tree.full("home/Projects/web") }

    /// A builder that copies every file. The free space is a fixed value, not the real disk's.
    func builder(
        exclude: [String] = [], scanLimit: Int = ShareRoot.defaultScanLimit,
        maxCopyBytes: Int64 = CloneWalk.defaultMaxCopyBytes, free: UInt64? = .max,
        minimumFree: UInt64 = 0
    ) -> VolumeBuilder {
        VolumeBuilder(
            data: data, forbidden: forbidden, exclude: exclude, mode: .copyOnly,
            maxCopyBytes: maxCopyBytes, scanLimit: scanLimit, minimumFreeBytes: minimumFree,
            freeBytes: { _ in free })
    }

    /// Builds `paths` with `builder` and returns the refusal, or nil.
    func buildRefusal(_ paths: [String], _ builder: VolumeBuilder, copiedBytes: Int64 = 0)
        throws -> AviaryError?
    {
        let project = try project()
        defer { project.close() }
        let share = try share()
        defer { share.close() }
        do {
            _ = try builder.build(
                paths, project: project, projectMountPath: projectPath, share: share, run: run,
                copiedBytes: copiedBytes)
            return nil
        } catch let error as AviaryError {
            return error
        }
    }

    /// Nothing of a failed build is left: no staging folder, nothing in the share.
    func leftNothing() -> Bool {
        !exists("data/vms/vm-001/share/volumes")
            && !exists("data/runs/\(run.rawValue)/\(VolumeBuilder.stagingName)")
    }

    func project() throws -> ShareRoot {
        try ShareRoot.open(path: projectPath, forbidden: forbidden, kind: .project)
    }

    func share() throws -> ShareRoot {
        try ShareRoot.open(
            path: tree.full("data/vms/vm-001/share"), forbidden: forbidden, kind: .workspace)
    }

    /// The refusal of `paths`, or nil when they pass.
    func refusal(_ paths: [String], builder: VolumeBuilder? = nil) throws -> AviaryError? {
        let project = try project()
        defer { project.close() }
        do {
            let roots = try (builder ?? self.builder()).open(
                paths, project: project, projectMountPath: projectPath)
            for root in roots { root.close() }
            return nil
        } catch let error as AviaryError {
            return error
        }
    }

    func exists(_ relative: String) -> Bool {
        var st = stat()
        return lstat(tree.full(relative), &st) == 0
    }
}

@Suite struct VolumeBuilderTests {
    @Test func clonesEachFolderAndLeavesOutGitAndExclusions() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/lib/a.txt", "a\n")
        try w.tree.write("home/Shared/lib/sub/b.txt", "b\n")
        try w.tree.write("home/Shared/lib/.git/config", "[core]\n")
        try w.tree.write("home/Shared/lib/vendor/x/.git/HEAD", "ref\n")
        try w.tree.write("home/Shared/lib/secret.key", "k\n")
        try w.tree.write("home/Shared/lib/.env", "TOKEN=1\n")
        try w.tree.write("home/Shared/lib/node_modules/m.js", "m\n")
        try w.tree.write("home/Shared/docs/readme.md", "r\n")
        let lib = w.tree.full("home/Shared/lib")
        let docs = w.tree.full("home/Shared/docs")
        let before = w.tree.digest("home/Shared/lib")
        let project = try w.project()
        let share = try w.share()
        let volumes = try w.builder(exclude: ["*.key"]).build(
            [lib, docs], project: project, projectMountPath: w.projectPath, share: share,
            run: w.run)
        #expect(
            volumes == [
                RunVolume(subpath: "volumes/1", mountPath: lib),
                RunVolume(subpath: "volumes/2", mountPath: docs),
            ])
        let base = "data/vms/vm-001/share/volumes"
        #expect(w.exists("\(base)/1/a.txt"))
        #expect(w.exists("\(base)/1/sub/b.txt"))
        #expect(w.exists("\(base)/1/node_modules/m.js"))
        #expect(w.exists("\(base)/2/readme.md"))
        #expect(!w.exists("\(base)/1/.git"))
        #expect(!w.exists("\(base)/1/vendor/x/.git"))
        #expect(!w.exists("\(base)/1/secret.key"))
        #expect(!w.exists("\(base)/1/.env"))
        // No staging folder is left, and the Mac's folder is unchanged.
        #expect(!w.exists("data/runs/\(w.run.rawValue)/\(VolumeBuilder.stagingName)"))
        #expect(w.tree.digest("home/Shared/lib") == before)
    }

    @Test func noFolderDoesNothing() throws {
        let w = try VolumeWorld()
        let volumes = try w.builder().build(
            [], project: try w.project(), projectMountPath: w.projectPath, share: try w.share(),
            run: w.run)
        #expect(volumes.isEmpty)
        #expect(!w.exists("data/vms/vm-001/share/volumes"))
    }

    // MARK: Refusals (security negative tests)

    @Test func refusesAForbiddenRoot() throws {
        let w = try VolumeWorld()
        let error = try #require(try w.refusal([w.tree.full("sys/inner")]))
        #expect(error.code == .shareRefused)
        #expect(error.message.contains(w.tree.full("sys/inner")))
    }

    @Test func refusesTheDataFolderAndTheHome() throws {
        let w = try VolumeWorld()
        #expect(try w.refusal([w.tree.full("data")]) != nil)
        #expect(try w.refusal([w.tree.full("home")]) != nil)
    }

    @Test func refusesAFolderInsideTheProject() throws {
        let w = try VolumeWorld()
        try w.tree.folder("home/Projects/web/sub")
        let error = try #require(try w.refusal([w.tree.full("home/Projects/web/sub")]))
        #expect(error.message.contains("lies inside the project folder"))
    }

    @Test func refusesTheProjectAndAFolderHoldingIt() throws {
        let w = try VolumeWorld()
        let same = try #require(try w.refusal([w.projectPath]))
        #expect(same.message.contains("is the project folder"))
        let holds = try #require(try w.refusal([w.tree.full("home/Projects")]))
        #expect(holds.message.contains("holds the project folder"))
    }

    /// The identity check: a project reached under another name (a hard-to-see alias such as
    /// a second mount) is still caught. Here the text check is bypassed by giving the builder a
    /// project mount path that differs from the project's real path.
    @Test func overlapIsFoundByIdentityNotOnlyByText() throws {
        let w = try VolumeWorld()
        try w.tree.folder("home/Projects/web/inner")
        let project = try w.project()
        defer { project.close() }
        #expect(throws: AviaryError.self) {
            _ = try w.builder().open(
                [w.tree.full("home/Projects/web/inner")], project: project,
                projectMountPath: "/Users/elsewhere/web")
        }
        #expect(throws: AviaryError.self) {
            _ = try w.builder().open(
                [w.tree.full("home/Projects")], project: project,
                projectMountPath: "/Users/elsewhere/web")
        }
    }

    @Test func refusesTwoThatOverlap() throws {
        let w = try VolumeWorld()
        let lib = w.tree.full("home/Shared/lib")
        #expect(try w.refusal([lib, lib]) != nil)
        try w.tree.folder("home/Shared/lib/inner")
        #expect(try w.refusal([lib, w.tree.full("home/Shared/lib/inner")]) != nil)
        #expect(try w.refusal([w.tree.full("home/Shared/lib/inner"), lib]) != nil)
    }

    @Test func refusesAFileAndAMissingFolder() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/file.txt", "x")
        let file = try #require(try w.refusal([w.tree.full("home/Shared/file.txt")]))
        #expect(file.message.contains("not a folder"))
        let missing = try #require(try w.refusal([w.tree.full("home/Shared/none")]))
        #expect(missing.message.contains("does not exist"))
    }

    @Test func refusesALinkToAForbiddenRoot() throws {
        let w = try VolumeWorld()
        try w.tree.link("home/Shared/sys-link", to: w.tree.full("sys/inner"))
        let error = try #require(try w.refusal([w.tree.full("home/Shared/sys-link")]))
        #expect(error.message.contains("symbolic link"))
    }

    @Test func refusesAPathThroughALinkedParent() throws {
        let w = try VolumeWorld()
        try w.tree.link("home/alias", to: w.tree.full("home/Shared"))
        let error = try #require(try w.refusal([w.tree.full("home/alias/lib")]))
        #expect(error.message.contains("resolves to"))
        // Through a link into the project: refused as well.
        try w.tree.folder("home/Projects/web/inner")
        try w.tree.link("home/into", to: w.tree.full("home/Projects/web"))
        #expect(try w.refusal([w.tree.full("home/into/inner")]) != nil)
    }

    @Test func refusesTheGuestsRefusedMountRoots() throws {
        let w = try VolumeWorld()
        // Review L7: each is refused by the mount path rule itself, checked before the folder
        // is opened, so the reason names the root, not a missing folder.
        let cases = [
            "/usr/local/x": "overlaps /usr", "/etc/ssh": "overlaps /etc",
            "/home/agent/x": "overlaps /home/agent", "/mnt/share": "overlaps /mnt/share",
            "/tmp": "overlaps /tmp", "/tmp/x": "overlaps /tmp", "/var/run/x": "overlaps /var",
            "/var/folders/x": "overlaps /var", "/opt": "overlaps /opt",
            "/opt/homebrew/x": "overlaps /opt",
        ]
        for (path, why) in cases {
            let error = try #require(try w.refusal([path]), "\(path)")
            #expect(error.code == .shareRefused)
            #expect(
                error.message.contains("its path in the VM \(why)"), "\(path): \(error.message)")
        }
        let root = try #require(try w.refusal(["/"]))
        #expect(root.message.contains("not a clean absolute path"))
    }

    /// Review L2: a folder that is, lies inside or holds a folder of sign-in data of the
    /// (temporary) home folder is refused, in plain words.
    @Test func refusesCredentialFolders() throws {
        let w = try VolumeWorld()
        try w.tree.folder("home/.ssh/keys")
        try w.tree.folder("home/.config/gcloud")
        try w.tree.folder("home/.docker")
        for relative in ["home/.ssh", "home/.ssh/keys", "home/.config", "home/.docker"] {
            let error = try #require(try w.refusal([w.tree.full(relative)]), "\(relative)")
            #expect(error.message.contains("holds sign-in data"), "\(error.message)")
            #expect(error.message.contains("is not shared with a VM"))
        }
        // A folder beside them is fine.
        #expect(try w.refusal([w.tree.full("home/Shared/lib")]) == nil)
    }

    /// Review L2: `.config` is refused for `~/.config/gcloud` even when that does not exist.
    @Test func refusesAFolderThatWouldHoldCredentialsByPath() throws {
        let w = try VolumeWorld()
        try w.tree.folder("home/.config/other")
        let error = try #require(try w.refusal([w.tree.full("home/.config")]))
        #expect(error.message.contains("~/.config/gcloud"))
        #expect(try w.refusal([w.tree.full("home/.config/other")]) == nil)
    }

    /// Review L4: an identity chain that is empty or does not reach `/` refuses.
    @Test func anUncheckableChainRefuses() throws {
        let slash = FileIdentity(device: 1, inode: 2)
        let other = FileIdentity(device: 1, inode: 3)
        #expect(throws: AviaryError.self) {
            try VolumeBuilder.checked([], path: "/x", slash: slash)
        }
        #expect(throws: AviaryError.self) {
            try VolumeBuilder.checked([other], path: "/x", slash: slash)
        }
        #expect(throws: AviaryError.self) {
            try VolumeBuilder.checked([other, slash], path: "/x", slash: nil)
        }
        #expect(try VolumeBuilder.checked([other, slash], path: "/x", slash: slash).count == 2)
        #expect(throws: AviaryError.self) { try VolumeBuilder.checkedChain(-1, path: "/x") }
    }

    /// Review M2: the copies of two folders share one copy limit.
    @Test func twoFoldersShareOneCopyLimit() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/lib/a.bin", String(repeating: "a", count: 600))
        try w.tree.write("home/Shared/docs/b.bin", String(repeating: "b", count: 600))
        let paths = [w.tree.full("home/Shared/lib"), w.tree.full("home/Shared/docs")]
        let error = try #require(try w.buildRefusal(paths, w.builder(maxCopyBytes: 1000)))
        #expect(error.message.contains(paths[1]))
        #expect(error.message.contains("together may not pass"))
        #expect(w.leftNothing())
        // Each alone fits.
        #expect(try w.buildRefusal([paths[0]], w.builder(maxCopyBytes: 1000)) == nil)
    }

    /// Review M2: what the workspace copied counts against the same limit.
    @Test func theWorkspacesCopyCountsAgainstTheLimit() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/lib/a.bin", String(repeating: "a", count: 600))
        let paths = [w.tree.full("home/Shared/lib")]
        let error = try #require(
            try w.buildRefusal(paths, w.builder(maxCopyBytes: 1000), copiedBytes: 500))
        #expect(error.message.contains("together may not pass"))
        #expect(w.leftNothing())
    }

    /// Review M2, ADR 0007: the free space is checked before each folder and before its copy.
    @Test func refusesWhenTheDiskWouldBeTooFull() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/lib/a.bin", String(repeating: "a", count: 600))
        let paths = [w.tree.full("home/Shared/lib")]
        // Below the minimum before anything is copied.
        let low = try #require(
            try w.buildRefusal(paths, w.builder(free: 999, minimumFree: 1000)))
        #expect(low.code == .capacity)
        #expect(low.message.contains(paths[0]) && low.message.contains("free on the disk"))
        #expect(w.leftNothing())
        // Above the minimum, but not with the copy added.
        let copy = try #require(
            try w.buildRefusal(paths, w.builder(free: 1100, minimumFree: 1000)))
        #expect(copy.code == .capacity)
        #expect(w.leftNothing())
        // Free space that can't be read refuses.
        #expect(try w.buildRefusal(paths, w.builder(free: nil)) != nil)
        #expect(w.leftNothing())
        // Enough room passes.
        #expect(try w.buildRefusal(paths, w.builder(free: 2000, minimumFree: 1000)) == nil)
    }

    /// Review L5: `.git` is left out by the walk, so its history counts against no limit.
    @Test func gitHistoryDoesNotCountAgainstTheCopyLimit() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/lib/a.bin", String(repeating: "a", count: 100))
        try w.tree.write("home/Shared/lib/.git/pack", String(repeating: "p", count: 900))
        let paths = [w.tree.full("home/Shared/lib")]
        #expect(try w.buildRefusal(paths, w.builder(maxCopyBytes: 500)) == nil)
        #expect(!w.exists("data/vms/vm-001/share/volumes/1/.git"))
    }

    /// Review L7: a folder swapped for a link after it was opened is not copied.
    @Test func aSwapAfterOpenIsRefused() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/lib/a.txt", "a")
        try w.tree.write("home/Other/secret.txt", "s")
        let lib = w.tree.full("home/Shared/lib")
        let moved = w.tree.full("home/Shared/moved")
        let other = w.tree.full("home/Other")
        var builder = w.builder()
        builder.afterOpen = {
            try FileManager.default.moveItem(atPath: lib, toPath: moved)
            guard symlink(other, lib) == 0 else { throw POSIXError(.EIO) }
        }
        let error = try #require(try w.buildRefusal([lib], builder))
        #expect(error.message.contains(lib))
        #expect(w.leftNothing())
    }

    /// Review L7: `.GIT` and a `.git` file go, special files are skipped and inner links stay
    /// links.
    @Test func gitInAnyCaseSpecialFilesAndLinks() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/lib/a.txt", "a")
        try w.tree.write("home/Shared/lib/.GIT/config", "c")
        try w.tree.write("home/Shared/lib/sub/.git", "gitdir: ../x\n")
        try w.tree.link("home/Shared/lib/up", to: "../docs")
        #expect(mkfifo(w.tree.full("home/Shared/lib/pipe"), 0o600) == 0)
        let error = try w.buildRefusal([w.tree.full("home/Shared/lib")], w.builder())
        #expect(error == nil)
        let base = "data/vms/vm-001/share/volumes/1"
        #expect(w.exists("\(base)/a.txt"))
        #expect(!w.exists("\(base)/.GIT"))
        #expect(!w.exists("\(base)/sub/.git"))
        #expect(!w.exists("\(base)/pipe"))
        var buffer = [CChar](repeating: 0, count: 256)
        let length = readlink(w.tree.full("\(base)/up"), &buffer, 255)
        #expect(length > 0 && String(cString: buffer) == "../docs")
    }

    @Test func refusesAPathThatIsNotClean() throws {
        let w = try VolumeWorld()
        let lib = w.tree.full("home/Shared/lib")
        for path in ["relative/lib", lib + "/", lib + "/.", lib + "/../lib", lib + "//x"] {
            #expect(try w.refusal([path]) != nil, "\(path)")
        }
    }

    @Test func refusesNineFolders() throws {
        let w = try VolumeWorld()
        var paths: [String] = []
        for index in 1...9 {
            try w.tree.folder("home/Many/\(index)")
            paths.append(w.tree.full("home/Many/\(index)"))
        }
        #expect(try w.refusal(paths) != nil)
        #expect(try w.refusal(Array(paths.prefix(8))) == nil)
    }

    @Test func refusesAFolderOverTheScanLimit() throws {
        let w = try VolumeWorld()
        for index in 0..<5 { try w.tree.write("home/Shared/lib/f\(index)", "x") }
        let error = try #require(
            try w.refusal([w.tree.full("home/Shared/lib")], builder: w.builder(scanLimit: 3)))
        #expect(error.message.contains("more than 3 entries"))
    }

    /// A refusal of the second folder leaves nothing: no staging folder, nothing in the share.
    @Test func aFailedBuildLeavesNothingBehind() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/lib/a.txt", "a")
        try w.tree.folder("home/Projects/web/inner")
        let project = try w.project()
        let share = try w.share()
        #expect(throws: AviaryError.self) {
            _ = try w.builder().build(
                [w.tree.full("home/Shared/lib"), w.tree.full("home/Projects/web/inner")],
                project: project, projectMountPath: w.projectPath, share: share, run: w.run)
        }
        #expect(!w.exists("data/vms/vm-001/share/volumes"))
        #expect(!w.exists("data/runs/\(w.run.rawValue)/\(VolumeBuilder.stagingName)"))
    }

    /// A failure during the copy (the copy limit) also removes the staging folder.
    @Test func aFailedCopyLeavesNothingBehind() throws {
        let w = try VolumeWorld()
        try w.tree.write("home/Shared/lib/a.txt", String(repeating: "a", count: 4096))
        let builder = VolumeBuilder(
            data: w.data, forbidden: w.forbidden, mode: .copyOnly, maxCopyBytes: 10)
        #expect(throws: AviaryError.self) {
            _ = try builder.build(
                [w.tree.full("home/Shared/lib")], project: try w.project(),
                projectMountPath: w.projectPath, share: try w.share(), run: w.run)
        }
        #expect(!w.exists("data/vms/vm-001/share/volumes"))
        #expect(!w.exists("data/runs/\(w.run.rawValue)/\(VolumeBuilder.stagingName)"))
    }

    /// Next version plan, E5: each volume's Mac root and copy root, in order.
    @Test func placementsNameTheMacRootAndTheCopyRootOfEachVolume() {
        let share = URL(fileURLWithPath: "/data/vms/vm-001/share", isDirectory: true)
        let volumes = [
            RunVolume(subpath: "volumes/1", mountPath: "/Users/dev/lib"),
            RunVolume(subpath: "volumes/2", mountPath: "/Volumes/data/ref"),
        ]
        let places = VolumeBuilder.placements(of: volumes, share: share)
        #expect(places.map(\.mac) == ["/Users/dev/lib", "/Volumes/data/ref"])
        #expect(
            places.map(\.copy.path) == [
                "/data/vms/vm-001/share/volumes/1", "/data/vms/vm-001/share/volumes/2",
            ])
    }
}
