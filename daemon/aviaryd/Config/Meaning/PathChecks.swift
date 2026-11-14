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

/// The M0 share boundary: a lexical check that refuses `/`, the home folder, any folder that
/// contains the data folder (`~/.aviary`), and the data folder or a folder inside it.
///
/// Amendment A8 replaces this in M2 with a check by identity (device and inode) that also
/// covers the system folders of 9.13 and links; a lexical check passes when `~/.aviary` is a
/// symbolic link into a project folder, so this type must not be the boundary of a release.
public struct LexicalShareBoundary: ShareBoundary {
    /// The home folder, normalized.
    public let homeDirectory: String
    /// The data folder, normalized.
    public let dataDirectory: String

    /// A boundary for `homeDirectory`, with the data folder at `dataDirectory`, by default
    /// `~/.aviary`.
    public init(homeDirectory: String, dataDirectory: String? = nil) {
        let home = MeaningPaths.normalize(homeDirectory, homeDirectory: "/") ?? homeDirectory
        self.homeDirectory = home
        self.dataDirectory =
            MeaningPaths.normalize(dataDirectory ?? "~/.aviary", homeDirectory: home)
            ?? home + "/.aviary"
    }

    public func refusal(forRoot path: String) -> ShareBoundaryRefusal? {
        let hint = "use the project's own folder, such as ~/Projects/web-app"
        if path == "/" {
            return ShareBoundaryRefusal(problem: "is the root folder", hint: hint)
        }
        if path == homeDirectory {
            return ShareBoundaryRefusal(problem: "is the home folder", hint: hint)
        }
        if MeaningPaths.isInside(path, folder: dataDirectory) {
            // 9.13 also refuses a folder inside the data folder; a project is never one of the
            // workspaces it allows there.
            return ShareBoundaryRefusal(problem: "is inside ~/.aviary", hint: hint)
        }
        if MeaningPaths.isInside(dataDirectory, folder: path) {
            return ShareBoundaryRefusal(problem: "contains ~/.aviary", hint: hint)
        }
        return nil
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
