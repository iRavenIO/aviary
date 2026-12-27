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
/// `directoryEntries`, and only at paths `ConfigRoot` builds; a symbolic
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
    /// The owner, permission bits and kind of what is at `path`, without following a link at
    /// `path`. `nil` when nothing is there or it cannot be examined.
    func ownership(atPath path: String) -> FileOwnership?
    /// Whether the access list of what is at `path` (not followed when a link) grants anyone
    /// write.
    func accessList(atPath path: String) -> AccessListState
    /// The bytes of the regular file at `path`, read without following a link, with the owner,
    /// mode and identity of the opened descriptor (`fstat`), so the bytes are known to come from
    /// the item that was checked.
    func readFileWithOwnership(atPath path: String) -> OwnedFileRead
}

/// What an item's access list allows, as far as a policy file's trust goes.
public enum AccessListState: Sendable, Equatable {
    /// No access list, or one with no entry that allows a change.
    case noWriteGrant
    /// An entry allows someone to write, add, delete, or change the owner or the access list.
    case grantsWrite
    /// The list could not be read: never the administrator's policy.
    case unknown
}

/// A file read through a descriptor, with the descriptor's `fstat` record.
public struct OwnedFileRead: Sendable, Equatable {
    /// The bytes, or why there are none.
    public let read: ConfigFileRead
    /// The opened descriptor's owner, mode and identity; `nil` when it cannot be told.
    public let owner: FileOwnership?

    /// A read and its owner.
    public init(read: ConfigFileRead, owner: FileOwnership?) {
        self.read = read
        self.owner = owner
    }
}

/// The device and inode of an item: the same pair means the same item.
public struct FileIdentity: Sendable, Equatable {
    /// The device.
    public let device: UInt64
    /// The inode on that device.
    public let inode: UInt64

    /// An identity.
    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }
}

/// The owner and mode of one item, as `lstat` reports them.
public struct FileOwnership: Sendable, Equatable {
    /// The owner's user id; 0 is root.
    public let ownerID: UInt32
    /// The POSIX permission bits.
    public let permissions: Int
    /// What the item is; a link is reported, not followed.
    public let kind: StoreItemKind
    /// The item's device and inode, or `nil` when not known.
    public let identity: FileIdentity?

    /// An ownership record.
    public init(
        ownerID: UInt32, permissions: Int, kind: StoreItemKind, identity: FileIdentity? = nil
    ) {
        self.ownerID = ownerID
        self.permissions = permissions
        self.kind = kind
        self.identity = identity
    }

    /// The record of a `stat` result.
    init(_ info: stat) {
        let kind: StoreItemKind
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .directory
        case S_IFLNK: kind = .symbolicLink
        default: kind = .other
        }
        self.init(
            ownerID: info.st_uid, permissions: Int(info.st_mode & 0o7777), kind: kind,
            identity: FileIdentity(
                device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino)))
    }

    /// True for an item only root may change: owned by uid 0, no write for group or others.
    public var isRootOnly: Bool { ownerID == 0 && permissions & 0o022 == 0 }
}

extension ConfigFileSystem {
    /// A file system that cannot tell the owner reports none, so no file of it can be the
    /// administrator's policy.
    public func ownership(atPath path: String) -> FileOwnership? { nil }

    /// A file system that cannot read an access list reports it unknown.
    public func accessList(atPath path: String) -> AccessListState { .unknown }

    /// A file system that cannot tell a descriptor's owner reports none.
    public func readFileWithOwnership(atPath path: String) -> OwnedFileRead {
        OwnedFileRead(read: readFileWithoutFollowingLinks(atPath: path), owner: nil)
    }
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
        readFileWithOwnership(atPath: path).read
    }

    public func readFileWithOwnership(atPath path: String) -> OwnedFileRead {
        // O_NONBLOCK keeps a pipe at the path from blocking the open; it is refused below.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return OwnedFileRead(read: .missing, owner: nil) }
            if code == ELOOP {
                return OwnedFileRead(
                    read: .unreadable(reason: "it is a symbolic link"), owner: nil)
            }
            return OwnedFileRead(
                read: .unreadable(reason: String(cString: strerror(code))), owner: nil)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            return OwnedFileRead(
                read: .unreadable(reason: String(cString: strerror(errno))), owner: nil)
        }
        let owner = FileOwnership(info)
        guard info.st_mode & S_IFMT == S_IFREG else {
            return OwnedFileRead(
                read: .unreadable(reason: "it is not a regular file"), owner: owner)
        }
        do {
            return OwnedFileRead(read: .contents(try handle.readToEnd() ?? Data()), owner: owner)
        } catch {
            return OwnedFileRead(
                read: .unreadable(reason: (error as NSError).localizedDescription), owner: owner)
        }
    }

    public func ownership(atPath path: String) -> FileOwnership? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return FileOwnership(info)
    }

    /// The permissions of an access list entry that let someone change the item or its folder.
    static let writePermissions: [acl_perm_t] = [
        ACL_WRITE_DATA, ACL_APPEND_DATA, ACL_DELETE, ACL_DELETE_CHILD, ACL_WRITE_ATTRIBUTES,
        ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER,
    ]

    public func accessList(atPath path: String) -> AccessListState {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .unknown }
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else {
            // With the item present, ENOENT means it has no access list.
            return errno == ENOENT ? .noWriteGrant : .unknown
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, Int32(which), &entry) == 0 {
            which = ACL_NEXT_ENTRY.rawValue
            var tag = acl_tag_t(rawValue: 0)
            guard acl_get_tag_type(entry, &tag) == 0 else { return .unknown }
            // A deny entry takes rights away; only an allow entry can grant write.
            guard tag == ACL_EXTENDED_ALLOW else { continue }
            var permissions: acl_permset_t?
            guard acl_get_permset(entry, &permissions) == 0 else { return .unknown }
            for permission in Self.writePermissions
            where acl_get_perm_np(permissions, permission) != 0 {
                return .grantsWrite
            }
        }
        return .noWriteGrant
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

/// The configuration folder, `~/.aviary/`, or a root injected for tests
/// and the Debug-only `--root` option of the command.
///
/// Every path the loader reads is built here from the root: `config.yaml` (kind Global) and
/// `projects/<project-id>/config.yaml` (kind Project). Nothing is ever read from a project
/// folder: a `.aviary.yaml` or `config.yaml` inside a repository is never configuration
/// (importing suggestions from one is not built). `agents/<agent-id>.yaml` and
/// `bases/<base-name>.yaml` hold the Agent and BaseImage kinds. The first version lists them so
/// validation can refuse them, and never uses them.
public struct ConfigRoot: Sendable, Equatable {
    /// The folder's name in the home folder.
    public static let folderName = ".aviary"
    /// The Global file's name, and the name of each Project file.
    public static let fileName = "config.yaml"
    /// The folder of the Project files.
    public static let projectsFolderName = "projects"
    /// The folder of the Agent files.
    public static let agentsFolderName = "agents"
    /// The folder of the BaseImage files.
    public static let basesFolderName = "bases"
    /// The extension of an Agent or BaseImage file.
    public static let kindFileExtension = ".yaml"
    /// Mode 0700: only the user may list, read or write the folder.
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

    /// The name of a policy file.
    public static let policyFileName = "policy.yaml"
    /// The administrator's policy: `/Library/Application Support/Aviary/policy.yaml`.
    public static let systemPolicyPath = "/Library/Application Support/Aviary/" + policyFileName

    /// The person's own policy, `<root>/policy.yaml`. Aviary never writes it.
    public var policyFilePath: String { path + "/" + Self.policyFileName }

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
    /// (`agents/` or `bases/`), or `nil` for the Global, Project and Policy kinds.
    public func kindFolderPath(_ kind: ConfigKind) -> String? {
        switch kind {
        case .agent: return agentsFolderPath
        case .baseImage: return basesFolderPath
        case .global, .project, .policy: return nil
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
    // A root may already exist with a wider mode, while the folder should be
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
        // Only the root's own mode is enforced.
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
