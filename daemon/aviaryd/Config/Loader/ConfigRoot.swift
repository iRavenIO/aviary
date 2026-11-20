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
/// The loader reads configuration only through `linkKind`, `readFileWithoutFollowingLinks` and
/// `directoryEntries`, and only at paths `ConfigRoot` builds (spec 13.1, MC-12); a symbolic
/// link from the root down to a file makes that file invalid (`ConfigRoot.firstProblem`).
/// The store reads through the same two calls. `itemKind` (from `MeaningFileSystem`) is the
/// meaning pass's check that `project.path` exists and is a folder; it never reads a file.
public protocol ConfigFileSystem: MeaningFileSystem {
    /// The bytes of the file at `path`, or why there are none. Follows links: only for a file
    /// the person names outside the configuration root.
    func readFile(atPath path: String) -> ConfigFileRead
    /// The names in the folder at `path`, or `nil` when it is not a readable folder.
    func directoryEntries(atPath path: String) -> [String]?
    /// What is at `path`; a symbolic link at `path` is reported, not followed.
    func linkKind(atPath path: String) -> StoreItemKind
    /// The bytes of the regular file at `path`. A symbolic link at `path` is not followed: it
    /// is `.unreadable`.
    func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead
    /// True when the volume holding `path` compares file names without case, as the Mac's
    /// default volume does. False when it cannot be told.
    func namesIgnoreCase(atPath path: String) -> Bool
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

    public func linkKind(atPath path: String) -> StoreItemKind {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return errno == ENOENT ? .missing : .other
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        case S_IFLNK: return .symbolicLink
        default: return .other
        }
    }

    public func readFileWithoutFollowingLinks(atPath path: String) -> ConfigFileRead {
        // O_NONBLOCK keeps a pipe at the path from blocking the open; it is refused below.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return .missing }
            if code == ELOOP { return .unreadable(reason: "it is a symbolic link") }
            return .unreadable(reason: String(cString: strerror(code)))
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            return .unreadable(reason: String(cString: strerror(errno)))
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return .unreadable(reason: "it is not a regular file")
        }
        do {
            return .contents(try handle.readToEnd() ?? Data())
        } catch {
            return .unreadable(reason: (error as NSError).localizedDescription)
        }
    }

    public func namesIgnoreCase(atPath path: String) -> Bool {
        // _PC_CASE_SENSITIVE is 0 on a volume that ignores case, 1 on one that does not.
        pathconf(path, _PC_CASE_SENSITIVE) == 0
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
/// (MC-12, FS-17; importing suggestions from one is spec TODO-19). `agents/<agent-id>.yaml` and
/// `bases/<base-name>.yaml` hold the Agent and BaseImage kinds. The first version lists them so
/// validation can refuse them, and never uses them (ADR 0006).
public struct ConfigRoot: Sendable, Equatable {
    /// The folder's name in the home folder.
    public static let folderName = ".aviary"
    /// The Global file's name, and the name of each Project file.
    public static let fileName = "config.yaml"
    /// The folder of the Project files.
    public static let projectsFolderName = "projects"
    /// The folder of the Agent files (spec 13.1).
    public static let agentsFolderName = "agents"
    /// The folder of the BaseImage files (spec 13.1).
    public static let basesFolderName = "bases"
    /// The extension of an Agent or BaseImage file (spec 13.1).
    public static let kindFileExtension = ".yaml"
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

    /// The folder of the Agent files, `<root>/agents`.
    public var agentsFolderPath: String { path + "/" + Self.agentsFolderName }

    /// The folder of the BaseImage files, `<root>/bases`.
    public var basesFolderPath: String { path + "/" + Self.basesFolderName }

    /// The folder of the files of `kind` that live one per name in a folder of the root
    /// (`agents/` or `bases/`), or `nil` for the Global and Project kinds.
    public func kindFolderPath(_ kind: ConfigKind) -> String? {
        switch kind {
        case .agent: return agentsFolderPath
        case .baseImage: return basesFolderPath
        case .global, .project: return nil
        }
    }

    /// The folders from the root down to the file at `filePath`, root first, when the file is
    /// one the root holds: the Global file, a Project file, an Agent or a BaseImage file.
    /// `nil` for any other path.
    public func folders(forFile filePath: String) -> [String]? {
        if filePath == globalFilePath { return [path] }
        if let id = projectID(ofFile: filePath) {
            return [path, projectsFolderPath, projectsFolderPath + "/" + id]
        }
        if let kind = deferredKind(ofFile: filePath), let folder = kindFolderPath(kind) {
            return [path, folder]
        }
        return nil
    }

    /// The kind of the Agent or BaseImage file at `filePath`, `<root>/agents/<name>.yaml` or
    /// `<root>/bases/<name>.yaml`; `nil` for any other path.
    public func deferredKind(ofFile filePath: String) -> ConfigKind? {
        for kind in [ConfigKind.agent, .baseImage] {
            guard let folder = kindFolderPath(kind) else { continue }
            let prefix = folder + "/"
            guard filePath.hasPrefix(prefix) else { continue }
            let name = String(filePath.dropFirst(prefix.count))
            if Self.isFolderName(name), name.hasSuffix(Self.kindFileExtension),
                name.count > Self.kindFileExtension.count
            {
                return kind
            }
        }
        return nil
    }

    /// The project id of the Project file at `filePath`: its folder name below `projects/`.
    /// `nil` when `filePath` is not a Project file of this root.
    public func projectID(ofFile filePath: String) -> String? {
        let prefix = projectsFolderPath + "/"
        let suffix = "/" + Self.fileName
        guard filePath.hasPrefix(prefix), filePath.hasSuffix(suffix),
            filePath.count > prefix.count + suffix.count
        else { return nil }
        let id = String(filePath.dropFirst(prefix.count).dropLast(suffix.count))
        return projectFilePath(id: id) == filePath ? id : nil
    }

    /// The first thing from the root down to a configuration file that stops it from being read
    /// without following a link: a symbolic link or a non-folder in place of one of `folders`
    /// (root first), or a symbolic link or a non-file in place of `file`. `nil` when there is
    /// none. Nothing is followed. The loader and the store both read through this check.
    // Spec is silent on links. The root is checked too: for the Global file it is the file's
    // folder. Folders above the root are not checked.
    public static func firstProblem(
        file: String, folders: [String], fileSystem: any ConfigFileSystem
    ) -> PathProblem? {
        for folder in folders {
            let kind = fileSystem.linkKind(atPath: folder)
            switch kind {
            case .missing, .directory: continue
            case .symbolicLink, .file, .other:
                return PathProblem(path: folder, kind: kind, isFile: false)
            }
        }
        let kind = fileSystem.linkKind(atPath: file)
        switch kind {
        case .missing, .file: return nil
        case .symbolicLink, .directory, .other:
            return PathProblem(path: file, kind: kind, isFile: true)
        }
    }

    /// What `firstProblem` found.
    public struct PathProblem: Sendable, Equatable {
        /// The folder or file that is not what it should be.
        public let path: String
        /// What is there instead.
        public let kind: StoreItemKind
        /// True when `path` is the file itself, false when it is one of its folders.
        public let isFile: Bool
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
