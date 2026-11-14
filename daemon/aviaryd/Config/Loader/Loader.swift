import AviaryKit
import Foundation

/// The three validation passes of spec 13.7, in order.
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
    /// Project file still blocks its own project's runs (spec 13.7); never used as a setting.
    public let recordedProjectPath: String?

    /// True when the file is there and valid.
    public var isValid: Bool { status == .valid }
    /// True when the file is there and invalid.
    public var isInvalid: Bool {
        if case .invalid = status { return true }
        return false
    }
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
    /// When the files were read, from the injected clock.
    public let loadedAt: Date

    /// The Global file first, then the Project files by id.
    public var files: [LoadedFile] { [global] + projects }

    /// Every diagnostic of every file, the Global file first, each file's in file order.
    public var diagnostics: [Diagnostic] { files.flatMap(\.diagnostics) }

    /// True when no file is invalid.
    public var isValid: Bool { !files.contains(where: \.isInvalid) }

    /// The Project file with folder name `id`, if loaded.
    public func project(id: String) -> LoadedFile? { projects.first { $0.projectID == id } }

    /// The diagnostics in the text form of spec 13.7, one finding after another, paths in the
    /// home folder shown with `~`.
    public func renderedDiagnostics() -> String {
        ConfigLoader.render(diagnostics, homeDirectory: homeDirectory)
    }
}

/// Reads the configuration files of spec 13.1 and validates each one with the three passes of
/// spec 13.7.
///
/// Files are found only at paths `ConfigRoot` builds: the Global file and one Project file per
/// folder below `projects/`. Nothing inside a project folder is read (MC-12, FS-17). The home
/// folder, the file system, the physical memory and the clock are injected, so a test never
/// reads the real home folder.
///
/// Order of the checks, and the stop rule. Spec 13.7: validation "runs ... in three passes, and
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
///   it keeps the same-file contradictions of 13.7 visible (CF-4), though each involves a value
///   the gate also refuses.
public struct ConfigLoader: Sendable {
    /// The base definitions of the first version: `ubuntu-24.04` only (spec 13.4 `image.base`;
    /// macOS bases and BaseImage files are deferred by ADR 0006).
    public static let firstVersionBases = [BaseDefinition(name: "ubuntu-24.04", os: "linux")]

    /// The configuration root.
    public let root: ConfigRoot
    /// The user's home folder: expands `~` and shortens paths in messages.
    public let homeDirectory: String
    /// The file system.
    public let fileSystem: any ConfigFileSystem
    /// The Mac's physical memory in bytes, for the defaults level (amendment B7).
    public let physicalMemory: UInt64
    /// The clock, for `ConfigSnapshot.loadedAt`.
    public let clock: @Sendable () -> Date
    /// The base definitions `image.base` may name.
    public let baseDefinitions: [BaseDefinition]

    /// A loader over `fileSystem`, reading `root` (by default `~/.aviary` in `homeDirectory`).
    public init(
        homeDirectory: String,
        root: ConfigRoot? = nil,
        fileSystem: any ConfigFileSystem,
        physicalMemory: UInt64,
        clock: @escaping @Sendable () -> Date,
        baseDefinitions: [BaseDefinition] = ConfigLoader.firstVersionBases
    ) {
        self.homeDirectory = homeDirectory
        self.root = root ?? ConfigRoot(homeDirectory: homeDirectory)
        self.fileSystem = fileSystem
        self.physicalMemory = physicalMemory
        self.clock = clock
        self.baseDefinitions = baseDefinitions
    }

    /// The loader of this Mac: the real home folder and file system. Never used by tests.
    public static func forThisMac(root: ConfigRoot? = nil) -> ConfigLoader {
        ConfigLoader(
            homeDirectory: NSHomeDirectory(), root: root, fileSystem: LocalConfigFileSystem(),
            physicalMemory: ProcessInfo.processInfo.physicalMemory, clock: { Date() })
    }

    // MARK: Loading

    /// Reads and validates every file of the root.
    public func load() -> ConfigSnapshot {
        var readProjects: [(id: String, path: String, read: ConfigFileRead)] = []
        let names = (fileSystem.directoryEntries(atPath: root.projectsFolderPath) ?? []).sorted()
        for name in names {
            guard let path = root.projectFilePath(id: name) else { continue }
            let read = fileSystem.readFile(atPath: path)
            // Spec 13.1: a project is found by the path its file records, so a folder with no
            // Project file records no project.
            if read == .missing { continue }
            readProjects.append((name, path, read))
        }
        let globalRead = fileSystem.readFile(atPath: root.globalFilePath)

        // Pass 1 for every Project file first: the meaning pass of each file needs the paths
        // of all known projects (`image.files.from` must not be inside any of them).
        let parsedProjects = readProjects.map { item in
            (item.id, item.path, parse(item.read, filePath: item.path))
        }
        let recorded = parsedProjects.map { recordedPath(of: $0.2) }
        let knownPaths = recorded.compactMap { $0 }

        let global = finish(
            parse(globalRead, filePath: root.globalFilePath), path: root.globalFilePath,
            kind: .global, projectID: nil, projectPaths: knownPaths)
        var projects: [LoadedFile] = []
        for (index, item) in parsedProjects.enumerated() {
            var others = knownPaths
            if let own = recorded[index], let at = others.firstIndex(of: own) {
                others.remove(at: at)
            }
            projects.append(
                finish(
                    item.2, path: item.1, kind: .project, projectID: item.0,
                    projectPaths: others))
        }
        return ConfigSnapshot(
            root: root, homeDirectory: homeDirectory, global: global, projects: projects,
            loadedAt: clock())
    }

    /// Reads and validates the one file at `path`, as a file of `expectedKind` (or of the kind
    /// it declares when `nil`). The other known projects are those of `projectPaths`.
    public func loadFile(
        atPath path: String, expectedKind: ConfigKind?, projectPaths: [String] = []
    ) -> FileValidation {
        let parsed = parse(fileSystem.readFile(atPath: path), filePath: path)
        guard case .parsed(let document) = parsed else {
            return FileValidation(
                failedPass: parsed.isMissing ? nil : .yaml, diagnostics: parsed.diagnostics,
                document: nil)
        }
        return validate(document, expectedKind: expectedKind, projectPaths: projectPaths)
    }

    // MARK: Validation

    /// The three passes over `data`, the exact bytes of the file at `filePath`, read as a file
    /// of `expectedKind` (or of the kind it declares when `nil`). `projectPaths` are the paths
    /// of the other known projects.
    public func validate(
        _ data: Data, filePath: String, expectedKind: ConfigKind?, projectPaths: [String] = []
    ) -> FileValidation {
        switch YAMLPass.run(data, fileURL: URL(fileURLWithPath: filePath)) {
        case .invalid(let diagnostics):
            return FileValidation(
                failedPass: .yaml, diagnostics: Self.inFileOrder(diagnostics), document: nil)
        case .document(let document):
            return validate(document, expectedKind: expectedKind, projectPaths: projectPaths)
        }
    }

    /// Passes 2 and 3 over a document that passed pass 1.
    public func validate(
        _ document: ConfigDocument, expectedKind: ConfigKind?, projectPaths: [String] = []
    ) -> FileValidation {
        let schemaFindings = Self.schemaPass(document, expectedKind: expectedKind)
        if !schemaFindings.isEmpty {
            return FileValidation(failedPass: .schema, diagnostics: schemaFindings, document: nil)
        }
        let context = MeaningContext(
            homeDirectory: homeDirectory, projectPaths: projectPaths,
            baseDefinitions: baseDefinitions, fileSystem: fileSystem,
            shareBoundary: LexicalShareBoundary(
                homeDirectory: homeDirectory, dataDirectory: root.path))
        let meaningFindings = Self.inFileOrder(
            VersionGate.check(document.root) + MeaningPass.check(document, context: context))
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

    /// `diagnostics` in the text form of spec 13.7, separated by line breaks.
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
            // invalid file (13.7: never partly used, never replaced by a guess), failing pass 1,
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

    func recordedPath(of parsed: Parsed) -> String? {
        guard case .parsed(let document) = parsed,
            let text = document.node(at: KeyPath(keys: "project", "path"))?.string
        else { return nil }
        return MeaningPaths.normalize(text, homeDirectory: homeDirectory)
    }

    func finish(
        _ parsed: Parsed, path: String, kind: ConfigKind, projectID: String?,
        projectPaths: [String]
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
            let result = validate(document, expectedKind: kind, projectPaths: projectPaths)
            return LoadedFile(
                path: path, kind: kind, projectID: projectID,
                status: result.failedPass.map { .invalid($0) } ?? .valid,
                diagnostics: result.diagnostics, document: result.document,
                recordedProjectPath: recorded)
        }
    }
}
