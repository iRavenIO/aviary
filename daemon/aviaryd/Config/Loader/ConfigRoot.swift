import AviaryKit
import Foundation

/// What reading one file gave.
public enum ConfigFileRead: Sendable, Equatable {
    /// The exact bytes of the file.
    case contents(Data)
    /// Nothing is at the path.
    case missing
    /// Something is there but could not be read: a folder, no permission, an I/O error.
    case unreadable(reason: String)
}

/// The file system as the loader sees it. Injected, so tests never touch the real home folder.
///
/// The loader reads configuration only through `readFile` and `directoryEntries`, and only at
/// paths `ConfigRoot` builds (spec 13.1, MC-12). `itemKind` (from `MeaningFileSystem`) is the
/// meaning pass's check that `project.path` exists and is a folder; it never reads a file.
public protocol ConfigFileSystem: MeaningFileSystem {
    /// The bytes of the file at `path`, or why there are none.
    func readFile(atPath path: String) -> ConfigFileRead
    /// The names in the folder at `path`, or `nil` when it is not a readable folder.
    func directoryEntries(atPath path: String) -> [String]?
    /// Creates the folder at `path`, and any missing parents, with POSIX `permissions`.
    func createDirectory(atPath path: String, permissions: Int) throws(AviaryError)
    /// The POSIX permission bits of `path`, or `nil` when nothing is there.
    func permissions(atPath path: String) -> Int?
    /// Sets the POSIX permission bits of `path`.
    func setPermissions(_ permissions: Int, atPath path: String) throws(AviaryError)
}

/// The real file system, through `FileManager`. Only the daemon and the command use it; tests
/// use a fake or a temporary folder.
public struct LocalConfigFileSystem: ConfigFileSystem {
    /// The real file system.
    public init() {}

    public func itemKind(atPath path: String) -> FileItemKind {
        LocalMeaningFileSystem().itemKind(atPath: path)
    }

    public func readFile(atPath path: String) -> ConfigFileRead {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return .missing
        }
        if isDirectory.boolValue {
            return .unreadable(reason: "it is a folder")
        }
        do {
            return .contents(try Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            return .unreadable(reason: (error as NSError).localizedDescription)
        }
    }

    public func directoryEntries(atPath path: String) -> [String]? {
        try? FileManager.default.contentsOfDirectory(atPath: path)
    }

    public func createDirectory(atPath path: String, permissions: Int) throws(AviaryError) {
        do {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true,
                attributes: [.posixPermissions: permissions])
        } catch {
            throw AviaryError(
                .internal,
                message: "Could not create the folder \(path): "
                    + (error as NSError).localizedDescription)
        }
    }

    public func permissions(atPath path: String) -> Int? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return (attributes?[.posixPermissions] as? NSNumber)?.intValue
    }

    public func setPermissions(_ permissions: Int, atPath path: String) throws(AviaryError) {
        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: permissions], ofItemAtPath: path)
        } catch {
            throw AviaryError(
                .internal,
                message: "Could not set the permissions of \(path): "
                    + (error as NSError).localizedDescription)
        }
    }
}

/// The configuration folder of spec 13.1, `~/.aviary/` (ADR 0001), or a root injected for tests
/// and the Debug-only `--root` option of the command.
///
/// Every path the loader reads is built here from the root: `config.yaml` (kind Global) and
/// `projects/<project-id>/config.yaml` (kind Project). Nothing is ever read from a project
/// folder: a `.aviary.yaml` or `config.yaml` inside a repository is never configuration
/// (MC-12, FS-17; importing suggestions from one is spec TODO-19). `agents/` and `bases/` hold
/// the Agent and BaseImage kinds, which the first version does not read (ADR 0006).
public struct ConfigRoot: Sendable, Equatable {
    /// The folder's name in the home folder.
    public static let folderName = ".aviary"
    /// The Global file's name, and the name of each Project file.
    public static let fileName = "config.yaml"
    /// The folder of the Project files.
    public static let projectsFolderName = "projects"
    /// Mode 0700: only the user may list, read or write the folder (spec 13.1).
    public static let folderPermissions = 0o700

    /// The root folder, absolute, without a trailing slash.
    public let path: String

    /// `~/.aviary` in `homeDirectory`.
    public init(homeDirectory: String) {
        self.init(path: Self.trimmed(homeDirectory) + "/" + Self.folderName)
    }

    /// An injected root. `path` must be absolute; a relative path is a programming error.
    public init(path: String) {
        precondition(path.hasPrefix("/"), "a configuration root must be an absolute path")
        self.path = Self.trimmed(path)
    }

    /// The Global file, `<root>/config.yaml`.
    public var globalFilePath: String { path + "/" + Self.fileName }

    /// The folder of the Project files, `<root>/projects`.
    public var projectsFolderPath: String { path + "/" + Self.projectsFolderName }

    /// The Project file of `projectID`, `<root>/projects/<id>/config.yaml`, or `nil` when the id
    /// is not one folder name (empty, `.`, `..`, or containing `/` or a NUL), so a path built
    /// here never leaves the root.
    public func projectFilePath(id projectID: String) -> String? {
        guard Self.isFolderName(projectID) else { return nil }
        return projectsFolderPath + "/" + projectID + "/" + Self.fileName
    }

    /// True when `name` can be one folder name below the root.
    public static func isFolderName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            && !name.contains("\0")
    }

    /// Creates the root and its `projects` folder when missing, mode 0700, and sets an existing
    /// root to mode 0700.
    // Spec is silent on a root that already exists with a wider mode; 13.1 says the folder is
    // mode 0700, so the mode is set to 0700. The folder's contents are left as they are.
    public func ensureExists(fileSystem: any ConfigFileSystem) throws(AviaryError) {
        for folder in [path, projectsFolderPath] {
            switch fileSystem.itemKind(atPath: folder) {
            case .missing:
                try fileSystem.createDirectory(atPath: folder, permissions: Self.folderPermissions)
            case .directory:
                break
            case .other:
                throw AviaryError(
                    .invalidState,
                    message:
                        "\(folder) exists but is not a folder; Aviary keeps its settings there.")
            }
        }
        // Only the root's own mode is enforced: spec 13.1 gives the mode of the root folder.
        if fileSystem.permissions(atPath: path).map({ $0 & 0o777 }) != Self.folderPermissions {
            try fileSystem.setPermissions(Self.folderPermissions, atPath: path)
        }
    }

    private static func trimmed(_ path: String) -> String {
        var text = path
        while text.count > 1 && text.hasSuffix("/") {
            text.removeLast()
        }
        return text
    }
}
