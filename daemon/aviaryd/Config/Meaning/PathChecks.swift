import AviaryKit
import Foundation

/// What a path names on disk, as far as the meaning pass cares.
public enum FileItemKind: Sendable, Equatable {
    /// Nothing is there.
    case missing
    /// A folder.
    case directory
    /// Anything else: a regular file, a device, a socket.
    case other
}

/// The file system as the meaning pass sees it. Injected, so tests never read the real disk.
public protocol MeaningFileSystem: Sendable {
    /// What `path` (absolute and normalized) names.
    func itemKind(atPath path: String) -> FileItemKind
}

/// The real file system, through `FileManager`. Links are followed, as `project.path` is used.
public struct LocalMeaningFileSystem: MeaningFileSystem {
    /// The real file system.
    public init() {}

    public func itemKind(atPath path: String) -> FileItemKind {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return .missing
        }
        return isDirectory.boolValue ? .directory : .other
    }
}

/// Why a folder may not be shared with a VM.
public struct ShareBoundaryRefusal: Sendable, Equatable {
    /// The problem, completing "`<path>` ...", such as "is the home folder".
    public let problem: String
    /// The fix.
    public let hint: String

    /// A refusal from its problem and fix.
    public init(problem: String, hint: String) {
        self.problem = problem
        self.hint = hint
    }
}

/// The share boundary of spec 9.13: which folders may become a share root.
public protocol ShareBoundary: Sendable {
    /// `nil` when `path` (absolute and normalized) may be a project root, else why not.
    func refusal(forRoot path: String) -> ShareBoundaryRefusal?
}

/// The M0 share boundary: a lexical check of spec 9.13. It refuses `/`, `/Volumes` and a
/// volume's root, a folder in a system folder of 9.13, the home folder and any folder that
/// contains it, any folder that contains `~/.aviary` or `storage.root`, and a folder inside
/// either of them. On a volume that ignores case, as the Mac's default volume does, paths are
/// compared without case, so `/users/kousha` is the home folder.
///
/// Amendment A8 replaces this in M2 with a check by identity (device and inode) that also
/// covers links; a lexical check passes when `~/.aviary` is a symbolic link into a project
/// folder, or for a path through a link such as `/var` (`/private/var`), so this type must not
/// be the boundary of a release.
public struct LexicalShareBoundary: ShareBoundary {
    /// The folders of spec 9.13 that no share root may be in or be: system folders.
    public static let systemFolders = [
        "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/private/var",
    ]
    /// The folder of mounted volumes; it and each volume's root are refused (spec 9.13).
    public static let volumesFolder = "/Volumes"
    /// `storage.root` as the built-in defaults give it (spec 13.4).
    public static let defaultStorageRoot =
        BuiltInDefaults.tree(physicalMemory: 0).node(at: KeyPath(keys: "storage", "root"))?
        .string

    /// The home folder, normalized.
    public let homeDirectory: String
    /// The configuration folder, `~/.aviary`, normalized.
    public let dataDirectory: String
    /// The data folder, `storage.root`, normalized; `nil` when it is not an absolute path.
    public let storageRoot: String?
    /// True when paths are compared without case.
    public let ignoresCase: Bool

    /// A boundary for `homeDirectory`, with the configuration folder at `dataDirectory`, by
    /// default `~/.aviary`, and the data folder at `storageRoot`, by default the built-in
    /// `storage.root`. With `ignoresCase`, paths are compared without case.
    public init(
        homeDirectory: String, dataDirectory: String? = nil, storageRoot: String? = nil,
        ignoresCase: Bool = false
    ) {
        let home = MeaningPaths.normalize(homeDirectory, homeDirectory: "/") ?? homeDirectory
        self.homeDirectory = home
        self.dataDirectory =
            MeaningPaths.normalize(dataDirectory ?? "~/.aviary", homeDirectory: home)
            ?? home + "/.aviary"
        self.storageRoot = (storageRoot ?? Self.defaultStorageRoot).flatMap {
            MeaningPaths.normalize($0, homeDirectory: home)
        }
        self.ignoresCase = ignoresCase
    }

    public func refusal(forRoot path: String) -> ShareBoundaryRefusal? {
        let hint = "use the project's own folder, such as ~/Projects/web-app"
        func refused(_ problem: String) -> ShareBoundaryRefusal {
            ShareBoundaryRefusal(problem: problem, hint: hint)
        }
        if path == "/" {
            return refused("is the root folder")
        }
        if same(path, homeDirectory) {
            return refused("is the home folder")
        }
        if inside(path, dataDirectory) {
            // 9.13 also refuses a folder inside the data folder; a project is never one of the
            // workspaces it allows there.
            return refused("is inside ~/.aviary")
        }
        if inside(dataDirectory, path) {
            return refused("contains ~/.aviary")
        }
        if inside(homeDirectory, path) {
            return refused("contains the home folder")
        }
        if let storageRoot {
            if inside(path, storageRoot) {
                return refused("is inside the data folder (storage.root)")
            }
            if inside(storageRoot, path) {
                return refused("contains the data folder (storage.root)")
            }
        }
        if same(path, Self.volumesFolder) {
            return refused("is the folder of mounted volumes")
        }
        if inside(path, Self.volumesFolder),
            parent(of: path).map({ same($0, Self.volumesFolder) })
                == true
        {
            return refused("is the root of a volume")
        }
        if let system = Self.systemFolders.first(where: { inside(path, $0) }) {
            return refused("is in the system folder \(system)")
        }
        return nil
    }

    /// The comparison form of `path`: case folded when the volume ignores case.
    private func key(_ path: String) -> String {
        ignoresCase ? path.folding(options: [.caseInsensitive], locale: nil) : path
    }

    private func same(_ path: String, _ other: String) -> Bool { key(path) == key(other) }

    /// True when `path` is `folder` or lies below it.
    private func inside(_ path: String, _ folder: String) -> Bool {
        MeaningPaths.isInside(key(path), folder: key(folder))
    }

    private func parent(of path: String) -> String? {
        guard let slash = path.lastIndex(of: "/"), path != "/" else { return nil }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }
}

/// `project.path` exists, is a folder, and is a folder spec 9.13 allows as a share root.
enum PathChecks {
    static func check(_ file: MeaningFile) -> [Diagnostic] {
        let path = KeyPath(keys: "project", "path")
        guard file.kind == "Project", let located = file.root.locate(path),
            let text = located.node.string
        else { return [] }
        let mark = located.valueMark
        let shown = MeaningDiagnostic.quoted(text)
        guard
            let normalized = MeaningPaths.normalize(
                text, homeDirectory: file.context.homeDirectory)
        else {
            // The schema pass refuses a relative path; nothing to add here.
            return []
        }
        if let refusal = file.context.shareBoundary.refusal(forRoot: normalized) {
            return [
                MeaningDiagnostic.make(
                    at: mark, path: path,
                    problem: "\(shown) \(refusal.problem), which a project can't share",
                    hint: refusal.hint)
            ]
        }
        switch file.context.fileSystem.itemKind(atPath: normalized) {
        case .directory:
            return []
        case .missing:
            return [
                MeaningDiagnostic.make(
                    at: mark, path: path, problem: "\(shown) does not exist",
                    hint: "create the folder, or write the path of the project's folder")
            ]
        case .other:
            return [
                MeaningDiagnostic.make(
                    at: mark, path: path, problem: "\(shown) is not a folder",
                    hint: "write the path of the project's folder, not of a file in it")
            ]
        }
    }
}
