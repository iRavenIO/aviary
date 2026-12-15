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

    /// Files, folders and symbolic links in memory. Every read of a file or a folder listing is
    /// recorded, so a test can show what the loader looked at. `readFile` follows links, as the
    /// real `FileManager` read does; the no-follow calls never do.
    final class FakeFileSystem: ConfigFileSystem {
        struct State {
            var files: [String: Data] = [:]
            var unreadable: Set<String> = []
            var directories: Set<String> = []
            var permissions: [String: Int] = [:]
            var reads: [String] = []
            /// Symbolic links: path to target.
            var links: [String: String] = [:]
            var ignoresCase = false
        }

        let state = Mutex(State())

        init(
            files: [String: String], directories: Set<String> = [], unreadable: Set<String> = [],
            links: [String: String] = [:], ignoresCase: Bool = false
        ) {
            state.withLock { state in
                state.links = links
                state.ignoresCase = ignoresCase
                for path in links.keys {
                    Self.addParents(of: path, to: &state.directories)
                }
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

        /// `path` with every link on it followed.
        static func resolved(_ path: String, links: [String: String]) -> String {
            var current = path
            for _ in 0..<8 {
                guard
                    let link = links.keys.first(where: {
                        current == $0 || current.hasPrefix($0 + "/")
                    }), let target = links[link]
                else { return current }
                current = target + current.dropFirst(link.count)
            }
            return current
        }

        func readFile(atPath path: String) -> ConfigFileRead {
            let target = state.withLock { Self.resolved(path, links: $0.links) }
            return readFileWithoutFollowingLinks(atPath: target, recordingAs: path)
        }

        func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead {
            readFileWithoutFollowingLinks(atPath: path, recordingAs: path)
        }

        func linkKind(atPath path: String) -> StoreItemKind {
            state.withLock { state in
                if state.links[path] != nil { return .symbolicLink }
                if state.directories.contains(path) { return .directory }
                if state.files[path] != nil || state.unreadable.contains(path) { return .file }
                return .missing
            }
        }

        func namesIgnoreCase(atPath path: String) -> Bool { state.withLock { $0.ignoresCase } }

        private func readFileWithoutFollowingLinks(atPath path: String, recordingAs shown: String)
            -> ConfigFileRead
        {
            state.withLock { state in
                state.reads.append(shown)
                if state.links[path] != nil {
                    return .unreadable(reason: "it is a symbolic link")
                }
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
                let path = Self.resolved(path, links: state.links)
                guard state.directories.contains(path) else { return nil }
                let prefix = path == "/" ? "/" : path + "/"
                let all =
                    Array(state.files.keys) + state.directories + state.unreadable
                    + Array(state.links.keys)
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
    /// Amendment C59 changed it: `agents.codex.enabled` is no longer overlaid to false.
    /// Amendment C66 changed it: `run.agent.skipPermissions` defaults to true.
    /// Next version plan A7 changed it: the context and auto defaults are gone.
    /// Next version plan E4 changed it: `run.filesystem.syncFromMac` defaults to true.
    /// Task K3 changed it: `images.containerCacheLimitGiB` defaults to 20.
    static let frozenWebAppHash =
        "15850b6801be7cdee5aae2a892e131129e4bdeda452dc7a18166f113bc89bd6f"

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
        // Direct mount is built (W2); a root guest user is still refused.
        let deferred = try Self.runOverride(#"{"run": {"guest": {"user": "root"}}}"#)
        let error = Self.refusal(snapshot, run: deferred)
        #expect(error?.diagnostics.map(\.keyPath) == ["run.guest.user"])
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

// MARK: - Review fixes

extension LoaderTests {
    // MARK: Empty sections (M1)

    /// Spec 13.3: maps merge key by key, so an empty section sets no key. A file validation
    /// accepts must not make the fold refuse every run.
    @Test func emptySectionsDoNotBlockRuns() throws {
        let global = """
            schema: 1
            kind: Global
            run:
              network: {}
              filesystem: {}
            app: {}
            vm:
              warm: {}
            agents:
              codex: {}
            """
        var files = try Self.validFiles()
        files[Self.globalPath] = global
        files[Self.webAppPath] = try Self.fixture("valid/projects/web-app-91c2e0/config.yaml")
            .replacingOccurrences(
                of: "image:\n  packages:\n    apt:\n      - jq\n", with: "image: {}\n")
        let snapshot = Self.load(files)
        #expect(snapshot.isValid, "\(snapshot.renderedDiagnostics())")
        let config = try Self.resolve(snapshot).config
        let defaultsOnly = try RunConfigResolver.builder.build([
            LevelInput(level: .default, tree: V1Defaults.tree(physicalMemory: Self.memory16GB))
        ]).config
        #expect(
            config.value(at: KeyPath(keys: "run", "network", "mode"))
                == defaultsOnly.value(at: KeyPath(keys: "run", "network", "mode")))
        #expect(
            try Self.resolve(snapshot, folder: nil).config.configHash == defaultsOnly.configHash)
    }

    /// The fold accepts an empty mapping where the key table has the section, refuses one
    /// where it has none, and every refusal it reports carries a hint (spec 13.7).
    @Test func theFoldAcceptsEmptySectionsAndHintsItsRefusals() throws {
        func fold(_ json: String, at level: ConfigLevel) throws -> FoldResult {
            PrecedenceFold.fold([
                LevelInput(level: level, tree: try NodeBuilder.json(json, file: "<test>"))
            ])
        }
        #expect(try fold(#"{"run": {}, "vm": {"warm": {}}}"#, at: .global).refused.isEmpty)
        #expect(try fold(#"{"image": {}}"#, at: .project).refused.isEmpty)
        let unknown = try fold(#"{"nonsense": {}}"#, at: .global).refused
        #expect(unknown.map(\.path.description) == ["nonsense"])

        let snapshot = Self.load(try Self.validFiles())
        let notAtRun = try Self.runOverride(#"{"run": {"changes": {"review": "run-end"}}}"#)
        let error = try #require(Self.refusal(snapshot, run: notAtRun))
        #expect(!error.diagnostics.isEmpty)
        #expect(error.diagnostics.allSatisfy { $0.hint == RefusedValue.notAtThisLevelHint })
    }

    // MARK: Links (M2)

    /// A Project folder in `~/.aviary` that is a link into the project is an invalid file: the
    /// loader reads nothing through it (spec 13.1, MC-12) and the project's runs are refused.
    @Test func aLinkedProjectFolderIsInvalidNotFollowed() throws {
        let inProject = Self.webAppFolder + "/.aviary"
        var files = try Self.validFiles()
        files[Self.webAppPath] = nil
        files[inProject + "/config.yaml"] = try Self.fixture(
            "valid/projects/web-app-91c2e0/config.yaml")
        let fileSystem = FakeFileSystem(
            files: files, directories: Self.projectFolders,
            links: [Self.root + "/projects/web-app-91c2e0": inProject])
        let snapshot = Self.loader(fileSystem).load()
        let project = try #require(snapshot.project(id: "web-app-91c2e0"))
        #expect(project.status == .invalid(.yaml))
        #expect(
            Self.rendered(project) == """
                ~/.aviary/projects/web-app-91c2e0/config.yaml:1:1: error: ~/.aviary/projects/web-app-91c2e0 is a symbolic link; Aviary does not follow links in its settings folder
                  hint: replace the link with the real folder
                """)
        #expect(Self.refusal(snapshot)?.code == .configInvalid)
        for path in fileSystem.reads {
            #expect(path.hasPrefix(Self.root + "/"), "read outside the root: \(path)")
        }
    }

    /// The Global file as a link is invalid too, so every run is refused.
    @Test func aLinkedGlobalFileIsInvalidNotFollowed() throws {
        let elsewhere = Self.webAppFolder + "/global.yaml"
        var files = try Self.validFiles()
        files[Self.globalPath] = nil
        files[elsewhere] = try Self.fixture("valid/config.yaml")
        let fileSystem = FakeFileSystem(
            files: files, directories: Self.projectFolders, links: [Self.globalPath: elsewhere])
        let snapshot = Self.loader(fileSystem).load()
        #expect(snapshot.global.status == .invalid(.yaml))
        #expect(
            Self.rendered(snapshot.global) == """
                ~/.aviary/config.yaml:1:1: error: the file is a symbolic link; Aviary does not follow links in its settings folder
                  hint: replace the link with the real file
                """)
        #expect(Self.refusal(snapshot, folder: Self.apiFolder)?.code == .configInvalid)
        #expect(!fileSystem.reads.contains(elsewhere))
    }

    // MARK: Share boundary (M3)

    /// On a volume that ignores case, `project.path` in another case is still the home folder.
    @Test func theShareBoundaryIgnoresCaseWhereTheVolumeDoes() throws {
        var files = try Self.validFiles()
        files[Self.webAppPath] = try Self.fixture("valid/projects/web-app-91c2e0/config.yaml")
            .replacingOccurrences(
                of: "path: /Users/test/Projects/web-app", with: "path: /users/TEST")
        for ignoresCase in [true, false] {
            let snapshot = Self.loader(
                FakeFileSystem(
                    files: files, directories: Self.projectFolders, ignoresCase: ignoresCase)
            ).load()
            let project = try #require(snapshot.project(id: "web-app-91c2e0"))
            #expect(project.status == .invalid(.meaning))
            let problem = project.diagnostics.first?.problem ?? ""
            #expect(problem.contains("is the home folder") == ignoresCase, "\(problem)")
        }
    }

    /// `storage.root` from the Global file is refused as a project root both ways (9.13).
    @Test func theShareBoundaryUsesTheGlobalStorageRoot() throws {
        var files = try Self.validFiles()
        files[Self.globalPath] =
            try Self.fixture("valid/config.yaml")
            + "storage:\n  root: ~/Projects/web-app/data\n"
        let snapshot = Self.load(files)
        #expect(snapshot.global.isValid, "\(snapshot.renderedDiagnostics())")
        let project = try #require(snapshot.project(id: "web-app-91c2e0"))
        #expect(project.status == .invalid(.meaning))
        #expect(
            project.diagnostics.first?.problem
                == "\"/Users/test/Projects/web-app\" contains the data folder (storage.root), "
                + "which a project can't share")
        #expect(snapshot.project(id: "api-5b7e10")?.isValid == true)
    }

    // MARK: One Project file per project (L1)

    /// Two Project files recording one path are both invalid, each naming the other.
    @Test func twoProjectFilesWithOnePathAreBothInvalid() throws {
        let copyPath = Self.root + "/projects/aaa-000000/config.yaml"
        var files = try Self.validFiles()
        files[copyPath] = try Self.fixture("valid/projects/web-app-91c2e0/config.yaml")
            .replacingOccurrences(of: "id: web-app-91c2e0", with: "id: aaa-000000")
        let snapshot = Self.load(files)
        let webApp = try #require(snapshot.project(id: "web-app-91c2e0"))
        let copy = try #require(snapshot.project(id: "aaa-000000"))
        #expect(webApp.status == .invalid(.meaning))
        #expect(copy.status == .invalid(.meaning))
        #expect(
            Self.rendered(copy) == """
                ~/.aviary/projects/aaa-000000/config.yaml:7:9: error: project.path: "/Users/test/Projects/web-app" is also the project path of ~/.aviary/projects/web-app-91c2e0/config.yaml
                  hint: keep one Project file per project folder; remove the other file, or change one of the two paths
                """)
        #expect(
            webApp.diagnostics.first?.problem.hasSuffix(
                "~/.aviary/projects/aaa-000000/config.yaml") == true)
        #expect(Self.refusal(snapshot)?.code == .configInvalid)
        #expect(throws: Never.self) { try Self.resolve(snapshot, folder: Self.apiFolder) }
    }

    /// `project.id` must be the name of the file's folder.
    @Test func aProjectIDOtherThanItsFolderNameIsInvalid() throws {
        var files = try Self.validFiles()
        files[Self.webAppPath] = try Self.fixture("valid/projects/web-app-91c2e0/config.yaml")
            .replacingOccurrences(of: "id: web-app-91c2e0", with: "id: other-123456")
        let snapshot = Self.load(files)
        let project = try #require(snapshot.project(id: "web-app-91c2e0"))
        #expect(project.status == .invalid(.meaning))
        #expect(
            Self.rendered(project) == """
                ~/.aviary/projects/web-app-91c2e0/config.yaml:5:7: error: project.id: "other-123456" is not the name of the file's folder, "web-app-91c2e0"
                  hint: set project.id to web-app-91c2e0, or move the file to projects/other-123456/config.yaml
                """)
    }

    // MARK: Unreadable Project files and ancestors (L2)

    /// A Project file whose path is unknown may record a folder inside an ancestor project, so
    /// a run there is refused; a run at the ancestor project's own folder is not.
    @Test func anUnreadableProjectFileBlocksRunsBelowAnAncestorProject() throws {
        let fileSystem = FakeFileSystem(
            files: try Self.validFiles(), directories: Self.projectFolders,
            unreadable: [Self.root + "/projects/ui-0a1b2c/config.yaml"])
        let snapshot = Self.loader(fileSystem).load()
        let unreadable = try #require(snapshot.project(id: "ui-0a1b2c"))
        let error = try #require(Self.refusal(snapshot, folder: Self.webAppFolder + "/ui"))
        #expect(error.code == .configInvalid)
        #expect(error.diagnostics == unreadable.diagnostics)
        #expect(
            try Self.resolve(snapshot, folder: Self.webAppFolder).project?.projectID
                == "web-app-91c2e0")
    }

    // MARK: Agent and BaseImage files (L6)

    /// `agents/*.yaml` and `bases/*.yaml` are listed and refused with the version gate's
    /// message; they never change a run's configuration.
    @Test func agentAndBaseImageFilesAreRefusedByTheVersionGate() throws {
        let clean = try Self.validFiles()
        var files = clean
        files[Self.root + "/agents/claude-code.yaml"] = """
            schema: 1
            kind: Agent
            id: claude-code
            run:
              vm:
                profile: large
            """
        files[Self.root + "/bases/company.yaml"] = "not: [valid"
        files[Self.root + "/agents/notes.txt"] = "ignored"
        let snapshot = Self.load(files)
        #expect(!snapshot.isValid)
        #expect(
            snapshot.deferredKindFiles.map(\.path) == [
                Self.root + "/agents/claude-code.yaml", Self.root + "/bases/company.yaml",
            ])
        #expect(snapshot.deferredKindFiles.allSatisfy { $0.status == .invalid(.meaning) })
        let agentRule = try #require(VersionGate.rules.first { $0.id == "kind-agent" })
        let baseRule = try #require(VersionGate.rules.first { $0.id == "kind-baseimage" })
        let agent = try #require(snapshot.deferredKindFiles.first)
        #expect(agent.diagnostics.count == 1)
        #expect(agent.diagnostics.first?.line == 2)
        #expect(agent.diagnostics.first?.problem.contains(VersionGate.notAvailable) == true)
        #expect(agent.diagnostics.first?.problem.contains(agentRule.feature) == true)
        #expect(agent.diagnostics.first?.hint == agentRule.instead)
        #expect(snapshot.deferredKindFiles.last?.diagnostics.first?.hint == baseRule.instead)
        #expect(
            try Self.resolve(snapshot).config.configHash
                == (try Self.resolve(Self.load(clean)).config.configHash))
    }
}
