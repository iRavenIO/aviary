import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The configuration store of plan task 28: spec 13.7 "Saving", 14.1 `readConfigFile`,
/// `validateConfig`, `saveConfigFile`, and CF-10 at the store level (the form half is M6).
/// Most tests use `StoreFakeFileSystem` below a fake home folder; the tests marked "real disk"
/// use a fresh temporary folder. Nothing reads or writes anything under the real home folder.
@Suite struct ConfigStoreTests {
    static let home = LoaderTests.home
    static let root = LoaderTests.root
    static let globalPath = LoaderTests.globalPath
    static let webAppPath = LoaderTests.webAppPath
    static let webAppFolder = root + "/projects/web-app-91c2e0"
    static let loadTime = LoaderTests.loadTime

    // MARK: Helpers

    static func globalText() throws -> String { try LoaderTests.fixture("valid/config.yaml") }

    static func webAppText() throws -> String {
        try LoaderTests.fixture("valid/projects/web-app-91c2e0/config.yaml")
    }

    /// The valid Global text with another CPU count, so it is a different valid text.
    static func edited(_ text: String, cpus: Int) -> String {
        text.replacingOccurrences(of: "cpus: 4", with: "cpus: \(cpus)")
    }

    /// A Global text the schema pass refuses.
    static let invalidGlobal = "schema: 1\nkind: Global\nrun:\n  vm:\n    cpus: four\n"

    /// The fake root of the loader tests: a Global file, the web-app Project file and the
    /// project folders they record. The root is mode 0755, so a save has to narrow it.
    static func fakeFileSystem(global: Bool = true) throws -> StoreFakeFileSystem {
        var files = [webAppPath: try webAppText()]
        if global { files[globalPath] = try globalText() }
        return StoreFakeFileSystem(
            files: files, directories: Array(LoaderTests.projectFolders))
    }

    static func store(_ fileSystem: any ConfigStoreFileSystem, home: String = home)
        -> ConfigStore
    {
        ConfigStore(
            homeDirectory: home, fileSystem: fileSystem, physicalMemory: LoaderTests.memory16GB,
            clock: { loadTime })
    }

    /// The error `body` throws, or a recorded issue.
    static func refusal<T>(
        sourceLocation: SourceLocation = #_sourceLocation,
        _ body: () async throws(AviaryError) -> T
    ) async -> AviaryError? {
        do {
            _ = try await body()
            Issue.record("expected a refusal", sourceLocation: sourceLocation)
            return nil
        } catch {
            return error
        }
    }

    static func temporaryNames(_ fileSystem: StoreFakeFileSystem, in folder: String) -> [String] {
        fileSystem.names(in: folder).filter { $0.hasPrefix(ConfigStore.temporaryFilePrefix) }
    }

    // MARK: Read and validate

    @Test func readGivesTheTextItsHashAndTheDiagnostics() async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let read = try await store.read(path: Self.globalPath)
        #expect(read.exists)
        #expect(read.kind == .global)
        #expect(read.text == (try Self.globalText()))
        #expect(read.hash == ContentHash.sha256Hex(try Self.globalText()))
        #expect(read.diagnostics.isEmpty)

        let project = try await store.read(path: Self.webAppPath)
        #expect(project.kind == .project)
        #expect(project.diagnostics.isEmpty)

        // An invalid file reads with the loader's findings.
        fileSystem.put(Self.invalidGlobal, at: Self.globalPath)
        let invalid = try await store.read(path: Self.globalPath)
        #expect(invalid.diagnostics.map(\.keyPath) == ["run.vm.cpus"])
        #expect(invalid.diagnostics == store.loader.load().global.diagnostics)
    }

    @Test func aMissingFileReadsAsEmptyWithTheMissingHash() async throws {
        let store = Self.store(try Self.fakeFileSystem(global: false))
        let read = try await store.read(path: Self.globalPath)
        #expect(!read.exists)
        #expect(read.text.isEmpty)
        #expect(read.hash == ConfigStore.missingFileHash)
        #expect(read.diagnostics.isEmpty)
    }

    @Test func validateRunsTheThreePassesAndWritesNothing() async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let global = try Self.globalText()
        #expect(try await store.validate(path: Self.globalPath, text: global).isEmpty)
        let findings = try await store.validate(path: Self.globalPath, text: Self.invalidGlobal)
        #expect(findings.map(\.keyPath) == ["run.vm.cpus"])
        // A Project text is checked as a Project file.
        let asProject = try await store.validate(path: Self.webAppPath, text: global)
        #expect(!asProject.isEmpty)
        #expect(fileSystem.text(Self.globalPath) == (try Self.globalText()))
        #expect(fileSystem.steps.isEmpty)
    }

    @Test func onlyTheFilesOfTheRootAreServed() async throws {
        let store = Self.store(try Self.fakeFileSystem())
        let outside = [
            "/etc/aviary/config.yaml",
            Self.home + "/Projects/web-app/.aviary.yaml",
            Self.home + "/Projects/web-app/config.yaml",
            Self.root + "/agents/claude/config.yaml",
            Self.root + "/projects/config.yaml",
            Self.root + "/projects/../config.yaml",
            Self.root + "/projects/a/b/config.yaml",
            Self.root + "/projects/web-app-91c2e0/other.yaml",
            Self.root + "/config.yaml/",
            "config.yaml",
        ]
        for path in outside {
            let error = await Self.refusal { () async throws(AviaryError) in
                try await store.save(path: path, text: "", baseHash: "")
            }
            #expect(error?.code == .notFound, "\(path)")
            let readError = await Self.refusal { () async throws(AviaryError) in
                try await store.read(path: path)
            }
            #expect(readError?.code == .notFound, "\(path)")
        }
    }

    // MARK: Save

    @Test func aValidSaveReplacesTheFileWithMode0600InA0700Folder() async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let before = try await store.read(path: Self.globalPath)
        #expect(fileSystem.mode(Self.root) == 0o755)

        let text = Self.edited(before.text, cpus: 2)
        let result = try await store.save(path: Self.globalPath, text: text, baseHash: before.hash)
        #expect(result.path == Self.globalPath)
        #expect(result.hash == ContentHash.sha256Hex(text))
        #expect(fileSystem.text(Self.globalPath) == text)
        #expect(fileSystem.mode(Self.globalPath) == 0o600)
        #expect(fileSystem.mode(Self.root) == 0o700)
        #expect(fileSystem.steps == AtomicSaveStep.allCases)
        #expect(Self.temporaryNames(fileSystem, in: Self.root).isEmpty)

        // The returned hash is the base of the next save.
        let again = Self.edited(before.text, cpus: 3)
        _ = try await store.save(path: Self.globalPath, text: again, baseHash: result.hash)
        #expect(fileSystem.text(Self.globalPath) == again)
        #expect(try await store.read(path: Self.globalPath).hash == ContentHash.sha256Hex(again))
    }

    @Test func anInvalidTextIsRefusedWithoutTouchingTheFile() async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let before = try await store.read(path: Self.globalPath)
        let error = await Self.refusal { () async throws(AviaryError) in
            try await store.save(
                path: Self.globalPath, text: Self.invalidGlobal, baseHash: before.hash)
        }
        #expect(error?.code == .configInvalid)
        #expect(error?.diagnostics.map(\.keyPath) == ["run.vm.cpus"])
        #expect(error?.message == "~/.aviary/config.yaml was not saved: 1 problem in the new text.")
        #expect(fileSystem.text(Self.globalPath) == before.text)
        #expect(fileSystem.mode(Self.globalPath) == 0o644)
        #expect(fileSystem.steps.isEmpty)

        // Each pass refuses: YAML, schema (revision-1 key), meaning (deferred value).
        let others = [
            "schema: 1\nkind: Global\nrun: [\n",
            "schema: 1\nkind: Global\nchanges:\n  autoApprove: true\n",
            "schema: 1\nkind: Global\nrun:\n  filesystem:\n    mode: direct\n",
        ]
        for text in others {
            let refused = await Self.refusal { () async throws(AviaryError) in
                try await store.save(path: Self.globalPath, text: text, baseHash: before.hash)
            }
            #expect(refused?.code == .configInvalid, "\(text)")
            #expect(refused?.diagnostics.isEmpty == false, "\(text)")
        }
        #expect(fileSystem.text(Self.globalPath) == before.text)
        #expect(fileSystem.steps.isEmpty)
    }

    /// A Project file whose folder does not exist yet is created, folder mode 0700.
    @Test func aProjectFileIsCreatedInANewFolder() async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let apiPath = LoaderTests.apiPath
        let folder = StoreFakeFileSystem.parent(of: apiPath)
        #expect(fileSystem.entry(folder) == nil)

        let text = try LoaderTests.fixture("valid/projects/api-5b7e10/config.yaml")
        _ = try await store.save(path: apiPath, text: text, baseHash: ConfigStore.missingFileHash)
        #expect(fileSystem.text(apiPath) == text)
        #expect(fileSystem.mode(apiPath) == 0o600)
        #expect(fileSystem.mode(folder) == 0o700)
        #expect(store.loader.load().project(id: "api-5b7e10")?.isValid == true)
    }

    // MARK: CF-10, the file changed on disk

    /// CF-10 at the store level: the file changes on disk between the read and the save. The
    /// save is refused with `conflict`, offering Reload or Overwrite, and the file keeps the
    /// other program's text. Reload and Overwrite then work through the store's own calls.
    @Test func cf10ASaveIsRefusedWhenTheFileChangedOnDisk() async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let opened = try await store.read(path: Self.globalPath)
        let theirs = Self.edited(opened.text, cpus: 6)
        fileSystem.put(theirs, at: Self.globalPath)

        let mine = Self.edited(opened.text, cpus: 2)
        let error = await Self.refusal { () async throws(AviaryError) in
            try await store.save(path: Self.globalPath, text: mine, baseHash: opened.hash)
        }
        #expect(error?.code == .conflict)
        #expect(
            error?.message
                == "~/.aviary/config.yaml changed on disk since it was opened, so it was not "
                + "saved. Reload to see the file on disk, or Overwrite to replace it with your "
                + "text.")
        #expect(ConfigConflictChoice.allCases.map(\.rawValue) == ["Reload", "Overwrite"])
        #expect(fileSystem.text(Self.globalPath) == theirs)
        #expect(fileSystem.steps.isEmpty)

        // Reload: the text on disk and its hash.
        let reloaded = try await store.read(path: Self.globalPath)
        #expect(reloaded.text == theirs)
        // Overwrite: the hash now on disk as the base of the same text.
        _ = try await store.save(path: Self.globalPath, text: mine, baseHash: reloaded.hash)
        #expect(fileSystem.text(Self.globalPath) == mine)
    }

    @Test func aFileCreatedOrDeletedSinceTheReadIsAConflict() async throws {
        let fileSystem = try Self.fakeFileSystem(global: false)
        let store = Self.store(fileSystem)
        let global = try Self.globalText()
        let opened = try await store.read(path: Self.globalPath)
        fileSystem.put(global, at: Self.globalPath)
        let created = await Self.refusal { () async throws(AviaryError) in
            try await store.save(path: Self.globalPath, text: global, baseHash: opened.hash)
        }
        #expect(created?.code == .conflict)

        let present = try await store.read(path: Self.globalPath)
        _ = try fileSystem.removeFile(atPath: Self.globalPath)
        let deleted = await Self.refusal { () async throws(AviaryError) in
            try await store.save(path: Self.globalPath, text: global, baseHash: present.hash)
        }
        #expect(deleted?.code == .conflict)
        #expect(fileSystem.entry(Self.globalPath) == nil)
    }

    /// A change on disk while the temporary file is written is caught by the check just before
    /// the rename: the temporary file is removed and the other program's text stays.
    @Test func aChangeDuringTheSaveIsCaughtBeforeTheRename() async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let opened = try await store.read(path: Self.globalPath)
        let theirs = Self.edited(opened.text, cpus: 6)
        fileSystem.writeExternally(theirs, to: Self.globalPath, when: .synchronizeFile)
        let error = await Self.refusal { () async throws(AviaryError) in
            try await store.save(
                path: Self.globalPath, text: Self.edited(opened.text, cpus: 2),
                baseHash: opened.hash)
        }
        #expect(error?.code == .conflict)
        #expect(fileSystem.text(Self.globalPath) == theirs)
        #expect(fileSystem.steps == [.createTemporary, .write, .synchronizeFile])
        #expect(Self.temporaryNames(fileSystem, in: Self.root).isEmpty)
    }

    /// Two saves racing from the same base: the actor runs them one at a time, so exactly one
    /// succeeds and every other one is a conflict.
    @Test func racingSavesCannotBothSucceed() async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let opened = try await store.read(path: Self.globalPath)
        let texts = (1...8).map { Self.edited(opened.text, cpus: $0 + 4) }
        let results = await Self.race(store, path: Self.globalPath, texts: texts, base: opened.hash)
        let saved = results.compactMap { try? $0.get() }
        #expect(saved.count == 1)
        #expect(results.filter { (try? $0.get()) == nil }.count == texts.count - 1)
        for case .failure(let error) in results { #expect(error.code == .conflict) }
        #expect(
            fileSystem.text(Self.globalPath).map { ContentHash.sha256Hex($0) } == saved.first?.hash)
    }

    static func race(_ store: ConfigStore, path: String, texts: [String], base: String) async
        -> [Result<ConfigSaveResult, AviaryError>]
    {
        await withTaskGroup(of: Result<ConfigSaveResult, AviaryError>.self) { group in
            for text in texts {
                group.addTask {
                    do {
                        return .success(
                            try await store.save(path: path, text: text, baseHash: base))
                    } catch let error as AviaryError {
                        return .failure(error)
                    } catch {
                        return .failure(AviaryError(.internal, message: "\(error)"))
                    }
                }
            }
            var results: [Result<ConfigSaveResult, AviaryError>] = []
            for await result in group { results.append(result) }
            return results
        }
    }

    // MARK: Failures and crashes at each step

    /// A failure at any step before the rename leaves the old file and no temporary file. A
    /// failure flushing the folder comes after the rename: the new file is there, whole, and the
    /// save reports that the change may not be on the disk.
    @Test(arguments: AtomicSaveStep.allCases)
    func aFailureAtAnyStepLeavesAWholeFile(step: AtomicSaveStep) async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let opened = try await store.read(path: Self.globalPath)
        let text = Self.edited(opened.text, cpus: 2)
        fileSystem.fail(at: step, .error)
        let error = await Self.refusal { () async throws(AviaryError) in
            try await store.save(path: Self.globalPath, text: text, baseHash: opened.hash)
        }
        #expect(error?.code == .internal)
        #expect(error?.message.contains("Injected failure at \(step.rawValue).") == true)
        if step == .synchronizeFolder {
            #expect(fileSystem.text(Self.globalPath) == text)
            #expect(error?.message.hasPrefix("~/.aviary/config.yaml was replaced") == true)
        } else {
            #expect(fileSystem.text(Self.globalPath) == opened.text)
            #expect(error?.message.contains("the file on disk is unchanged") == true)
        }
        #expect(Self.temporaryNames(fileSystem, in: Self.root).isEmpty)
        #expect(fileSystem.mode(Self.globalPath) == (step == .synchronizeFolder ? 0o600 : 0o644))
    }

    /// The process dies at any step. The configuration file is the old one or the new one,
    /// whole, never a partial file: before the rename the old file is untouched (a crash
    /// between the write and the rename leaves the old file intact), after it the new one is
    /// in place. On the next launch the loader reads a valid file and the next save removes
    /// the leftover temporary file.
    @Test(arguments: AtomicSaveStep.allCases)
    func aCrashAtAnyStepNeverLeavesAPartialFile(step: AtomicSaveStep) async throws {
        let fileSystem = try Self.fakeFileSystem()
        let store = Self.store(fileSystem)
        let opened = try await store.read(path: Self.globalPath)
        let text = Self.edited(opened.text, cpus: 2)
        fileSystem.fail(at: step, .crash)
        _ = await Self.refusal { () async throws(AviaryError) in
            try await store.save(path: Self.globalPath, text: text, baseHash: opened.hash)
        }

        let onDisk = fileSystem.text(Self.globalPath)
        let renamed = step == .synchronizeFolder
        #expect(onDisk == (renamed ? text : opened.text))
        let leftovers = Self.temporaryNames(fileSystem, in: Self.root)
        // Spec is silent on leftovers; a temporary file exists from its creation to the rename.
        let created = step != .createTemporary
        #expect(leftovers.count == (created && !renamed ? 1 : 0))
        if step == .write, let name = leftovers.first {
            // The interrupted write left a partial temporary file; the loader never reads it.
            let partial = fileSystem.text(Self.root + "/" + name)
            #expect(partial != nil && partial != text && text.hasPrefix(partial ?? "x"))
        }

        // The next launch.
        fileSystem.restart()
        let relaunched = Self.store(fileSystem)
        #expect(relaunched.loader.load().global.isValid)
        let current = try await relaunched.read(path: Self.globalPath)
        #expect(current.text == onDisk)
        let next = Self.edited(opened.text, cpus: 3)
        _ = try await relaunched.save(path: Self.globalPath, text: next, baseHash: current.hash)
        #expect(fileSystem.text(Self.globalPath) == next)
        #expect(Self.temporaryNames(fileSystem, in: Self.root).isEmpty)
    }

    // MARK: Symbolic links

    @Test func aLinkInPlaceOfTheFileIsRefusedNotFollowed() async throws {
        let fileSystem = try Self.fakeFileSystem(global: false)
        let elsewhere = Self.home + "/elsewhere.yaml"
        fileSystem.put(try Self.globalText(), at: elsewhere)
        fileSystem.link(Self.globalPath, to: elsewhere)
        let store = Self.store(fileSystem)

        let readError = await Self.refusal { () async throws(AviaryError) in
            try await store.read(path: Self.globalPath)
        }
        #expect(readError?.code == .invalidState)
        #expect(readError?.message.hasPrefix("~/.aviary/config.yaml is a symbolic link") == true)

        let base = ContentHash.sha256Hex(try Self.globalText())
        let text = Self.edited(try Self.globalText(), cpus: 2)
        for hash in [base, ConfigStore.missingFileHash] {
            let error = await Self.refusal { () async throws(AviaryError) in
                try await store.save(path: Self.globalPath, text: text, baseHash: hash)
            }
            #expect(error?.code == .invalidState)
        }
        #expect(fileSystem.text(elsewhere) == (try Self.globalText()))
        #expect(fileSystem.entry(Self.globalPath) == .link(to: elsewhere))
        #expect(fileSystem.steps.isEmpty)
    }

    @Test func aLinkInPlaceOfAFolderIsRefusedNotFollowed() async throws {
        // The project's folder is a link to a folder outside the root.
        let fileSystem = try Self.fakeFileSystem()
        let outside = Self.home + "/outside"
        fileSystem.put(try Self.webAppText(), at: outside + "/config.yaml")
        try fileSystem.removeFile(atPath: Self.webAppPath)
        _ = fileSystem.state.withLock { $0.entries.removeValue(forKey: Self.webAppFolder) }
        fileSystem.link(Self.webAppFolder, to: outside)
        let store = Self.store(fileSystem)
        let webApp = try Self.webAppText()
        let error = await Self.refusal { () async throws(AviaryError) in
            try await store.save(
                path: Self.webAppPath, text: webApp, baseHash: ContentHash.sha256Hex(webApp))
        }
        #expect(error?.code == .invalidState)
        #expect(
            error?.message.hasPrefix(
                "~/.aviary/projects/web-app-91c2e0 is a symbolic link") == true)
        #expect(fileSystem.names(in: outside) == ["config.yaml"])

        // The root itself, for the Global file.
        let rootLinked = StoreFakeFileSystem(directories: [Self.home + "/real-root"])
        rootLinked.link(Self.root, to: Self.home + "/real-root")
        let global = try Self.globalText()
        let rootError = await Self.refusal { () async throws(AviaryError) in
            try await Self.store(rootLinked).save(
                path: Self.globalPath, text: global, baseHash: "")
        }
        #expect(rootError?.code == .invalidState)
        #expect(rootLinked.names(in: Self.home + "/real-root").isEmpty)
    }

    @Test func aFolderInPlaceOfTheFileIsRefused() async throws {
        let fileSystem = try Self.fakeFileSystem(global: false)
        try fileSystem.makeDirectory(atPath: Self.globalPath, permissions: 0o700)
        let global = try Self.globalText()
        let error = await Self.refusal { () async throws(AviaryError) in
            try await Self.store(fileSystem).save(path: Self.globalPath, text: global, baseHash: "")
        }
        #expect(error?.code == .invalidState)
        #expect(error?.message.hasPrefix("~/.aviary/config.yaml is not a regular file") == true)
    }
}

// MARK: Real disk

/// The same rules on the real file system, in a fresh temporary folder that stands for the home
/// folder. Each test removes its folder.
extension ConfigStoreTests {
    /// A fresh home folder below the temporary folder, with links resolved, its root and the
    /// web-app project folder.
    struct DiskHome {
        let home: String
        var root: String { home + "/.aviary" }
        var globalPath: String { root + "/config.yaml" }
        var projectFolder: String { home + "/Projects/web-app" }
        var projectFilePath: String { root + "/projects/web-app-91c2e0/config.yaml" }

        init() throws {
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-store-\(UUID().uuidString)")
                .resolvingSymlinksInPath()
            home = base.path
            try FileManager.default.createDirectory(
                atPath: home + "/Projects/web-app", withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                atPath: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755])
        }

        func remove() { try? FileManager.default.removeItem(atPath: home) }

        func store() -> ConfigStore {
            ConfigStoreTests.store(LocalConfigStoreFileSystem(), home: home)
        }

        func write(_ text: String, to path: String, mode: Int = 0o644) throws {
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        }

        func text(_ path: String) -> String? {
            (try? Data(contentsOf: URL(fileURLWithPath: path))).map {
                String(decoding: $0, as: UTF8.self)
            }
        }

        func names(_ folder: String) -> [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: folder))?.sorted() ?? []
        }

        /// The mode bits, without following a link.
        func mode(_ path: String) -> Int? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return Int(info.st_mode & 0o777)
        }

        /// The web-app Project fixture, recording this home's project folder.
        func webAppText() throws -> String {
            try ConfigStoreTests.webAppText().replacingOccurrences(
                of: "/Users/test/Projects/web-app", with: projectFolder)
        }
    }

    @Test func realDiskSaveIsAtomicWithMode0600InA0700Folder() async throws {
        let disk = try DiskHome()
        defer { disk.remove() }
        try disk.write(try Self.globalText(), to: disk.globalPath, mode: 0o644)
        let store = disk.store()
        let opened = try await store.read(path: disk.globalPath)
        #expect(opened.diagnostics.isEmpty)

        let text = Self.edited(opened.text, cpus: 2)
        let saved = try await store.save(path: disk.globalPath, text: text, baseHash: opened.hash)
        #expect(saved.hash == ContentHash.sha256Hex(text))
        #expect(disk.text(disk.globalPath) == text)
        #expect(disk.mode(disk.globalPath) == 0o600)
        #expect(disk.mode(disk.root) == 0o700)
        #expect(disk.names(disk.root) == ["config.yaml"])

        // A new Project file: its folders are created with mode 0700.
        let project = try disk.webAppText()
        _ = try await store.save(path: disk.projectFilePath, text: project, baseHash: "")
        #expect(disk.text(disk.projectFilePath) == project)
        #expect(disk.mode(disk.projectFilePath) == 0o600)
        #expect(disk.mode(disk.root + "/projects/web-app-91c2e0") == 0o700)
        #expect(disk.mode(disk.root + "/projects") == 0o700)
        #expect(store.loader.load().isValid)
    }

    @Test func realDiskInvalidTextAndConflictLeaveTheFile() async throws {
        let disk = try DiskHome()
        defer { disk.remove() }
        try disk.write(try Self.globalText(), to: disk.globalPath)
        let store = disk.store()
        let opened = try await store.read(path: disk.globalPath)

        let invalid = await Self.refusal { () async throws(AviaryError) in
            try await store.save(
                path: disk.globalPath, text: Self.invalidGlobal, baseHash: opened.hash)
        }
        #expect(invalid?.code == .configInvalid)
        #expect(disk.text(disk.globalPath) == opened.text)

        // CF-10 on the real disk: another program saves between the read and the save.
        let theirs = Self.edited(opened.text, cpus: 6)
        try disk.write(theirs, to: disk.globalPath)
        let mine = Self.edited(opened.text, cpus: 2)
        let conflict = await Self.refusal { () async throws(AviaryError) in
            try await store.save(path: disk.globalPath, text: mine, baseHash: opened.hash)
        }
        #expect(conflict?.code == .conflict)
        #expect(disk.text(disk.globalPath) == theirs)
        #expect(disk.mode(disk.globalPath) == 0o644)
        #expect(disk.names(disk.root) == ["config.yaml"])
    }

    @Test func realDiskLinksAreRefusedNotFollowed() async throws {
        let disk = try DiskHome()
        defer { disk.remove() }
        let elsewhere = disk.home + "/elsewhere.yaml"
        let global = try Self.globalText()
        try disk.write(global, to: elsewhere)
        try FileManager.default.createSymbolicLink(
            atPath: disk.globalPath, withDestinationPath: elsewhere)
        let store = disk.store()

        let readError = await Self.refusal { () async throws(AviaryError) in
            try await store.read(path: disk.globalPath)
        }
        #expect(readError?.code == .invalidState)
        let text = Self.edited(global, cpus: 2)
        let saveError = await Self.refusal { () async throws(AviaryError) in
            try await store.save(
                path: disk.globalPath, text: text, baseHash: ContentHash.sha256Hex(global))
        }
        #expect(saveError?.code == .invalidState)
        #expect(disk.text(elsewhere) == global)
        #expect(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: disk.globalPath))
                == elsewhere)

        // The project's folder is a link to a folder outside the root.
        let outside = disk.home + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: disk.root + "/projects", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: disk.root + "/projects/web-app-91c2e0", withDestinationPath: outside)
        let project = try disk.webAppText()
        let folderError = await Self.refusal { () async throws(AviaryError) in
            try await store.save(path: disk.projectFilePath, text: project, baseHash: "")
        }
        #expect(folderError?.code == .invalidState)
        #expect(disk.names(outside).isEmpty)

        // The file system itself does not follow a link when reading.
        #expect(
            LocalConfigStoreFileSystem().readFileWithoutFollowingLinks(atPath: disk.globalPath)
                == .unreadable(reason: "it is a symbolic link"))
        #expect(LocalConfigStoreFileSystem().linkKind(atPath: disk.globalPath) == .symbolicLink)
    }

    @Test func realDiskRacingSavesCannotBothSucceed() async throws {
        let disk = try DiskHome()
        defer { disk.remove() }
        try disk.write(try Self.globalText(), to: disk.globalPath)
        let store = disk.store()
        let opened = try await store.read(path: disk.globalPath)
        let texts = [1, 2, 3, 5, 6, 7, 8].map { Self.edited(opened.text, cpus: $0) }
        let results = await Self.race(store, path: disk.globalPath, texts: texts, base: opened.hash)
        let saved = results.compactMap { try? $0.get() }
        #expect(saved.count == 1)
        for case .failure(let error) in results { #expect(error.code == .conflict) }
        #expect(disk.text(disk.globalPath).map { ContentHash.sha256Hex($0) } == saved.first?.hash)
        #expect(disk.names(disk.root) == ["config.yaml"])
    }
}
