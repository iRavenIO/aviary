import AviaryConfig
import AviaryKit
import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

private final class FakeRecords: ProjectRecords, @unchecked Sendable {
    var rows: [ProjectRecord] = []
    func find(path: String) throws(AviaryError) -> ProjectRecord? { rows.first { $0.path == path } }
    func find(id: String) throws(AviaryError) -> ProjectRecord? { rows.first { $0.id == id } }
    func insert(_ record: ProjectRecord) throws(AviaryError) { rows.append(record) }
    func setIdentity(id: String, volumeID: UInt64, fileID: UInt64) throws(AviaryError) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else {
            throw AviaryError(.notFound, message: "no row")
        }
        let old = rows[index]
        rows[index] = ProjectRecord(
            id: old.id, path: old.path, name: old.name, volumeID: volumeID, fileID: fileID)
    }
}

private final class World {
    let base: String
    let home: String
    let root: ConfigRoot
    let records = FakeRecords()

    deinit { try? FileManager.default.removeItem(atPath: base) }

    init() throws {
        // Not NSTemporaryDirectory: it lies under /private/var, a system folder.
        let raw = "/tmp/aviary-project-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        base = ProjectRoot.resolved(raw)
        home = base + "/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        root = ConfigRoot(homeDirectory: home)
    }

    func folder(_ relative: String) throws -> String {
        let path = home + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    var creation: ProjectCreation {
        ProjectCreation(
            homeDirectory: home, root: root, records: records,
            store: ConfigStore(
                homeDirectory: home, root: root, fileSystem: LocalConfigStoreFileSystem(),
                physicalMemory: 16 << 30, clock: { Date() }))
    }
}

@Suite struct ProjectRootTests {
    @Test func nearestGitFolderWins() throws {
        let w = try World()
        let outer = try w.folder("a")
        let inner = try w.folder("a/b/c")
        try FileManager.default.createDirectory(
            atPath: outer + "/.git", withIntermediateDirectories: true)
        #expect(ProjectRoot.find(startingFolder: inner, homeFolder: w.home) == outer)
        let nested = try w.folder("a/b")
        FileManager.default.createFile(atPath: nested + "/.git", contents: Data("gitdir: x".utf8))
        #expect(ProjectRoot.find(startingFolder: inner, homeFolder: w.home) == nested)
    }

    @Test func noGitGivesTheStartingFolder() throws {
        let w = try World()
        let start = try w.folder("plain/sub")
        #expect(ProjectRoot.find(startingFolder: start, homeFolder: w.home) == start)
    }

    @Test func neverGoesToOrAboveHome() throws {
        let w = try World()
        try FileManager.default.createDirectory(
            atPath: w.home + "/.git", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: w.base + "/.git", withIntermediateDirectories: true)
        let start = try w.folder("x/y")
        #expect(ProjectRoot.find(startingFolder: start, homeFolder: w.home) == start)
        #expect(ProjectRoot.find(startingFolder: w.home, homeFolder: w.home) == w.home)
    }

    @Test func startOutsideHomeIsItsOwnRoot() throws {
        let w = try World()
        let outside = w.base + "/other"
        try FileManager.default.createDirectory(
            atPath: outside + "/.git", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: outside + "/d", withIntermediateDirectories: true)
        #expect(
            ProjectRoot.find(startingFolder: outside + "/d", homeFolder: w.home) == outside + "/d")
    }

    @Test func symbolicLinkStartIsResolved() throws {
        let w = try World()
        let real = try w.folder("real")
        try FileManager.default.createDirectory(
            atPath: real + "/.git", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: w.home + "/link", withDestinationPath: real)
        #expect(ProjectRoot.find(startingFolder: w.home + "/link", homeFolder: w.home) == real)
    }
}

@Suite struct ProjectCreationTests {
    @Test(arguments: [
        ("My App", "my-app"), ("Web_App.v2", "web-app-v2"), ("a---b", "a-b"),
        ("ÄÖ", "project"), ("---", "project"), ("UPPER", "upper"),
        (String(repeating: "x", count: 60), String(repeating: "x", count: 40)),
    ])
    func nameStem(input: String, expected: String) {
        #expect(ProjectCreation.nameStem(ofFolder: "/Users/u/" + input) == expected)
    }

    @Test func idMatchesSchemaPatternAlways() throws {
        for attempt in 0..<50 {
            let id = ProjectCreation.projectID(name: "x", resolvedPath: "/p", attempt: attempt)
            #expect(id.range(of: "^[^/]+-[0-9a-f]{6}$", options: .regularExpression) != nil)
        }
        #expect(
            ProjectCreation.projectID(name: "x", resolvedPath: "/p")
                != ProjectCreation.projectID(name: "x", resolvedPath: "/p", attempt: 1))
    }

    // The record follows a folder that was made again at the same path.
    @Test func aFolderMadeAgainKeepsItsProjectAndGetsTheNewIdentity() async throws {
        let w = try World()
        let folder = try w.folder("Projects/again")
        let first = try await w.creation.project(forFolder: folder)
        let other = try w.folder("Projects/other")
        try FileManager.default.removeItem(atPath: folder)
        try FileManager.default.moveItem(atPath: other, toPath: folder)
        var info = stat()
        #expect(stat(folder, &info) == 0)
        #expect(UInt64(info.st_ino) != first.fileID)

        let second = try await w.creation.project(forFolder: folder)
        #expect(second.id == first.id && second.path == first.path)
        #expect(second.volumeID == UInt64(info.st_dev) && second.fileID == UInt64(info.st_ino))
        #expect(w.records.rows == [second])

        // An unchanged folder writes nothing more.
        let third = try await w.creation.project(forFolder: folder)
        #expect(third == second && w.records.rows == [second])
    }

    @Test func createsFileRowAndLoads() async throws {
        let w = try World()
        let folder = try w.folder("Projects/My App")
        let record = try await w.creation.project(forFolder: folder)
        #expect(record.path == folder)
        #expect(record.id == ProjectCreation.projectID(name: "my-app", resolvedPath: folder))
        #expect(w.records.rows == [record])
        var info = stat()
        #expect(stat(folder, &info) == 0)
        #expect(record.volumeID == UInt64(info.st_dev) && record.fileID == UInt64(info.st_ino))

        let file = w.root.projectFilePath(id: record.id)!
        let text = try String(contentsOfFile: file, encoding: .utf8)
        #expect(!text.contains("image:") && !text.contains("run:"))
        var mode = stat()
        #expect(stat(file, &mode) == 0 && (mode.st_mode & 0o777) == 0o600)
        #expect(
            stat((file as NSString).deletingLastPathComponent, &mode) == 0
                && (mode.st_mode & 0o777) == 0o700)

        // The loader accepts it with no diagnostics.
        let store = ConfigStore(
            homeDirectory: w.home, root: w.root, fileSystem: LocalConfigStoreFileSystem(),
            physicalMemory: 16 << 30, clock: { Date() })
        let findings = try await store.validate(path: file, text: text)
        let reread = try await store.read(path: file)
        #expect(findings.isEmpty)
        #expect(reread.diagnostics.isEmpty)
    }

    @Test func secondCallReturnsTheSameProject() async throws {
        let w = try World()
        let folder = try w.folder("p/q")
        try FileManager.default.createDirectory(
            atPath: w.home + "/p/.git", withIntermediateDirectories: true)
        let first = try await w.creation.project(forFolder: folder)
        let second = try await w.creation.project(forFolder: w.home + "/p")
        #expect(first == second)
        #expect(first.path == w.home + "/p")
        #expect(w.records.rows.count == 1)
    }

    @Test func missingFileOfARecordedProjectIsWrittenAgain() async throws {
        let w = try World()
        let folder = try w.folder("Projects/gone")
        let first = try await w.creation.project(forFolder: folder)
        let file = w.root.projectFilePath(id: first.id)!
        let original = try String(contentsOfFile: file, encoding: .utf8)
        try FileManager.default.removeItem(atPath: file)

        let second = try await w.creation.project(forFolder: folder)
        #expect(second == first)
        #expect(w.records.rows.count == 1)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == original)
    }

    @Test func existingFileOfARecordedProjectIsLeftAlone() async throws {
        let w = try World()
        let folder = try w.folder("Projects/kept")
        let first = try await w.creation.project(forFolder: folder)
        let file = w.root.projectFilePath(id: first.id)!
        let edited = try String(contentsOfFile: file, encoding: .utf8) + "# mine\n"
        try edited.write(toFile: file, atomically: true, encoding: .utf8)

        _ = try await w.creation.project(forFolder: folder)
        #expect(try String(contentsOfFile: file, encoding: .utf8) == edited)
    }

    @Test func collisionTakesAnotherIdOfSixHex() async throws {
        let w = try World()
        let folder = try w.folder("app")
        let taken = ProjectCreation.projectID(name: "app", resolvedPath: folder)
        w.records.rows.append(
            ProjectRecord(id: taken, path: "/elsewhere/app", name: "app", volumeID: 1, fileID: 1))
        let record = try await w.creation.project(forFolder: folder)
        #expect(record.id != taken)
        #expect(record.id.hasPrefix("app-") && record.id.count == "app-".count + 6)
    }

    @Test func idFolderOnDiskWithoutRowCountsAsTaken() async throws {
        let w = try World()
        let folder = try w.folder("app")
        let taken = ProjectCreation.projectID(name: "app", resolvedPath: folder)
        let file = w.root.projectFilePath(id: taken)!
        try FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file, contents: Data("x".utf8))
        let record = try await w.creation.project(forFolder: folder)
        #expect(record.id != taken)
    }

    /// The settings outlive the data folder, and a person may write the file by
    /// hand. The file that names the folder is used; no second one appears beside it.
    @Test(arguments: [false, true])
    func aFileThatNamesTheFolderIsUsedAsItIs(invalid: Bool) async throws {
        let w = try World()
        let folder = try w.folder("app")
        let id = "by-hand-0a1b2c"
        let file = w.root.projectFilePath(id: id)!
        try FileManager.default.createDirectory(
            atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let text =
            ProjectCreation.fileText(id: id, name: "By hand", path: folder)
            + (invalid ? "run:\n  vm:\n    cpus: many\n" : "run:\n  vm:\n    cpus: 2\n")
        try Data(text.utf8).write(to: URL(fileURLWithPath: file))
        let record = try await w.creation.project(forFolder: folder)
        #expect(record.id == id && record.path == folder)
        #expect(w.records.rows == [record])
        #expect(try String(contentsOfFile: file, encoding: .utf8) == text)
        let parent = ((file as NSString).deletingLastPathComponent as NSString)
            .deletingLastPathComponent
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent) == [id])
        #expect(try await w.creation.project(forFolder: folder) == record)
    }

    /// The file of a parent folder is another project.
    @Test func theFileOfAParentFolderIsNotUsed() async throws {
        let w = try World()
        let outer = try w.folder("outer")
        let inner = try w.folder("outer/inner")
        let first = try await w.creation.project(forFolder: outer)
        w.records.rows = []
        let second = try await w.creation.project(forFolder: inner)
        #expect(second.id != first.id && second.path == inner)
    }

    @Test func linkAtProjectFolderIsRefused() async throws {
        let w = try World()
        let folder = try w.folder("app")
        let id = ProjectCreation.projectID(name: "app", resolvedPath: folder)
        let target = w.base + "/target"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: w.root.projectsFolderPath, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: w.root.projectsFolderPath + "/" + id, withDestinationPath: target)
        // A link at the id is never followed: nothing is written into the target.
        _ = try? await w.creation.project(forFolder: folder)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target).isEmpty)
    }

    @Test func missingFolderIsRefused() async throws {
        let w = try World()
        await #expect(throws: AviaryError.self) {
            try await w.creation.project(forFolder: w.home + "/nope")
        }
        #expect(w.records.rows.isEmpty)
    }
}
