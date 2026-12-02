import AviaryKit
import AviaryStorage
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

/// A temporary world: home, data folder, a project and a VM's share folder. Nothing here
/// touches the real home or the real data folder.
private struct World {
    let tree: TempTree
    let data: DataFolder
    let forbidden: ForbiddenFolders
    let run = RunID(generator: ULIDGenerator())
    let vm: VMID = "vm-001"

    init() throws {
        tree = try TempTree("builder")
        try tree.folder("home/Projects/web")
        let home = URL(fileURLWithPath: tree.full("home"), isDirectory: true)
        data = try DataFolder.open(home: home, storageRoot: tree.full("data"))
        try tree.folder("data/vms/vm-001/share")
        try tree.folder("sys")
        forbidden = ForbiddenFolders(
            homeFolder: tree.full("home"), configRoot: tree.full("home/.aviary"),
            dataFolder: tree.full("data"), systemFolders: [tree.full("sys")])
    }

    var projectPath: String { tree.full("home/Projects/web") }

    func fillProject() throws {
        try tree.write("home/Projects/web/README.md", "hello\n")
        try tree.write("home/Projects/web/src/main.swift", "print(1)\n")
        try tree.write("home/Projects/web/.env", "TOKEN=secret\n")
        try tree.write("home/Projects/web/.env.example", "TOKEN=\n")
        try tree.write("home/Projects/web/certs/site.pem", "pem")
        try tree.write("home/Projects/web/.npmrc", "//r/:_authToken=abc\n")
        try tree.write("home/Projects/web/node_modules/pkg/index.js", "module")
        try tree.write("home/Projects/web/packages/a/node_modules/x/y.js", "module")
        try tree.link("home/Projects/web/keys", to: "/Users/someone/.ssh")
        try tree.write(
            "home/Projects/web/.git/config",
            "[core]\n\tfsmonitor = evil\n[remote \"o\"]\n\turl = https://me:pw@h/r.git\n")
        try tree.write("home/Projects/web/.git/hooks/pre-commit", "#!/bin/sh\n", mode: 0o755)
        try tree.write("home/Projects/web/.git/HEAD", "ref: refs/heads/main\n")
    }

    func openProject() throws -> ShareRoot {
        try ShareRoot.open(path: projectPath, forbidden: forbidden, kind: .project)
    }

    func openShare() throws -> ShareRoot {
        try ShareRoot.open(
            path: tree.full("data/vms/vm-001/share"), forbidden: forbidden, kind: .workspace)
    }

    func builder(
        mode: CloneWalk.Mode = .automatic, maxEntries: Int = CloneWalk.defaultMaxEntries,
        exclude: [String] = []
    ) -> WorkspaceBuilder {
        WorkspaceBuilder(data: data, exclude: exclude, mode: mode, maxEntries: maxEntries)
    }
}

@Suite struct WorkspaceBuilderTests {
    @Test func buildsTheWorkspaceAndLeavesTheProjectUnchanged() throws {
        let world = try World()
        try world.fillProject()
        let before = world.tree.digest("home/Projects/web")
        let outcome = try world.builder().build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        #expect(world.tree.digest("home/Projects/web") == before)

        let workspace = "data/vms/vm-001/share/workspace"
        #expect(world.tree.read("\(workspace)/README.md") == "hello\n")
        #expect(world.tree.read("\(workspace)/src/main.swift") == "print(1)\n")
        #expect(world.tree.read("\(workspace)/.env.example") == "TOKEN=\n")
        for gone in [".env", "certs/site.pem", ".npmrc", "node_modules", "packages/a/node_modules"]
        {
            #expect(!world.tree.exists("\(workspace)/\(gone)"), "\(gone)")
        }
        #expect(world.tree.isLink("\(workspace)/keys"))
        #expect(world.tree.linkTarget("\(workspace)/keys") == "/Users/someone/.ssh")
        #expect(outcome.excluded.map(\.path) == [".env", ".npmrc", "certs/site.pem"])
        #expect(outcome.workspace.skippedVMLocal.count == 0)
        #expect(
            outcome.baseline.skippedVMLocal.sorted() == ["node_modules", "packages/a/node_modules"])
        #expect(outcome.banner.contains("dependency folders start empty each run"))

        let config = try #require(world.tree.read("\(workspace)/.git/config"))
        #expect(!config.contains("evil") && !config.contains("pw@"))
        #expect(world.tree.names("\(workspace)/.git/hooks").isEmpty)
        #expect(world.tree.read("\(workspace)/.git/HEAD") == "ref: refs/heads/main\n")

        // The baseline stays in the run folder, without dependency folders, and staging is gone.
        let runFolder = "data/runs/\(world.run.rawValue)"
        #expect(world.tree.exists("\(runFolder)/baseline/.env"))
        #expect(!world.tree.exists("\(runFolder)/baseline/node_modules"))
        #expect(!world.tree.exists("\(runFolder)/staging"))
    }

    @Test func extraExcludePatternsApply() throws {
        let world = try World()
        try world.fillProject()
        _ = try world.builder(exclude: ["README.md"]).build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        #expect(!world.tree.exists("data/vms/vm-001/share/workspace/README.md"))
    }

    @Test func copyModeBuildsTheSameWorkspace() throws {
        let world = try World()
        try world.fillProject()
        let outcome = try world.builder(mode: .copyOnly).build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        #expect(outcome.workspace.copied)
        #expect(world.tree.read("data/vms/vm-001/share/workspace/src/main.swift") == "print(1)\n")
        #expect(!world.tree.exists("data/vms/vm-001/share/workspace/.env"))
    }

    @Test func gitAsAFileGivesNoGitDataAndTheBannerSaysSo() throws {
        let world = try World()
        try world.tree.write("home/Projects/web/.git", "gitdir: /elsewhere\n")
        try world.tree.write("home/Projects/web/a", "x")
        let outcome = try world.builder().build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        #expect(!world.tree.exists("data/vms/vm-001/share/workspace/.git"))
        #expect(outcome.banner.contains("no git data in the workspace (.git is a file)"))
    }

    // MARK: Negative tests

    @Test func aFailureHalfwayLeavesNothingInTheShare() throws {
        let world = try World()
        try world.fillProject()
        let share = try world.openShare()
        #expect(throws: AviaryError.self) {
            _ = try world.builder(maxEntries: 8).build(
                project: try world.openProject(), share: share, run: world.run, vm: world.vm)
        }
        #expect(world.tree.names("data/vms/vm-001/share").isEmpty)
        let runFolder = "data/runs/\(world.run.rawValue)"
        #expect(!world.tree.exists("\(runFolder)/staging"))
        #expect(!world.tree.exists("\(runFolder)/baseline"))
    }

    @Test func anUnreadableFileFailsTheBuildAndLeavesNothingInTheShare() throws {
        let world = try World()
        try world.fillProject()
        try world.tree.write("home/Projects/web/zz-locked", "x", mode: 0o000)
        #expect(throws: AviaryError.self) {
            _ = try world.builder().build(
                project: try world.openProject(), share: try world.openShare(), run: world.run,
                vm: world.vm)
        }
        #expect(world.tree.names("data/vms/vm-001/share").isEmpty)
        let runFolder = "data/runs/\(world.run.rawValue)"
        #expect(!world.tree.exists("\(runFolder)/staging"))
        #expect(!world.tree.exists("\(runFolder)/baseline"))
    }

    @Test func aProjectReplacedByALinkAfterTheCheckIsRefused() throws {
        let world = try World()
        try world.fillProject()
        let project = try world.openProject()
        let other = try TempTree("other")
        try other.write("stolen", "x")
        try FileManager.default.moveItem(
            atPath: world.projectPath, toPath: world.tree.full("home/Projects/moved"))
        try FileManager.default.createSymbolicLink(
            atPath: world.projectPath, withDestinationPath: other.path)
        #expect(throws: AviaryError.self) {
            _ = try world.builder().build(
                project: project, share: try world.openShare(), run: world.run, vm: world.vm)
        }
        #expect(world.tree.names("data/vms/vm-001/share").isEmpty)
        #expect(other.read("stolen") == "x")
    }

    @Test func aShareFolderOfAnotherVMIsRefused() throws {
        let world = try World()
        try world.fillProject()
        try world.tree.folder("data/vms/vm-002/share")
        let wrong = try ShareRoot.open(
            path: world.tree.full("data/vms/vm-002/share"), forbidden: world.forbidden,
            kind: .workspace)
        #expect(throws: AviaryError.self) {
            _ = try world.builder().build(
                project: try world.openProject(), share: wrong, run: world.run, vm: world.vm)
        }
        #expect(world.tree.names("data/vms/vm-002/share").isEmpty)
    }

    @Test func aWorkspaceAlreadyInTheShareIsNeverReplaced() throws {
        let world = try World()
        try world.fillProject()
        try world.tree.write("data/vms/vm-001/share/workspace/mine", "keep")
        let other = RunID(generator: ULIDGenerator())
        #expect(throws: AviaryError.self) {
            _ = try world.builder().build(
                project: try world.openProject(), share: try world.openShare(), run: other,
                vm: world.vm)
        }
        #expect(world.tree.read("data/vms/vm-001/share/workspace/mine") == "keep")
        #expect(!world.tree.exists("data/runs/\(other.rawValue)/staging"))
    }

    @Test func aRunFolderThatHasABaselineIsRefused() throws {
        let world = try World()
        try world.tree.folder("data/runs/\(world.run.rawValue)/baseline")
        #expect(throws: AviaryError.self) {
            _ = try world.builder().build(
                project: try world.openProject(), share: try world.openShare(), run: world.run,
                vm: world.vm)
        }
    }

    @Test func aProjectRootOfTheWrongKindIsRefused() throws {
        let world = try World()
        let share = try world.openShare()
        #expect(throws: AviaryError.self) {
            _ = try world.builder().build(
                project: share, share: share, run: world.run, vm: world.vm)
        }
    }

    // MARK: finish

    @Test func finishMovesTheWorkspaceToTheRunFolder() throws {
        let world = try World()
        try world.fillProject()
        _ = try world.builder().build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        try world.tree.write("data/vms/vm-001/share/workspace/new-from-agent", "made in the VM")
        let url = try world.builder().finish(run: world.run, vm: world.vm)
        #expect(url.path == world.data.workspace(world.run).path)
        let moved = "data/runs/\(world.run.rawValue)/workspace"
        #expect(world.tree.read("\(moved)/new-from-agent") == "made in the VM")
        #expect(world.tree.read("\(moved)/README.md") == "hello\n")
        #expect(!world.tree.exists("data/vms/vm-001/share/workspace"))
    }

    @Test func finishRefusesAWorkspaceThatTheGuestReplacedByALink() throws {
        let world = try World()
        let outside = try TempTree("outside")
        try outside.write("file", "x")
        try world.tree.folder("data/runs/\(world.run.rawValue)")
        try world.tree.link("data/vms/vm-001/share/workspace", to: outside.path)
        #expect(throws: AviaryError.self) {
            _ = try world.builder().finish(run: world.run, vm: world.vm)
        }
        #expect(!world.tree.exists("data/runs/\(world.run.rawValue)/workspace"))
        #expect(world.tree.isLink("data/vms/vm-001/share/workspace"))
        #expect(outside.read("file") == "x")
    }

    @Test func finishNeverReplacesAnExistingRunWorkspace() throws {
        let world = try World()
        try world.tree.write("data/runs/\(world.run.rawValue)/workspace/old", "old")
        try world.tree.write("data/vms/vm-001/share/workspace/new", "new")
        #expect(throws: AviaryError.self) {
            _ = try world.builder().finish(run: world.run, vm: world.vm)
        }
        #expect(world.tree.read("data/runs/\(world.run.rawValue)/workspace/old") == "old")
    }

    // MARK: Tracked excluded files (amendment A5, plan rulings T7 and T10)

    private func writeIndex(_ world: World, _ paths: [String]) throws {
        try world.tree.folder("home/Projects/web/.git")
        try Data(IndexBytes.index(version: 2, paths.map { IndexBytes.Entry($0) })).write(
            to: URL(fileURLWithPath: world.tree.full("home/Projects/web/.git/index")))
    }

    @Test func trackedExcludedFilesAreListedForTheBanner() throws {
        let world = try World()
        try world.fillProject()
        try writeIndex(world, [".env", "README.md", "certs/site.pem", "src/main.swift"])
        let outcome = try world.builder().build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        #expect(outcome.trackedExcluded.files.map(\.path) == [".env", "certs/site.pem"])
        let warning = try #require(outcome.trackedExcluded.warning)
        #expect(warning.hasPrefix("2 files tracked now match excluded patterns."))
        #expect(outcome.banner.contains(warning))
    }

    /// Security negative test: the index is read from the baseline copy. A project whose
    /// index is swapped after the copy must not change what is listed.
    @Test func theIndexIsReadFromTheBaselineNotTheLiveProject() throws {
        let world = try World()
        try world.fillProject()
        try writeIndex(world, [".env", "README.md"])
        var builder = world.builder()
        let indexPath = world.tree.full("home/Projects/web/.git/index")
        builder.afterBaselineCopy = {
            // The live project changes after the copy: another index, then no index at all
            // would both give a different answer if the live project were read.
            let swapped = IndexBytes.index(
                version: 2, ["id_rsa", "README.md"].map { IndexBytes.Entry($0) })
            try? Data(swapped).write(
                to: URL(fileURLWithPath: indexPath))
        }
        let outcome = try builder.build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        #expect(outcome.trackedExcluded.files.map(\.path) == [".env"])
        #expect(outcome.trackedExcluded.warning?.contains("id_rsa") == false)
    }

    /// Security negative test: a tracked path can hold terminal controls. The banner gets only
    /// the printable form.
    @Test func theBannerHoldsOnlyThePrintableFormOfAPath() throws {
        let world = try World()
        try world.fillProject()
        try writeIndex(world, ["\u{1B}]0;title\u{07}x/.env", "a\nb.pem", "\u{202E}x.key"])
        let outcome = try world.builder().build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        let warning = try #require(outcome.trackedExcluded.warning)
        for line in outcome.banner {
            #expect(!line.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F })
            #expect(!line.unicodeScalars.contains { $0.value == 0x202E })
        }
        #expect(warning.contains("\\u{1b}") && warning.contains("\\u{a}"))
        #expect(outcome.banner.contains(warning))
    }

    @Test func aDamagedIndexDoesNotFailTheBuild() throws {
        let world = try World()
        try world.fillProject()
        try world.tree.write("home/Projects/web/.git/index", "not an index")
        let outcome = try world.builder().build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        #expect(outcome.trackedExcluded.files.isEmpty)
        #expect(outcome.trackedExcluded.notListedReason != nil)
        #expect(outcome.trackedExcluded.warning?.hasPrefix("Aviary did not list") == true)
        #expect(world.tree.exists("data/vms/vm-001/share/workspace/README.md"))
    }

    @Test func aProjectWithoutGitHasNoTrackedWarning() throws {
        let world = try World()
        try world.tree.write("home/Projects/web/README.md", "hello\n")
        let outcome = try world.builder().build(
            project: try world.openProject(), share: try world.openShare(), run: world.run,
            vm: world.vm)
        #expect(outcome.trackedExcluded.warning == nil)
        #expect(outcome.banner == ["dependency folders start empty each run"])
    }

    // MARK: Folder probe (amendment B9, plan ruling T6)

    @Test func theProbeRefusesAFolderItCannotRead() throws {
        let world = try World()
        try world.tree.folder("home/Projects/locked")
        let locked = world.tree.full("home/Projects/locked")
        chmod(locked, 0)
        defer { chmod(locked, 0o700) }
        do {
            try WorkspaceBuilder.probeProjectFolder(locked, homeFolder: world.tree.full("home"))
            Issue.record("The probe let an unreadable folder pass.")
        } catch {
            #expect(error.code == .shareRefused)
            #expect(error.message.contains(locked))
            #expect(error.message.contains("Privacy & Security, Files and Folders"))
        }
        try WorkspaceBuilder.probeProjectFolder(
            world.projectPath, homeFolder: world.tree.full("home"))
    }
}
