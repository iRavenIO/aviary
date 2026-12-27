import AviaryKit
import Foundation

/// A base definition that `image.base` (or a BaseImage file's `from`) may name: a built-in one
/// such as `ubuntu-24.04`, or one written in a BaseImage file.
public struct BaseDefinition: Sendable, Equatable {
    /// The name `image.base` refers to.
    public let name: String
    /// The guest OS of the base, `linux` or `macos`.
    public let os: String
    /// Users the base declares besides `agent` and `root` (a BaseImage file's `users`).
    public let users: [String]

    /// A base definition from its name, OS and declared users.
    public init(name: String, os: String, users: [String] = []) {
        self.name = name
        self.os = os
        self.users = users
    }
}

/// What the meaning pass needs besides the file itself. Everything that would otherwise be
/// read from disk or from other files is an input here, so the pass is a pure function of its
/// arguments and tests never depend on the real home folder.
public struct MeaningContext: Sendable {
    /// The user's home folder, used to expand `~/` and by the share boundary.
    public var homeDirectory: String
    /// Paths of every known project (from the database or the other Project files). The
    /// `project.path` of the file being checked counts as well, without being listed here.
    public var projectPaths: [String]
    /// The base definitions `image.base` may name: the built-in list and the BaseImage files.
    public var baseDefinitions: [BaseDefinition]
    /// Answers whether a path exists and is a folder.
    public var fileSystem: any MeaningFileSystem
    /// Decides whether a folder may be shared with a VM.
    public var shareBoundary: any ShareBoundary

    /// A context from its parts. The share boundary defaults to the lexical check with the
    /// data folder at `~/.aviary`.
    public init(
        homeDirectory: String,
        projectPaths: [String] = [],
        baseDefinitions: [BaseDefinition] = [],
        fileSystem: any MeaningFileSystem,
        shareBoundary: (any ShareBoundary)? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.projectPaths = projectPaths
        self.baseDefinitions = baseDefinitions
        self.fileSystem = fileSystem
        self.shareBoundary =
            shareBoundary ?? LexicalShareBoundary(homeDirectory: homeDirectory)
    }
}

/// Pass 3: the cross-key checks that the schema cannot express.
///
/// The pass runs on a document the schema pass accepted. It still never traps on a value of
/// the wrong shape: such a value is skipped, because the schema pass reports it. Every finding
/// is collected; the pass never stops at the first one. The checks are independent of the
/// version 1 scope gate, so a value v1 refuses is still checked here.
public enum MeaningPass {
    /// Every finding of the pass for `document`, ordered by line and column.
    public static func check(_ document: ConfigDocument, context: MeaningContext) -> [Diagnostic] {
        let file = MeaningFile(root: document.root, context: context)
        return (stopping(file) + withoutEffect(file)).sorted {
            ($0.line, $0.column, $0.keyPath) < ($1.line, $1.column, $1.keyPath)
        }
    }

    /// The findings no run can start with. In a policy each is a fault (see
    /// `docs/policy-contract.md`).
    /// A new check goes here, unless a run starts all the same with what it finds.
    static func stopping(_ file: MeaningFile) -> [Diagnostic] {
        PathChecks.check(file) + ImageChecks.check(file) + UserChecks.check(file)
            + NetworkChecks.check(file) + VolumeChecks.check(file) + PortChecks.check(file)
            + McpChecks.check(file) + FirewallChecks.check(file) + ServerChecks.check(file)
    }

    /// The findings about a value that does nothing, or less than it says. A Global or a Project
    /// file is refused for them too; in a policy each is a warning, because such a policy was in
    /// force before policies were checked this way.
    static func withoutEffect(_ file: MeaningFile) -> [Diagnostic] {
        ContradictionChecks.check(file) + NetworkChecks.checkIDs(file)
            + FreeSpaceChecks.check(file)
    }

    /// Throws `AviaryError.configInvalid` with every finding when the pass finds any.
    public static func validate(_ document: ConfigDocument, context: MeaningContext) throws {
        let diagnostics = check(document, context: context)
        if !diagnostics.isEmpty {
            throw AviaryError.configInvalid(diagnostics)
        }
    }
}

/// A file as the checks see it: its kind, its `run` blocks and its image section.
struct MeaningFile {
    /// One `run` mapping of the file, with the block it falls back to in the same file.
    struct RunBlock {
        /// Where the block is, such as `run` or `agents.codex.run`.
        let path: KeyPath
        let node: ConfigNode
        /// For `agents.<id>.run` in a Project file: the file's `run` block, which is the level
        /// below it (level 4 under level 5). `nil` otherwise.
        let fallback: KeyPath?
    }

    /// The keys of an image section: `image` in a Project file, the root of a BaseImage file.
    struct ImageSection {
        let path: KeyPath
        let node: ConfigNode
        /// The key that names the base: `base` in `image`, `from` in a BaseImage file.
        let baseKey: String
    }

    let root: ConfigNode
    let context: MeaningContext
    /// The `kind` value, such as `Project`. Empty when absent or not a string.
    let kind: String
    let runBlocks: [RunBlock]
    let image: ImageSection?

    init(root: ConfigNode, context: MeaningContext) {
        self.root = root
        self.context = context
        kind = root["kind"]?.string ?? ""
        var blocks: [RunBlock] = []
        let topRun = KeyPath(keys: "run")
        let hasTopRun = kind != "BaseImage" && root["run"]?.entries != nil
        if hasTopRun, let node = root["run"] {
            blocks.append(RunBlock(path: topRun, node: node, fallback: nil))
        }
        if kind == "Project", let agents = root["agents"]?.entries {
            for agent in agents {
                guard let node = agent.value["run"], node.entries != nil else { continue }
                blocks.append(
                    RunBlock(
                        path: KeyPath(keys: "agents", agent.key, "run"), node: node,
                        fallback: hasTopRun ? topRun : nil))
            }
        }
        runBlocks = blocks
        switch kind {
        case "Project":
            image = root["image"].flatMap {
                $0.entries == nil
                    ? nil : ImageSection(path: KeyPath(keys: "image"), node: $0, baseKey: "base")
            }
        case "BaseImage":
            image = ImageSection(path: KeyPath(), node: root, baseKey: "from")
        default:
            image = nil
        }
    }

    /// The run block at `path`, if the file has it.
    func runBlock(at path: KeyPath) -> RunBlock? {
        runBlocks.first { $0.path == path }
    }

    /// The `project.path` of a Project file, normalized, or `nil`.
    var ownProjectPath: String? {
        guard kind == "Project", let text = root.node(at: KeyPath(keys: "project", "path"))?.string
        else { return nil }
        return MeaningPaths.normalize(text, homeDirectory: context.homeDirectory)
    }
}

/// Builds the diagnostics of the meaning pass.
enum MeaningDiagnostic {
    /// A finding about the value or key at `mark`, with `path` as its key path.
    static func make(
        at mark: SourceMark,
        path: KeyPath,
        problem: String,
        hint: String,
        related: SourceMark? = nil,
        role: Diagnostic.KeyPathRole = .label
    ) -> Diagnostic {
        Diagnostic(
            filePath: mark.file, line: mark.line, column: mark.column, keyPath: path.description,
            problem: problem, hint: hint, relatedLine: related?.line, severity: .error,
            keyPathRole: role)
    }

    /// A string shown in a message, quoted quotes values.
    static func quoted(_ text: String) -> String { "\"\(text)\"" }
}

/// Lexical path helpers of the meaning pass. They never touch the disk.
enum MeaningPaths {
    /// `path` made absolute and lexically clean: `~` and `~/` expanded with `homeDirectory`,
    /// repeated slashes, `.` and `..` removed, no trailing slash except for `/` itself.
    /// `nil` for a path that is neither absolute nor starts with `~`.
    static func normalize(_ path: String, homeDirectory: String) -> String? {
        var text = path
        if text == "~" {
            text = homeDirectory
        } else if text.hasPrefix("~/") {
            text = homeDirectory + "/" + text.dropFirst(2)
        }
        guard text.hasPrefix("/") else { return nil }
        var parts: [Substring] = []
        for part in text.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    /// True when `path` is `folder` or lies below it. Both must be normalized.
    static func isInside(_ path: String, folder: String) -> Bool {
        if path == folder || folder == "/" { return true }
        return path.hasPrefix(folder + "/")
    }
}
