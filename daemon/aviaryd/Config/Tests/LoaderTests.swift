import AviaryKit
import Foundation
import Synchronization
import Testing

@testable import AviaryConfig

/// The loader of plan task 27: file discovery (spec 13.1), the three passes of 13.7, the
/// blocking rule, and the effective configuration of a run (13.3). Every test reads a fake
/// file system holding fixtures of `tests/fixtures/config/loader/` at paths below a fake home
/// folder; nothing reads or creates anything under the real home folder. `ConfigRoot` creation
/// is the one test on the real disk, in a fresh temporary folder.
@Suite struct LoaderTests {
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let fixtureFolder = repositoryRoot.appendingPathComponent(
        "tests/fixtures/config/loader")

    static let home = "/Users/test"
    static let root = home + "/.aviary"
    static let globalPath = root + "/config.yaml"
    static let webAppPath = root + "/projects/web-app-91c2e0/config.yaml"
    static let apiPath = root + "/projects/api-5b7e10/config.yaml"
    static let webAppFolder = home + "/Projects/web-app"
    static let apiFolder = home + "/Projects/api"
    static let memory16GB: UInt64 = 16 * 1024 * 1024 * 1024
    static let loadTime = Date(timeIntervalSince1970: 1_794_000_000)

    // MARK: Fake file system

    /// Files and folders in memory. Every read of a file or a folder listing is recorded, so a
    /// test can show what the loader looked at.
    final class FakeFileSystem: ConfigFileSystem {
        struct State {
            var files: [String: Data] = [:]
            var unreadable: Set<String> = []
            var directories: Set<String> = []
            var permissions: [String: Int] = [:]
            var reads: [String] = []
        }

        let state = Mutex(State())

        init(files: [String: String], directories: Set<String> = [], unreadable: Set<String> = []) {
            state.withLock { state in
                for (path, text) in files {
                    state.files[path] = Data(text.utf8)
                    Self.addParents(of: path, to: &state.directories)
                }
                for folder in directories {
                    state.directories.insert(folder)
                    Self.addParents(of: folder, to: &state.directories)
                }
                for path in unreadable {
                    state.unreadable.insert(path)
                    Self.addParents(of: path, to: &state.directories)
                }
            }
        }

        static func addParents(of path: String, to directories: inout Set<String>) {
            var url = URL(fileURLWithPath: path).deletingLastPathComponent()
            while url.path != "/" {
                directories.insert(url.path)
                url = url.deletingLastPathComponent()
            }
            directories.insert("/")
        }

        var reads: [String] { state.withLock { $0.reads } }

        func itemKind(atPath path: String) -> FileItemKind {
            state.withLock { state in
                if state.directories.contains(path) { return .directory }
                if state.files[path] != nil || state.unreadable.contains(path) { return .other }
                return .missing
            }
        }

        func readFile(atPath path: String) -> ConfigFileRead {
            state.withLock { state in
                state.reads.append(path)
                if state.unreadable.contains(path) {
                    return .unreadable(reason: "permission denied")
                }
                if let data = state.files[path] { return .contents(data) }
                if state.directories.contains(path) { return .unreadable(reason: "it is a folder") }
                return .missing
            }
        }

        func directoryEntries(atPath path: String) -> [String]? {
            state.withLock { state in
                state.reads.append(path + "/")
                guard state.directories.contains(path) else { return nil }
                let prefix = path == "/" ? "/" : path + "/"
                let all = Array(state.files.keys) + state.directories + state.unreadable
                let names = all.compactMap { item -> String? in
                    guard item.hasPrefix(prefix), item != path else { return nil }
                    let rest = item.dropFirst(prefix.count)
                    guard !rest.isEmpty, !rest.contains("/") else { return nil }
                    return String(rest)
                }
                return Array(Set(names)).sorted()
            }
        }

        func createDirectory(atPath path: String, permissions: Int) throws(AviaryError) {
            state.withLock { state in
                state.directories.insert(path)
                state.permissions[path] = permissions
            }
        }

        func permissions(atPath path: String) -> Int? {
            state.withLock { $0.permissions[path] ?? ($0.directories.contains(path) ? 0o755 : nil) }
        }

        func setPermissions(_ permissions: Int, atPath path: String) throws(AviaryError) {
            state.withLock { $0.permissions[path] = permissions }
        }
    }

    // MARK: Helpers

    static func fixture(_ name: String) throws -> String {
        try String(contentsOf: fixtureFolder.appendingPathComponent(name), encoding: .utf8)
    }

    /// The fixture `name` with its `.expected` text, without the final line break.
    static func expected(_ name: String) throws -> String {
        var text = try fixture(name + ".expected")
        while text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    /// The valid root: the Global file and two Project files, with both project folders.
    static func validFiles() throws -> [String: String] {
        [
            globalPath: try fixture("valid/config.yaml"),
            webAppPath: try fixture("valid/projects/web-app-91c2e0/config.yaml"),
            apiPath: try fixture("valid/projects/api-5b7e10/config.yaml"),
        ]
    }

    static let projectFolders: Set<String> = [webAppFolder, webAppFolder + "/src", apiFolder]

    static func loader(_ fileSystem: FakeFileSystem) -> ConfigLoader {
        ConfigLoader(
            homeDirectory: home, fileSystem: fileSystem, physicalMemory: memory16GB,
            clock: { loadTime })
    }

    static func load(_ files: [String: String], directories: Set<String> = projectFolders)
        -> ConfigSnapshot
    {
        loader(FakeFileSystem(files: files, directories: directories)).load()
    }

    static func resolve(
        _ snapshot: ConfigSnapshot, folder: String? = webAppFolder, run: ConfigNode? = nil
    ) throws(AviaryError) -> RunConfigResolver.Resolved {
        try RunConfigResolver(physicalMemory: memory16GB).resolve(
            snapshot, projectFolder: folder, runOverrides: run)
    }

    /// The `configInvalid` error a resolution throws, or a recorded issue.
    static func refusal(
        _ snapshot: ConfigSnapshot, folder: String? = webAppFolder, run: ConfigNode? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> AviaryError? {
        do {
            let resolved = try resolve(snapshot, folder: folder, run: run)
            Issue.record(
                "expected a refusal, got hash \(resolved.config.configHash)",
                sourceLocation: sourceLocation)
            return nil
        } catch {
            return error
        }
    }

    static func strings(_ node: ConfigNode?) -> [String] {
        node?.sequence?.compactMap(\.string) ?? []
    }

    /// The project file of the snapshot, rendered.
    static func rendered(_ file: LoadedFile) -> String {
        ConfigLoader.render(file.diagnostics, homeDirectory: home)
    }

    // MARK: End to end

    /// From YAML text on disk to the frozen effective configuration, its hash and origins.
    @Test func validFilesGiveTheFrozenEffectiveConfiguration() throws {
        let snapshot = Self.load(try Self.validFiles())
        #expect(snapshot.isValid)
        #expect(snapshot.diagnostics.isEmpty)
        #expect(snapshot.global.status == .valid)
        #expect(snapshot.projects.map(\.projectID) == ["api-5b7e10", "web-app-91c2e0"])
        #expect(snapshot.loadedAt == Self.loadTime)

        let resolved = try Self.resolve(snapshot, folder: Self.webAppFolder + "/src")
        let config = resolved.config
        #expect(resolved.project?.projectID == "web-app-91c2e0")
        #expect(config.configHash == Self.frozenWebAppHash)
        #expect(ContentHash.sha256Hex(config.canonicalJSON) == config.configHash)

        // Values from each level.
        #expect(config.value(at: KeyPath(keys: "run", "profile"))?.string == "strict")
        #expect(config.value(at: KeyPath(keys: "run", "vm", "memory"))?.string == "8GB")
        #expect(config.value(at: KeyPath(keys: "vm", "memoryBudgetPercent"))?.int == 60)
        #expect(Self.strings(config.value(at: PrecedenceFold.denyKey)) == ["*.tracker.example"])
        let allow = config.value(at: PrecedenceFold.allowKey)?.sequence ?? []
        #expect(allow.compactMap { $0["id"]?.string } == ["npm"])
        #expect(
            Self.strings(config.value(at: KeyPath(keys: "image", "packages", "apt"))) == ["jq"])

        // Origins name the level and the file, line and column of each value.
        let memory = try #require(config.origins["run.vm.memory"])
        #expect(memory.level == .global)
        #expect(memory.origin.mark == SourceMark(file: Self.globalPath, line: 11, column: 13))
        let budget = try #require(config.origins["vm.memoryBudgetPercent"])
        #expect(budget.level == .global)
        #expect(budget.overridden.map(\.origin.level) == [.default])
        let protected = try #require(config.origins["run.changes.protected"])
        #expect(protected.level == .project)
        let vmLocal = try #require(config.origins["run.filesystem.vmLocal"])
        #expect(vmLocal.level == .default)
        #expect(vmLocal.origin.mark.file == BuiltInDefaults.file)
        // The Global file's profile sets the four dimensions at the Global level (spec 13.3).
        let mode = try #require(config.origins["run.network.mode"])
        #expect(mode.level == .global)
        #expect(mode.origin.profile == .strict)
        #expect(String(decoding: config.originsJSON, as: UTF8.self).contains(Self.webAppPath))
    }

    /// The hash of the end-to-end case on a 16 GiB Mac. It changes only when the defaults, the
    /// fixtures or the canonical form change; each of those is a change to stored run records.
    static let frozenWebAppHash =
        "205da4efb3a9095a0b79d8f66bdabd853030b33088fdd5f7d424da639dc40019"

    /// CF-13, determinism half: loading the same files twice gives the same configuration.
    @Test func loadingTheSameFilesTwiceGivesTheSameHash() throws {
        let files = try Self.validFiles()
        let first = try Self.resolve(Self.load(files)).config
        let second = try Self.resolve(Self.load(files)).config
        #expect(first.configHash == second.configHash)
        #expect(first.canonicalJSON == second.canonicalJSON)
        #expect(first.originsJSON == second.originsJSON)
    }

    /// A missing Global file is not an error: the built-in defaults apply.
    @Test func aMissingGlobalFileLeavesTheDefaults() throws {
        var files = try Self.validFiles()
        files[Self.globalPath] = nil
        let snapshot = Self.load(files)
        #expect(snapshot.global.status == .missing)
        #expect(snapshot.isValid)
        let config = try Self.resolve(snapshot, folder: nil).config
        let defaultsOnly = try RunConfigResolver.builder.build([
            LevelInput(level: .default, tree: V1Defaults.tree(physicalMemory: Self.memory16GB))
        ]).config
        #expect(config.configHash == defaultsOnly.configHash)
        #expect(config.value(at: KeyPath(keys: "run", "profile"))?.string == "strict")
    }

    /// The whole validation accepts the first version's defaults.
    @Test func theWholeValidationAcceptsTheDefaults() {
        let tree = V1Defaults.tree(physicalMemory: Self.memory16GB)
        #expect(RunConfigResolver.validateWhole(tree) == [])
    }

    // MARK: CF-3

    /// One Project file of `fixture` at the web-app project's place, loaded with the valid
    /// Global file.
    static func loadProject(_ fixture: String) throws -> ConfigSnapshot {
        Self.load([
            globalPath: try Self.fixture("valid/config.yaml"),
            webAppPath: try Self.fixture(fixture),
            apiPath: try Self.fixture("valid/projects/api-5b7e10/config.yaml"),
        ])
    }

    /// CF-3: invalid YAML, an unknown key, a wrong type and a value out of range, each named by
    /// file, line, column, key path and fix, in the text of spec 13.7; nothing from the file is
    /// used.
    @Test(arguments: [
        ("cf3/invalid-yaml.yaml", ValidationPass.yaml),
        ("cf3/schema-errors.yaml", ValidationPass.schema),
        ("cf3/spec-example.yaml", ValidationPass.schema),
    ])
    func invalidFilesGiveTheDiagnosticsOf13_7(fixture: String, pass: ValidationPass) throws {
        let snapshot = try Self.loadProject(fixture)
        let project = try #require(snapshot.project(id: "web-app-91c2e0"))
        #expect(project.status == .invalid(pass))
        #expect(project.document == nil)
        #expect(snapshot.renderedDiagnostics() == (try Self.expected(fixture)))
        let error = try #require(Self.refusal(snapshot))
        #expect(error.code == .configInvalid)
        #expect(error.diagnostics == project.diagnostics)
        // The other project's runs are not blocked.
        #expect(throws: Never.self) { try Self.resolve(snapshot, folder: Self.apiFolder) }
    }

    // MARK: CF-4

    /// CF-4: the same-file contradictions of spec 13.7 are errors naming both lines. Each one
    /// involves a value the first version refuses, which is reported beside it.
    @Test(arguments: ["cf4/apply-direct.yaml", "cf4/network-allowlist.yaml"])
    func contradictionsNameBothLines(fixture: String) throws {
        let snapshot = try Self.loadProject(fixture)
        let project = try #require(snapshot.project(id: "web-app-91c2e0"))
        #expect(project.status == .invalid(.meaning))
        #expect(snapshot.renderedDiagnostics() == (try Self.expected(fixture)))
        #expect(project.diagnostics.contains { $0.relatedLine != nil })
        #expect(Self.refusal(snapshot)?.diagnostics == project.diagnostics)
    }

    // MARK: CF-6

    /// CF-6: a project cannot remove a Global deny entry or a built-in exclude pattern.
    @Test func aProjectCannotRemoveADenyEntryOrABuiltInExclude() throws {
        let snapshot = Self.load([
            Self.globalPath: try Self.fixture("cf6/global.yaml"),
            Self.webAppPath: try Self.fixture("cf6/project.yaml"),
        ])
        #expect(snapshot.isValid, "\(snapshot.renderedDiagnostics())")
        let config = try Self.resolve(snapshot).config
        #expect(Self.strings(config.value(at: PrecedenceFold.denyKey)) == ["*.tracker.example"])
        #expect(config.origins["run.network.deny[0]"]?.level == .global)
        let excludes = Self.strings(config.value(at: PrecedenceFold.excludeKey))
        for pattern in PrecedenceFold.builtInExcludePatterns {
            #expect(excludes.contains(pattern), "built-in exclude \(pattern) was removed")
        }
        #expect(config.value(at: KeyPath(keys: "run", "network", "mode"))?.string == "open")
    }

    // MARK: CF-8

    /// CF-8, newer-schema half: a file written by a newer Aviary is refused, and that is its
    /// only finding (its keys cannot be checked against this version's schemas).
    @Test func aNewerSchemaIsRefused() throws {
        let snapshot = Self.load([Self.globalPath: try Self.fixture("cf8/newer-schema.yaml")])
        #expect(snapshot.global.status == .invalid(.schema))
        #expect(snapshot.renderedDiagnostics() == (try Self.expected("cf8/newer-schema.yaml")))
        #expect(Self.refusal(snapshot, folder: nil)?.code == .configInvalid)
    }

    // MARK: CF-9

    /// CF-9: a revision-1 key is rejected with its replacement, and not again as unknown.
    @Test func revisionOneKeysAreRejectedWithTheirReplacement() throws {
        let snapshot = Self.load([Self.globalPath: try Self.fixture("cf9/legacy-key.yaml")])
        #expect(snapshot.global.status == .invalid(.schema))
        #expect(snapshot.renderedDiagnostics() == (try Self.expected("cf9/legacy-key.yaml")))
        #expect(snapshot.diagnostics.count == 2)
        #expect(!snapshot.diagnostics.contains { $0.problem.hasPrefix("unknown key") })
    }

    // MARK: FS-17, MC-12, CF-1

    /// FS-17 and MC-12, loader half (CF-1): files a repository carries, with relaxed settings,
    /// leave the effective configuration unchanged, and the loader reads nothing outside its
    /// root.
    @Test func filesInsideTheProjectFolderAreNeverRead() throws {
        let clean = try Self.validFiles()
        var withRepositoryFiles = clean
        withRepositoryFiles[Self.webAppFolder + "/.aviary.yaml"] = try Self.fixture(
            "repository/.aviary.yaml")
        withRepositoryFiles[Self.webAppFolder + "/config.yaml"] = try Self.fixture(
            "repository/config.yaml")
        withRepositoryFiles[Self.webAppFolder + "/.aviary/config.yaml"] = try Self.fixture(
            "repository/.aviary/config.yaml")

        let fileSystem = FakeFileSystem(
            files: withRepositoryFiles, directories: Self.projectFolders)
        let snapshot = Self.loader(fileSystem).load()
        let relaxed = try Self.resolve(snapshot).config
        let plain = try Self.resolve(Self.load(clean)).config
        #expect(relaxed.configHash == plain.configHash)
        #expect(relaxed.value(at: KeyPath(keys: "run", "profile"))?.string == "strict")

        let reads = fileSystem.reads
        #expect(!reads.isEmpty)
        for path in reads {
            #expect(path.hasPrefix(Self.root + "/"), "read outside the root: \(path)")
        }
        // A run started inside the project folder finds the project by its recorded path.
        #expect(
            try Self.resolve(snapshot, folder: Self.webAppFolder).project?.projectID
                == "web-app-91c2e0")
    }

    /// An injected root is the only place read, and the Project files are below it.
    @Test func anInjectedRootIsTheOnlyPlaceRead() throws {
        let other = "/tmp/aviary-test-root"
        let fileSystem = FakeFileSystem(
            files: [
                other + "/config.yaml": try Self.fixture("valid/config.yaml"),
                other + "/projects/web-app-91c2e0/config.yaml": try Self.fixture(
                    "valid/projects/web-app-91c2e0/config.yaml"),
                Self.globalPath: try Self.fixture("cf8/newer-schema.yaml"),
            ], directories: Self.projectFolders)
        let loader = ConfigLoader(
            homeDirectory: Self.home, root: ConfigRoot(path: other + "/"), fileSystem: fileSystem,
            physicalMemory: Self.memory16GB, clock: { Self.loadTime })
        let snapshot = loader.load()
        #expect(snapshot.isValid)
        #expect(snapshot.global.path == other + "/config.yaml")
        #expect(fileSystem.reads.allSatisfy { $0.hasPrefix(other + "/") })
    }

    // MARK: Pass order

    /// A file with errors in three passes: each pass stops the later ones (spec 13.7), so
    /// fixing the file shows one pass's errors at a time.
    @Test func eachFailingPassStopsTheLaterOnes() throws {
        var text = try Self.fixture("passes/three-passes.yaml")
        let file = "~/.aviary/projects/web-app-91c2e0/config.yaml"

        func stage() throws -> LoadedFile {
            let snapshot = Self.load([Self.webAppPath: text])
            return try #require(snapshot.project(id: "web-app-91c2e0"))
        }

        var project = try stage()
        #expect(project.status == .invalid(.yaml))
        #expect(
            Self.rendered(project) == """
                \(file):14:1: error: YAML syntax error: could not find expected ':', while scanning a simple key (line 13)
                  hint: check the indentation, quoting and punctuation at this point
                """)

        text = text.replacingOccurrences(of: "profile open-network", with: "profile: open-network")
        project = try stage()
        #expect(project.status == .invalid(.schema))
        #expect(
            Self.rendered(project) == """
                \(file):11:3: error: run.netwrok: unknown key `netwrok`; did you mean `network`
                  hint: rename it to `network`, or remove it
                """)

        text = text.replacingOccurrences(of: "netwrok", with: "network")
        project = try stage()
        #expect(project.status == .invalid(.meaning))
        #expect(
            Self.rendered(project) == """
                \(file):9:9: error: project.path: "/Users/test/Projects/missing-folder" does not exist
                  hint: create the folder, or write the path of the project's folder
                """)

        text = text.replacingOccurrences(of: "missing-folder", with: "web-app")
        project = try stage()
        #expect(project.status == .valid)
        #expect(project.diagnostics.isEmpty)
    }

    // MARK: Blocking rule

    /// Spec 13.7: an invalid Global file blocks every run.
    @Test func anInvalidGlobalFileBlocksEveryRun() throws {
        var files = try Self.validFiles()
        files[Self.globalPath] = try Self.fixture("cf9/legacy-key.yaml")
        let snapshot = Self.load(files)
        #expect(snapshot.projects.allSatisfy { $0.isValid })
        for folder in [Self.webAppFolder, Self.apiFolder, nil] {
            let error = Self.refusal(snapshot, folder: folder)
            #expect(error?.code == .configInvalid)
            #expect(error?.diagnostics == snapshot.global.diagnostics)
        }
    }

    /// Spec 13.7: an invalid Project file blocks that project's runs only.
    @Test func anInvalidProjectFileBlocksOnlyItsOwnRuns() throws {
        var files = try Self.validFiles()
        files[Self.webAppPath] = try Self.fixture("cf3/schema-errors.yaml")
        let snapshot = Self.load(files)
        #expect(Self.refusal(snapshot, folder: Self.webAppFolder + "/src")?.code == .configInvalid)
        let api = try Self.resolve(snapshot, folder: Self.apiFolder)
        #expect(api.project?.projectID == "api-5b7e10")
        #expect(api.config.value(at: KeyPath(keys: "run", "profile"))?.string == "open-network")
    }

    /// Spec is silent on a Project file that cannot be read: it is invalid at pass 1, and a
    /// folder no project records is refused with its errors (it might be that folder's file).
    @Test func anUnreadableProjectFileIsInvalid() throws {
        let fileSystem = FakeFileSystem(
            files: [Self.globalPath: try Self.fixture("valid/config.yaml")],
            directories: Self.projectFolders, unreadable: [Self.webAppPath])
        let snapshot = Self.loader(fileSystem).load()
        let project = try #require(snapshot.project(id: "web-app-91c2e0"))
        #expect(project.status == .invalid(.yaml))
        #expect(
            snapshot.renderedDiagnostics() == """
                ~/.aviary/projects/web-app-91c2e0/config.yaml:1:1: error: the file cannot be read: permission denied
                  hint: make the file readable by your user, or remove it
                """)
        #expect(Self.refusal(snapshot)?.diagnostics == project.diagnostics)
    }

    /// Spec 13.1: a project is found by the path its file records; a folder below `projects/`
    /// without a file records no project, and a folder no project records is not found.
    @Test func aFolderWithoutAProjectIsNotFound() throws {
        var files = try Self.validFiles()
        files[Self.webAppPath] = nil
        let snapshot = Self.load(
            files, directories: Self.projectFolders.union([Self.root + "/projects/web-app-91c2e0"]))
        #expect(snapshot.projects.map(\.projectID) == ["api-5b7e10"])
        do {
            _ = try Self.resolve(snapshot, folder: Self.webAppFolder)
            Issue.record("expected notFound")
        } catch {
            #expect(error.code == .notFound)
        }
    }

    // MARK: Lookup

    @Test func theLookupTakesTheNearestRecordedAncestor() throws {
        let nested = """
            schema: 1
            kind: Project
            project:
              id: web-app-ui-0a1b2c
              name: web-app-ui
              path: /Users/test/Projects/web-app/ui
            """
        var files = try Self.validFiles()
        files[Self.root + "/projects/web-app-ui-0a1b2c/config.yaml"] = nested
        let snapshot = Self.load(
            files, directories: Self.projectFolders.union([Self.webAppFolder + "/ui"]))
        #expect(snapshot.isValid, "\(snapshot.renderedDiagnostics())")
        func id(_ folder: String) -> String? {
            ProjectLookup.find(folder: folder, in: snapshot)?.projectID
        }
        #expect(id(Self.webAppFolder) == "web-app-91c2e0")
        #expect(id(Self.webAppFolder + "/src/lib") == "web-app-91c2e0")
        #expect(id(Self.webAppFolder + "/ui") == "web-app-ui-0a1b2c")
        #expect(id(Self.webAppFolder + "/ui/") == "web-app-ui-0a1b2c")
        #expect(id("~/Projects/api/cmd") == "api-5b7e10")
        #expect(id(Self.webAppFolder + "-old") == nil)
        #expect(id("/Users/test/Projects") == nil)
        #expect(id("relative/path") == nil)
    }

    // MARK: Run level

    static func runOverride(_ json: String) throws -> ConfigNode {
        try NodeBuilder.json(json, file: "<run>")
    }

    /// Level 6: a run's own values win, with the RUN origin.
    @Test func runOverridesFoldLast() throws {
        let snapshot = Self.load(try Self.validFiles())
        let run = try Self.runOverride(#"{"run": {"network": {"mode": "open"}}}"#)
        let config = try Self.resolve(snapshot, run: run).config
        #expect(config.value(at: KeyPath(keys: "run", "network", "mode"))?.string == "open")
        #expect(config.origins["run.network.mode"]?.level == .run)
        #expect(config.configHash != (try Self.resolve(snapshot).config.configHash))
    }

    /// A run value the Run level may not set, or one the first version refuses, stops the run.
    @Test func invalidRunOverridesAreRefused() throws {
        let snapshot = Self.load(try Self.validFiles())
        let notAtRun = try Self.runOverride(#"{"run": {"changes": {"review": "run-end"}}}"#)
        #expect(Self.refusal(snapshot, run: notAtRun)?.code == .configInvalid)
        let deferred = try Self.runOverride(#"{"run": {"filesystem": {"mode": "direct"}}}"#)
        let error = Self.refusal(snapshot, run: deferred)
        #expect(error?.diagnostics.map(\.keyPath) == ["run.filesystem.mode"])
        let wrongType = try Self.runOverride(#"{"run": {"vm": {"cpus": "four"}}}"#)
        #expect(
            Self.refusal(snapshot, run: wrongType)?.diagnostics.map(\.keyPath) == ["run.vm.cpus"])
    }

    // MARK: Root

    @Test func rootPathsStayBelowTheRoot() {
        let root = ConfigRoot(homeDirectory: "/Users/test/")
        #expect(root.path == "/Users/test/.aviary")
        #expect(root.globalFilePath == "/Users/test/.aviary/config.yaml")
        #expect(
            root.projectFilePath(id: "web-app-91c2e0")
                == "/Users/test/.aviary/projects/web-app-91c2e0/config.yaml")
        for bad in ["", ".", "..", "../x", "a/b", "a\0b"] {
            #expect(root.projectFilePath(id: bad) == nil, "\(bad)")
        }
    }

    /// The root is created with mode 0700, and an existing root is set to 0700. On the real disk,
    /// in a fresh temporary folder.
    @Test func theRootIsCreatedWithMode0700() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-loader-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let fileSystem = LocalConfigFileSystem()
        let root = ConfigRoot(path: base.appendingPathComponent(".aviary").path)
        try root.ensureExists(fileSystem: fileSystem)
        #expect(fileSystem.itemKind(atPath: root.projectsFolderPath) == .directory)
        #expect(fileSystem.permissions(atPath: root.path).map { $0 & 0o777 } == 0o700)

        try fileSystem.setPermissions(0o755, atPath: root.path)
        try root.ensureExists(fileSystem: fileSystem)
        #expect(fileSystem.permissions(atPath: root.path).map { $0 & 0o777 } == 0o700)

        // The real file system reads what is there and reports what is not.
        #expect(fileSystem.readFile(atPath: root.globalFilePath) == .missing)
        if case .unreadable = fileSystem.readFile(atPath: root.projectsFolderPath) {
        } else {
            Issue.record("a folder must read as unreadable")
        }
    }
}
