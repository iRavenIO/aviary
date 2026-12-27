import AviaryKit
import Foundation

/// The three validation passes, in order.
public enum ValidationPass: Int, Sendable, Hashable, Comparable, CaseIterable, Codable {
    /// 1. YAML: core schema, UTF-8, at most 1 MiB, no duplicate keys, no custom tags.
    case yaml = 1
    /// 2. Schema: the JSON Schema of the file's kind and schema version.
    case schema = 2
    /// 3. Meaning: cross-key checks.
    case meaning = 3

    public static func < (lhs: ValidationPass, rhs: ValidationPass) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// The result of validating one file's text.
public struct FileValidation: Sendable, Equatable {
    /// The pass that failed, or `nil` when the file is valid.
    public let failedPass: ValidationPass?
    /// Every finding of the failed pass, in file order (line, column, key path). Empty when the
    /// file is valid.
    public let diagnostics: [Diagnostic]
    /// The document, only when the file is valid: an invalid file is never partly used.
    public let document: ConfigDocument?
    /// One sentence for each retired key the file held (`RetiredKeys`); the key was ignored.
    public var notices: [String] = []

    /// True when every pass accepted the file.
    public var isValid: Bool { failedPass == nil }
}

/// One configuration file as the loader found it.
public struct LoadedFile: Sendable, Equatable {
    /// Whether the file is there and usable.
    public enum Status: Sendable, Equatable {
        /// No file at the path. For the Global file the built-in defaults apply.
        case missing
        /// The file failed this pass (or could not be read, which counts as pass 1).
        case invalid(ValidationPass)
        /// Every pass accepted the file.
        case valid
    }

    /// The file's absolute path, built from the configuration root.
    public let path: String
    /// The kind its place in the root gives it.
    public let kind: ConfigKind
    /// For a Project file, the folder name below `projects/`; `nil` for the Global file.
    public let projectID: String?
    public let status: Status
    /// Every finding, in file order. Empty for a missing or valid file.
    public let diagnostics: [Diagnostic]
    /// The document, only when the file is valid.
    public let document: ConfigDocument?
    /// For a Project file that passed the YAML pass, its `project.path` made absolute and
    /// lexically clean. Used only to find which project a folder belongs to, so that an invalid
    /// Project file still blocks its own project's runs; never used as a setting.
    public let recordedProjectPath: String?
    /// One sentence for each retired key the file held; the key was ignored.
    public var notices: [String] = []

    /// True when the file is there and valid.
    public var isValid: Bool { status == .valid }
    /// True when the file is there and invalid.
    public var isInvalid: Bool {
        if case .invalid = status { return true }
        return false
    }
}

/// A Project file of the root and the `project.path` it records.
public struct RecordedProject: Sendable, Equatable {
    /// The Project file's absolute path.
    public let filePath: String
    /// Its `project.path`, made absolute and lexically clean.
    public let projectPath: String

    /// A Project file and the path it records.
    public init(filePath: String, projectPath: String) {
        self.filePath = filePath
        self.projectPath = projectPath
    }
}

/// What validating one file needs from the rest of the root (pass 3).
public struct RootNeighbours: Sendable, Equatable {
    /// The other Project files of the root, with the path each records.
    public var projects: [RecordedProject]
    /// `storage.root` as the valid Global file sets it, or `nil` for the built-in default.
    public var storageRoot: String?

    /// The rest of the root from its parts.
    public init(projects: [RecordedProject] = [], storageRoot: String? = nil) {
        self.projects = projects
        self.storageRoot = storageRoot
    }

    /// The paths the other projects record.
    public var projectPaths: [String] { projects.map(\.projectPath) }
}

/// Every configuration file of a root, loaded and validated at one moment.
public struct ConfigSnapshot: Sendable, Equatable {
    /// The root the files were read from.
    public let root: ConfigRoot
    /// The home folder, for showing paths with `~`.
    public let homeDirectory: String
    /// The Global file, `<root>/config.yaml`.
    public let global: LoadedFile
    /// The Project files, `<root>/projects/<id>/config.yaml`, ordered by id. A folder below
    /// `projects/` without a `config.yaml` records no project and is not listed.
    public let projects: [LoadedFile]
    /// The Agent files (`agents/*.yaml`), then the BaseImage files (`bases/*.yaml`), each by
    /// name. The first version refuses every one with the version gate's message, so
    /// `config validate` shows them; they never take part in a run's configuration.
    public let deferredKindFiles: [LoadedFile]
    /// When the files were read, from the injected clock.
    public let loadedAt: Date
    /// The policy: none, active or invalid. Without a policy file it is
    /// `PolicyState.absent`, and nothing else of the snapshot changes.
    public let policy: PolicyState
    /// The policy every check meets; nil only without a policy file. A file that is not valid
    /// leaves the last valid policy in force (`LastPolicy`).
    public let policyInForce: PolicyDocument?
    /// The server in force (ADR 0015).
    public let server: ServerSetting
    /// Why nothing new starts though the policy could; nil when nothing is in the way.
    public let startRefusal: StartRefusal?

    /// The Global file first, then the Project files by id, then the Agent and BaseImage files.
    public var files: [LoadedFile] { [global] + projects + deferredKindFiles }

    /// `storage.root` as the Global file sets it, when that file is valid; `nil` otherwise,
    /// meaning the built-in default.
    public var storageRoot: String? {
        global.document?.node(at: KeyPath(keys: "storage", "root"))?.string
    }

    /// What validating the file at `filePath` needs from the rest of this root: every other
    /// Project file whose path is known, and `storage.root`.
    public func neighbours(ofFile filePath: String) -> RootNeighbours {
        RootNeighbours(
            projects: projects.compactMap { file in
                guard file.path != filePath, let path = file.recordedProjectPath else {
                    return nil
                }
                return RecordedProject(filePath: file.path, projectPath: path)
            },
            storageRoot: storageRoot)
    }

    /// Every diagnostic of every file, the Global file first, each file's in file order.
    public var diagnostics: [Diagnostic] { files.flatMap(\.diagnostics) }

    /// True when no file is invalid.
    public var isValid: Bool { !files.contains(where: \.isInvalid) }

    /// The Project file with folder name `id`, if loaded.
    public func project(id: String) -> LoadedFile? { projects.first { $0.projectID == id } }

    /// The diagnostics in the text form, one finding after another, paths in the
    /// home folder shown with `~`.
    public func renderedDiagnostics() -> String {
        ConfigLoader.render(diagnostics, homeDirectory: homeDirectory)
    }
}

/// Reads the configuration files and validates each one with the three passes.
///
/// Files are found only at paths `ConfigRoot` builds: the Global file and one Project file per
/// folder below `projects/`. Nothing inside a project folder is read. The home
/// folder, the file system, the physical memory and the clock are injected, so a test never
/// reads the real home folder.
///
/// Order of the checks, and the stop rule. Validation "runs ... in three passes, and
/// stops at the first failing pass". Every finding of the failing pass is reported; a later
/// pass does not run, because it relies on what the earlier one guarantees.
/// - Pass 1: `YAMLPass`. A file that cannot be read fails here.
/// - Pass 2: `SchemaVersionGate` first: a file of another schema number cannot be checked
///   against this version's schemas, so its finding is the only one. Then `LegacyKeys` and
///   `SchemaPass` together; a schema "unknown key" finding at or above a revision-1 key is left
///   out, since the revision-1 finding names the same key with its replacement.
/// - Pass 3: `VersionGate` (the first version's scope) and `MeaningPass` together. The gate
///   needs the schema pass to have run (it ignores values of the wrong type); its values are
///   valid by the schema, so a refusal is not a pass 2 failure. Running the meaning pass beside
///   it keeps the same-file contradictions visible, though each involves a value
///   the gate also refuses.
public struct ConfigLoader: Sendable {
    /// The base definitions of the first version: `ubuntu-24.04` only (`image.base`;
    /// macOS bases and BaseImage files are deferred).
    public static let firstVersionBases = [BaseDefinition(name: "ubuntu-24.04", os: "linux")]

    /// The configuration root.
    public let root: ConfigRoot
    /// The user's home folder: expands `~` and shortens paths in messages.
    public let homeDirectory: String
    /// The file system.
    public let fileSystem: any ConfigFileSystem
    /// The Mac's physical memory in bytes, for the defaults level.
    public let physicalMemory: UInt64
    /// The clock, for `ConfigSnapshot.loadedAt`.
    public let clock: @Sendable () -> Date
    /// The base definitions `image.base` may name.
    public let baseDefinitions: [BaseDefinition]
    /// The administrator's policy file, or `nil` when no system place is
    /// read. Only the constructors of this Mac pass `ConfigRoot.systemPolicyPath`, so no test
    /// reads the real file. The person's file is `<root>/policy.yaml`.
    public let systemPolicyPath: String?
    /// The policy of the server somebody is signed in to (ADR 0015); nil in a program that does
    /// not keep it.
    public let serverPolicy: (any ServerPolicyReading)?
    /// The administrator's `managed.yaml`, or nil when none is read, as in every test.
    public let managedPath: String?
    /// The last valid policy this loader and its copies have read.
    let lastPolicy = LastPolicy()

    /// A loader over `fileSystem`, reading `root` (by default `~/.aviary` in `homeDirectory`).
    public init(
        homeDirectory: String,
        root: ConfigRoot? = nil,
        fileSystem: any ConfigFileSystem,
        physicalMemory: UInt64,
        clock: @escaping @Sendable () -> Date,
        baseDefinitions: [BaseDefinition] = ConfigLoader.firstVersionBases,
        systemPolicyPath: String? = nil,
        serverPolicy: (any ServerPolicyReading)? = nil,
        managedPath: String? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.root = root ?? ConfigRoot(homeDirectory: homeDirectory)
        self.fileSystem = fileSystem
        self.physicalMemory = physicalMemory
        self.clock = clock
        self.baseDefinitions = baseDefinitions
        self.systemPolicyPath = systemPolicyPath
        self.serverPolicy = serverPolicy
        self.managedPath = managedPath
    }

    /// The loader of this Mac: the real home folder and file system. Never used by tests.
    public static func forThisMac(root: ConfigRoot? = nil) -> ConfigLoader {
        ConfigLoader(
            homeDirectory: NSHomeDirectory(), root: root, fileSystem: LocalConfigFileSystem(),
            physicalMemory: ProcessInfo.processInfo.physicalMemory, clock: { Date() },
            systemPolicyPath: ConfigRoot.systemPolicyPath,
            managedPath: ServerSettingSource.managedPath)
    }

    // MARK: Loading

    /// Reads and validates every file of the root.
    public func load() -> ConfigSnapshot {
        var parsedProjects: [(id: String, path: String, parsed: Parsed)] = []
        let names = (fileSystem.directoryEntries(atPath: root.projectsFolderPath) ?? []).sorted()
        for name in names {
            guard let path = root.projectFilePath(id: name) else { continue }
            let parsed = readConfig(atPath: path)
            // A project is found by the path its file records, so a folder with no
            // Project file records no project.
            if parsed.isMissing { continue }
            parsedProjects.append((name, path, parsed))
        }

        // Pass 1 for every Project file first: the meaning pass of each file needs the paths
        // of all known projects (`image.files.from` must not be inside any of them), and each
        // Project file's path must be its own.
        let recorded = parsedProjects.map { item in
            recordedPath(of: item.parsed).map {
                RecordedProject(filePath: item.path, projectPath: $0)
            }
        }

        let global = finish(
            readConfig(atPath: root.globalFilePath), path: root.globalFilePath, kind: .global,
            projectID: nil,
            neighbours: RootNeighbours(projects: recorded.compactMap { $0 }))
        let storageRoot = global.document?.node(at: KeyPath(keys: "storage", "root"))?.string
        var projects: [LoadedFile] = []
        for (index, item) in parsedProjects.enumerated() {
            let others = recorded.enumerated().compactMap { $0.offset == index ? nil : $0.element }
            projects.append(
                finish(
                    item.parsed, path: item.path, kind: .project, projectID: item.id,
                    neighbours: RootNeighbours(projects: others, storageRoot: storageRoot)))
        }
        let own = PolicySource(
            systemPath: systemPolicyPath, personPath: root.policyFilePath, fileSystem: fileSystem
        ).load()
        let settingSource = ServerSettingSource(managedPath: managedPath, fileSystem: fileSystem)
        let setting = settingSource.setting(global: global)
        let read = serverPolicy?.read(following: setting.address)
        let server = read?.layer ?? .none
        let refusal = settingSource.refusal(setting, signedIn: read?.signedIn)
        let policy = PolicySource.combine(server: server, own: own)
        var held: String?
        if case .active(let active, _) = server { held = active.sha384 }
        return ConfigSnapshot(
            root: root, homeDirectory: homeDirectory, global: global, projects: projects,
            deferredKindFiles: loadDeferredKindFiles(), loadedAt: clock(),
            policy: policy, policyInForce: lastPolicy.inForce(policy, server: held),
            server: setting, startRefusal: refusal)
    }

    /// Reads and validates the one file at `path`, as a file of `expectedKind` (or of the kind
    /// it declares when `nil`), with `neighbours` the rest of the root. A file of the root is
    /// read without following links; a file outside it as the person named it.
    public func loadFile(
        atPath path: String, expectedKind: ConfigKind?,
        neighbours: RootNeighbours = RootNeighbours()
    ) -> FileValidation {
        if let kind = root.deferredKind(ofFile: path) {
            let file = deferredKindFile(readConfig(atPath: path), path: path, kind: kind)
            return FileValidation(
                failedPass: file.isInvalid ? .meaning : nil, diagnostics: file.diagnostics,
                document: nil)
        }
        let parsed =
            root.folders(forFile: path) != nil
            ? readConfig(atPath: path) : parse(fileSystem.readFile(atPath: path), filePath: path)
        guard case .parsed(let document) = parsed else {
            return FileValidation(
                failedPass: parsed.isMissing ? nil : .yaml, diagnostics: parsed.diagnostics,
                document: nil)
        }
        return validate(document, expectedKind: expectedKind, neighbours: neighbours)
    }

    // MARK: Validation

    /// The three passes over `data`, the exact bytes of the file at `filePath`, read as a file
    /// of `expectedKind` (or of the kind it declares when `nil`). `projectPaths` are the paths
    /// of the other known projects.
    public func validate(
        _ data: Data, filePath: String, expectedKind: ConfigKind?,
        neighbours: RootNeighbours = RootNeighbours()
    ) -> FileValidation {
        switch YAMLPass.run(data, fileURL: URL(fileURLWithPath: filePath)) {
        case .invalid(let diagnostics):
            return FileValidation(
                failedPass: .yaml, diagnostics: Self.inFileOrder(diagnostics), document: nil)
        case .document(let document):
            return validate(document, expectedKind: expectedKind, neighbours: neighbours)
        }
    }

    /// Passes 2 and 3 over a document that passed pass 1.
    public func validate(
        _ document: ConfigDocument, expectedKind: ConfigKind?,
        neighbours: RootNeighbours = RootNeighbours()
    ) -> FileValidation {
        // Retired keys are taken out first, with a notice each.
        let stripped = RetiredKeys.strip(document)
        var result = validateStripped(
            stripped.document, expectedKind: expectedKind, neighbours: neighbours)
        result.notices = stripped.notices
        return result
    }

    private func validateStripped(
        _ document: ConfigDocument, expectedKind: ConfigKind?, neighbours: RootNeighbours
    ) -> FileValidation {
        let schemaFindings = Self.schemaPass(document, expectedKind: expectedKind)
        if !schemaFindings.isEmpty {
            return FileValidation(failedPass: .schema, diagnostics: schemaFindings, document: nil)
        }
        let context = MeaningContext(
            homeDirectory: homeDirectory, projectPaths: neighbours.projectPaths,
            baseDefinitions: baseDefinitions, fileSystem: fileSystem,
            shareBoundary: LexicalShareBoundary(
                homeDirectory: homeDirectory, dataDirectory: root.path,
                storageRoot: neighbours.storageRoot,
                ignoresCase: fileSystem.namesIgnoreCase(atPath: homeDirectory)))
        let meaningFindings = Self.inFileOrder(
            VersionGate.check(document.root) + MeaningPass.check(document, context: context)
                + projectFileFindings(document, neighbours: neighbours))
        if !meaningFindings.isEmpty {
            return FileValidation(
                failedPass: .meaning, diagnostics: meaningFindings, document: nil)
        }
        return FileValidation(failedPass: nil, diagnostics: [], document: document)
    }

    /// Pass 2: the schema number, the revision-1 keys and the schema of the kind.
    static func schemaPass(_ document: ConfigDocument, expectedKind: ConfigKind?) -> [Diagnostic] {
        if let finding = SchemaVersionGate.check(document.root) {
            return [finding]
        }
        let legacy = LegacyKeys.check(document.root)
        let legacyPaths = legacy.compactMap { try? KeyPath(parsing: $0.keyPath) }
        let schema = SchemaPass.check(document, expectedKind: expectedKind).filter { finding in
            guard finding.problem.hasPrefix("unknown key"),
                let path = try? KeyPath(parsing: finding.keyPath)
            else { return true }
            return !legacyPaths.contains { legacyPath in
                legacyPath.components.starts(with: path.components)
            }
        }
        return inFileOrder(legacy + schema)
    }

    // MARK: Rendering

    /// `diagnostics` in the text form, separated by line breaks.
    public static func render(_ diagnostics: [Diagnostic], homeDirectory: String) -> String {
        diagnostics.map { $0.render(homeDirectory: homeDirectory) }.joined(separator: "\n")
    }

    /// `diagnostics` ordered by line, column and key path; equal ones keep their order.
    static func inFileOrder(_ diagnostics: [Diagnostic]) -> [Diagnostic] {
        diagnostics.enumerated().sorted {
            ($0.element.line, $0.element.column, $0.element.keyPath, $0.offset)
                < ($1.element.line, $1.element.column, $1.element.keyPath, $1.offset)
        }.map(\.element)
    }

    // MARK: Steps

    /// A file after reading and pass 1.
    enum Parsed {
        case missing
        case failed([Diagnostic])
        case parsed(ConfigDocument)

        var isMissing: Bool {
            if case .missing = self { return true }
            return false
        }

        var diagnostics: [Diagnostic] {
            if case .failed(let diagnostics) = self { return diagnostics }
            return []
        }
    }

    func parse(_ read: ConfigFileRead, filePath: String) -> Parsed {
        switch read {
        case .missing:
            return .missing
        case .unreadable(let reason):
            // Spec is silent on a file that exists but cannot be read. It is treated as an
            // invalid file (never partly used, never replaced by a guess), failing pass 1,
            // with one finding at its first line.
            return .failed([
                Diagnostic(
                    filePath: filePath, line: 1, column: 1, keyPath: "",
                    problem: "the file cannot be read: \(reason)",
                    hint: "make the file readable by your user, or remove it")
            ])
        case .contents(let data):
            switch YAMLPass.run(data, fileURL: URL(fileURLWithPath: filePath)) {
            case .invalid(let diagnostics): return .failed(Self.inFileOrder(diagnostics))
            case .document(let document): return .parsed(document)
            }
        }
    }

    /// Reads the file at `path`, a file of the root, without following a link anywhere from the
    /// root down to it, and runs pass 1. A link makes the file invalid at
    /// pass 1; a non-folder where a folder of the path should be means there is no file.
    func readConfig(atPath path: String) -> Parsed {
        let folders = root.folders(forFile: path) ?? []
        if let problem = ConfigRoot.firstProblem(
            file: path, folders: folders, fileSystem: fileSystem)
        {
            if problem.kind == .symbolicLink {
                return .failed([linkDiagnostic(problem, filePath: path)])
            }
            if !problem.isFile { return .missing }
        }
        return parse(fileSystem.readFileWithoutFollowingLinks(atPath: path), filePath: path)
    }

    /// The finding for a symbolic link from the root down to the file at `filePath`.
    // Links in ~/.aviary: the loader reads only its known files, so a link
    // that would read a file from elsewhere (a project folder) makes the file invalid,
    // as the store refuses to read or save it.
    func linkDiagnostic(_ problem: ConfigRoot.PathProblem, filePath: String) -> Diagnostic {
        let what =
            problem.isFile
            ? "the file is a symbolic link"
            : "\(Diagnostic.displayPath(problem.path, homeDirectory: homeDirectory)) is a "
                + "symbolic link"
        return Diagnostic(
            filePath: filePath, line: 1, column: 1, keyPath: "",
            problem: what + "; Aviary does not follow links in its settings folder",
            hint: "replace the link with the real \(problem.isFile ? "file" : "folder")")
    }

    // MARK: Agent and BaseImage files

    /// The Agent and BaseImage files of the root, each refused (`agents/`, `bases/`).
    func loadDeferredKindFiles() -> [LoadedFile] {
        var out: [LoadedFile] = []
        for kind in [ConfigKind.agent, .baseImage] {
            guard let folder = root.kindFolderPath(kind) else { continue }
            let names = (fileSystem.directoryEntries(atPath: folder) ?? []).sorted()
            for name in names where name.hasSuffix(ConfigRoot.kindFileExtension) {
                let path = folder + "/" + name
                guard root.deferredKind(ofFile: path) == kind else { continue }
                let file = deferredKindFile(readConfig(atPath: path), path: path, kind: kind)
                if file.status != .missing { out.append(file) }
            }
        }
        return out
    }

    /// An Agent or BaseImage file, refused with the version gate's message whatever it holds:
    /// the first version never reads one for a run, so its keys are not checked.
    // Spec is silent on the passes for a kind the first version does not read. The gate's
    // finding is the only one, at the file's `kind` value when pass 1 can find it, else at
    // line 1, so `config validate` names the file and says why it does nothing.
    func deferredKindFile(_ parsed: Parsed, path: String, kind: ConfigKind) -> LoadedFile {
        if parsed.isMissing {
            return LoadedFile(
                path: path, kind: kind, projectID: nil, status: .missing, diagnostics: [],
                document: nil, recordedProjectPath: nil)
        }
        var mark = SourceMark(file: path, line: 1, column: 1)
        if case .parsed(let document) = parsed, let found = document.root["kind"] {
            mark = found.mark
        }
        let kindName = kind == .agent ? VersionGate.Kind.agent : VersionGate.Kind.baseImage
        let stand = ConfigNode(
            .mapping([
                ConfigNode.Entry(
                    key: "kind", keyMark: mark,
                    value: ConfigNode(.string(kindName.rawValue), mark: mark))
            ]), mark: mark)
        return LoadedFile(
            path: path, kind: kind, projectID: nil, status: .invalid(.meaning),
            diagnostics: VersionGate.check(stand), document: nil, recordedProjectPath: nil)
    }

    // MARK: Project file identity

    /// Pass 3 findings about a Project file's place in the root (one Project file
    /// per project, found by its path, in a folder named by its id): `project.path` recorded by
    /// another Project file too, and `project.id` not equal to its folder name.
    func projectFileFindings(_ document: ConfigDocument, neighbours: RootNeighbours)
        -> [Diagnostic]
    {
        guard document.root["kind"]?.string == VersionGate.Kind.project.rawValue else {
            return []
        }
        var out: [Diagnostic] = []
        let filePath = document.fileURL.path
        let pathKey = KeyPath(keys: "project", "path")
        if let located = document.locate(pathKey), let text = located.node.string,
            let own = MeaningPaths.normalize(text, homeDirectory: homeDirectory)
        {
            for other in neighbours.projects
            where other.projectPath == own && other.filePath != filePath {
                let shown = Diagnostic.displayPath(other.filePath, homeDirectory: homeDirectory)
                out.append(
                    MeaningDiagnostic.make(
                        at: located.valueMark, path: pathKey,
                        problem: "\"\(text)\" is also the project path of \(shown)",
                        hint: "keep one Project file per project folder; remove the other file, "
                            + "or change one of the two paths"))
            }
        }
        let idKey = KeyPath(keys: "project", "id")
        if let folderName = root.projectID(ofFile: filePath),
            let located = document.locate(idKey), let id = located.node.string, id != folderName
        {
            out.append(
                MeaningDiagnostic.make(
                    at: located.valueMark, path: idKey,
                    problem: "\"\(id)\" is not the name of the file's folder, \"\(folderName)\"",
                    hint: "set project.id to \(folderName), or move the file to "
                        + "projects/\(id)/\(ConfigRoot.fileName)"))
        }
        return out
    }

    func recordedPath(of parsed: Parsed) -> String? {
        guard case .parsed(let document) = parsed,
            let text = document.node(at: KeyPath(keys: "project", "path"))?.string
        else { return nil }
        return MeaningPaths.normalize(text, homeDirectory: homeDirectory)
    }

    func finish(
        _ parsed: Parsed, path: String, kind: ConfigKind, projectID: String?,
        neighbours: RootNeighbours
    ) -> LoadedFile {
        let recorded = kind == .project ? recordedPath(of: parsed) : nil
        switch parsed {
        case .missing:
            return LoadedFile(
                path: path, kind: kind, projectID: projectID, status: .missing, diagnostics: [],
                document: nil, recordedProjectPath: nil)
        case .failed(let diagnostics):
            return LoadedFile(
                path: path, kind: kind, projectID: projectID, status: .invalid(.yaml),
                diagnostics: diagnostics, document: nil, recordedProjectPath: nil)
        case .parsed(let document):
            let result = validate(document, expectedKind: kind, neighbours: neighbours)
            var file = LoadedFile(
                path: path, kind: kind, projectID: projectID,
                status: result.failedPass.map { .invalid($0) } ?? .valid,
                diagnostics: result.diagnostics, document: result.document,
                recordedProjectPath: recorded)
            file.notices = result.notices
            return file
        }
    }
}
