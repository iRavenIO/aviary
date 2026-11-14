import AviaryKit
import Foundation
import os

/// A configuration file as `ConfigStore.read` found it: `readConfigFile(path) -> (text, hash,
/// diagnostics)` of spec 14.1.
public struct ConfigFileText: Codable, Sendable, Equatable {
    /// The file's absolute path.
    public let path: String
    /// The kind its place in the configuration root gives it.
    public let kind: ConfigKind
    /// False when no file is at the path yet.
    public let exists: Bool
    /// The file's text. Empty when the file does not exist.
    public let text: String
    /// The SHA-256 of the file's bytes, or `ConfigStore.missingFileHash` when it does not
    /// exist. A save carries it back as its base hash.
    public let hash: String
    /// The findings of the three passes of spec 13.7. Empty for a valid or missing file.
    public let diagnostics: [Diagnostic]
}

/// What a save gave: `SaveResult` of spec 14.1.
public struct ConfigSaveResult: Codable, Sendable, Equatable {
    /// The file's absolute path.
    public let path: String
    /// The SHA-256 of the saved bytes: the base hash of the next save.
    public let hash: String
}

/// What the app offers when a save is refused because the file changed on disk (spec 13.7,
/// CF-10).
///
/// Both are done with the store's own calls, so neither skips a check:
/// - Reload: `read(path)` again; the editor shows the text on disk and its hash.
/// - Overwrite: `read(path)` for the hash now on disk, then `save` the editor's text with that
///   hash as its base. If the file changes again in between, that save is refused too.
public enum ConfigConflictChoice: String, Codable, Sendable, CaseIterable {
    case reload = "Reload"
    case overwrite = "Overwrite"
}

/// Reads, validates and saves the configuration files of the root (spec 13.7 "Saving", 14.1
/// `readConfigFile`, `validateConfig`, `saveConfigFile`).
///
/// A save:
/// 1. refuses a path that is not the Global file or a Project file of the root, and a symbolic
///    link in place of the file or of any folder from the root down to it (never followed);
/// 2. validates the whole text with all three passes through the loader, and refuses an invalid
///    text with its diagnostics (`configInvalid`);
/// 3. refuses with `conflict` when the file on disk no longer has the base hash the editor
///    started from, offering Reload or Overwrite (`ConfigConflictChoice`);
/// 4. writes a temporary file in the same folder, mode 0600, flushes it, checks the links and
///    the base hash again, renames it over the file and flushes the folder. A crash at any step
///    leaves either the old file or the new one, whole; never a partial file.
///
/// The file is mode 0600 and its folder 0700. The store saves whole file texts only. No copy
/// goes to `history/`, and nothing watches the files: both are deferred by ADR 0006.
///
/// The store is an actor and no call suspends, so two saves of one file never interleave: the
/// second sees the first one's hash on disk and is refused.
public actor ConfigStore {
    /// The hash of a file that does not exist. A save with this base hash creates the file and
    /// is refused when a file is already there.
    // Spec is silent on the base hash of a file not created yet; an empty string is used, which
    // can never equal a SHA-256.
    public static let missingFileHash = ""
    /// Mode 0600: only the user may read or write a configuration file.
    // Spec is silent on the file mode (13.1 gives the folder's, 0700); 0600 is the task's.
    public static let filePermissions = 0o600
    /// Mode 0700 for the folder of a saved file (spec 13.1).
    public static let folderPermissions = ConfigRoot.folderPermissions
    /// The name of a temporary file starts with this; the loader never reads such a file.
    public static let temporaryFilePrefix = "." + ConfigRoot.fileName + ".saving-"

    /// The loader that validates every text and finds the other projects.
    public nonisolated let loader: ConfigLoader
    private let fileSystem: any ConfigStoreFileSystem
    private let logger = Logger(subsystem: "com.iraven.aviary", category: "config")

    /// A store over `fileSystem`, for `root` (by default `~/.aviary` in `homeDirectory`).
    public init(
        homeDirectory: String,
        root: ConfigRoot? = nil,
        fileSystem: any ConfigStoreFileSystem,
        physicalMemory: UInt64,
        clock: @escaping @Sendable () -> Date
    ) {
        self.fileSystem = fileSystem
        self.loader = ConfigLoader(
            homeDirectory: homeDirectory, root: root, fileSystem: fileSystem,
            physicalMemory: physicalMemory, clock: clock)
    }

    /// The store of this Mac: the real home folder and file system. Never used by tests.
    public static func forThisMac(root: ConfigRoot? = nil) -> ConfigStore {
        ConfigStore(
            homeDirectory: NSHomeDirectory(), root: root,
            fileSystem: LocalConfigStoreFileSystem(),
            physicalMemory: ProcessInfo.processInfo.physicalMemory, clock: { Date() })
    }

    // MARK: Calls of spec 14.1

    /// The text of the file at `path`, its hash and the findings of the three passes.
    public func read(path: String) throws(AviaryError) -> ConfigFileText {
        let location = try locate(path)
        try refuseLinks(location)
        guard let data = try onDisk(location) else {
            return ConfigFileText(
                path: location.path, kind: location.kind, exists: false, text: "",
                hash: Self.missingFileHash, diagnostics: [])
        }
        return ConfigFileText(
            path: location.path, kind: location.kind, exists: true,
            text: String(decoding: data, as: UTF8.self), hash: ContentHash.sha256Hex(data),
            diagnostics: validation(of: data, at: location).diagnostics)
    }

    /// The findings of the three passes for `text` as the file at `path`. Empty when the text
    /// is valid. Nothing is written.
    public func validate(path: String, text: String) throws(AviaryError) -> [Diagnostic] {
        let location = try locate(path)
        return validation(of: Data(text.utf8), at: location).diagnostics
    }

    /// Saves `text` as the whole file at `path`, when it is valid and the file on disk still
    /// has `baseHash`.
    public func save(path: String, text: String, baseHash: String) throws(AviaryError)
        -> ConfigSaveResult
    {
        let location = try locate(path)
        try refuseLinks(location)

        let data = Data(text.utf8)
        let result = validation(of: data, at: location)
        guard result.isValid else {
            logger.info("refused an invalid save of \(location.path, privacy: .private)")
            throw AviaryError.configInvalid(
                result.diagnostics,
                message: "\(shown(location.path)) was not saved: "
                    + Self.count(result.diagnostics) + " in the new text.")
        }
        try requireBase(baseHash, at: location)

        try prepareFolders(location)
        removeLeftoverTemporaryFiles(in: location.folder)
        let temporary =
            location.folder + "/" + Self.temporaryFilePrefix + UUID().uuidString.lowercased()
        do {
            try fileSystem.createExclusiveFile(
                atPath: temporary, permissions: Self.filePermissions)
            try fileSystem.write(data, toFileAtPath: temporary)
            try fileSystem.synchronizeFile(atPath: temporary)
            // The file may have changed, or been replaced by a link, while the temporary file
            // was written: check again just before the rename.
            try refuseLinks(location)
            try requireBase(baseHash, at: location)
            try fileSystem.rename(temporary, to: location.path)
        } catch {
            try? fileSystem.removeFile(atPath: temporary)
            if error.code == .conflict || error.code == .invalidState { throw error }
            logger.error("save of \(location.path, privacy: .private) failed: \(error.message)")
            throw AviaryError(
                .internal,
                message: "\(shown(location.path)) was not saved; the file on disk is unchanged. "
                    + error.message)
        }
        do {
            try fileSystem.synchronizeDirectory(atPath: location.folder)
        } catch {
            // Spec is silent on a failed flush after the rename. The new text is in place, but
            // may not survive a power loss; the save is reported as failed so the editor
            // reloads instead of assuming either version.
            logger.error("flush of \(location.folder, privacy: .private) failed: \(error.message)")
            throw AviaryError(
                .internal,
                message: "\(shown(location.path)) was replaced, but the change may not be on "
                    + "the disk yet. \(ConfigConflictChoice.reload.rawValue) to see the file. "
                    + error.message)
        }
        logger.info("saved \(location.path, privacy: .private)")
        return ConfigSaveResult(path: location.path, hash: ContentHash.sha256Hex(data))
    }

    // MARK: Steps

    /// A configuration file of the root: where it is, its kind, and the folders from the root
    /// down to it.
    struct Location {
        let path: String
        let kind: ConfigKind
        let projectID: String?
        /// The file's folder, the last of `folders`.
        let folder: String
        /// The root, then each folder down to the file's own.
        let folders: [String]
    }

    /// The location of `path`, which must be the Global file or a Project file of the root.
    // Spec is silent on saving other paths. The store reads and writes only the files the
    // loader reads (13.1, MC-12): Agent and BaseImage files are refused in the first version
    // (ADR 0006), and nothing outside the root is ever written.
    func locate(_ path: String) throws(AviaryError) -> Location {
        let root = loader.root
        if path == root.globalFilePath {
            return Location(
                path: path, kind: .global, projectID: nil, folder: root.path,
                folders: [root.path])
        }
        let prefix = root.projectsFolderPath + "/"
        let suffix = "/" + ConfigRoot.fileName
        if path.hasPrefix(prefix) && path.hasSuffix(suffix)
            && path.count > prefix.count + suffix.count
        {
            let id = String(path.dropFirst(prefix.count).dropLast(suffix.count))
            if let built = root.projectFilePath(id: id), built == path {
                let folder = root.projectsFolderPath + "/" + id
                return Location(
                    path: path, kind: .project, projectID: id, folder: folder,
                    folders: [root.path, root.projectsFolderPath, folder])
            }
        }
        throw AviaryError(
            .notFound,
            message: "\(shown(path)) is not an Aviary configuration file. Aviary saves "
                + "\(shown(root.globalFilePath)) and "
                + "\(shown(root.projectsFolderPath))/<project>/\(ConfigRoot.fileName) only.")
    }

    /// Refuses a symbolic link, or anything but a folder, in place of a folder from the root
    /// down, and a link or anything but a regular file in place of the file.
    // Spec is silent on links. The root is checked too: for the Global file it is the file's
    // folder. Folders above the root are not checked.
    func refuseLinks(_ location: Location) throws(AviaryError) {
        for folder in location.folders {
            switch fileSystem.linkKind(atPath: folder) {
            case .missing, .directory:
                continue
            case .symbolicLink:
                throw refusal(folder, "is a symbolic link", location)
            case .file, .other:
                throw refusal(folder, "is not a folder", location)
            }
        }
        switch fileSystem.linkKind(atPath: location.path) {
        case .missing, .file:
            return
        case .symbolicLink:
            throw refusal(location.path, "is a symbolic link", location)
        case .directory, .other:
            throw refusal(location.path, "is not a regular file", location)
        }
    }

    /// The bytes of the file, or `nil` when there is none.
    func onDisk(_ location: Location) throws(AviaryError) -> Data? {
        switch fileSystem.readFileWithoutFollowingLinks(atPath: location.path) {
        case .missing:
            return nil
        case .contents(let data):
            return data
        case .unreadable(let reason):
            throw AviaryError(
                .invalidState, message: "\(shown(location.path)) cannot be read: \(reason).")
        }
    }

    /// Refuses with `conflict` when the file on disk does not have `baseHash`.
    func requireBase(_ baseHash: String, at location: Location) throws(AviaryError) {
        let current = try onDisk(location).map { ContentHash.sha256Hex($0) } ?? Self.missingFileHash
        guard current == baseHash else {
            logger.info("refused a save of \(location.path, privacy: .private): changed on disk")
            throw AviaryError(
                .conflict,
                message: "\(shown(location.path)) changed on disk since it was opened, so it was "
                    + "not saved. \(ConfigConflictChoice.reload.rawValue) to see the file on "
                    + "disk, or \(ConfigConflictChoice.overwrite.rawValue) to replace it with "
                    + "your text.")
        }
    }

    /// The three passes over `data` as the file at `location`. The other known projects are
    /// those the loader finds now, without this file's own project.
    func validation(of data: Data, at location: Location) -> FileValidation {
        let others = loader.load().projects
            .filter { $0.projectID != location.projectID }
            .compactMap(\.recordedProjectPath)
        return loader.validate(
            data, filePath: location.path, expectedKind: location.kind, projectPaths: others)
    }

    /// Creates the missing folders from the root down, mode 0700, and sets the file's folder to
    /// mode 0700.
    // Spec is silent on saving a Project file whose folder does not exist yet; it is created,
    // like the root (13.1). Only the file's own folder has its mode enforced.
    func prepareFolders(_ location: Location) throws(AviaryError) {
        for folder in location.folders where fileSystem.linkKind(atPath: folder) == .missing {
            try fileSystem.makeDirectory(atPath: folder, permissions: Self.folderPermissions)
        }
        let mode = fileSystem.permissions(atPath: location.folder).map { $0 & 0o777 }
        if mode != Self.folderPermissions {
            try fileSystem.setPermissionsWithoutFollowingLinks(
                Self.folderPermissions, atPath: location.folder)
        }
    }

    /// Removes temporary files a crash left in `folder`. A failure only leaves them there.
    // Spec is silent on leftovers of a crashed save; the next save of a file in the folder
    // removes them. Only regular files are removed, never what a link points to.
    func removeLeftoverTemporaryFiles(in folder: String) {
        for name in fileSystem.directoryEntries(atPath: folder) ?? []
        where name.hasPrefix(Self.temporaryFilePrefix) {
            let path = folder + "/" + name
            if fileSystem.linkKind(atPath: path) == .file {
                try? fileSystem.removeFile(atPath: path)
            }
        }
    }

    // MARK: Messages

    private func refusal(_ path: String, _ problem: String, _ location: Location)
        -> AviaryError
    {
        logger.info("refused \(location.path, privacy: .private): \(problem, privacy: .public)")
        return AviaryError(
            .invalidState,
            message: "\(shown(path)) \(problem); Aviary does not follow links in its settings "
                + "folder. Replace it with a real \(path == location.path ? "file" : "folder").")
    }

    /// `path` with the home folder shown as `~`, as spec 13.7 shows paths.
    private func shown(_ path: String) -> String {
        let home = loader.homeDirectory
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    private static func count(_ diagnostics: [Diagnostic]) -> String {
        diagnostics.count == 1 ? "1 problem" : "\(diagnostics.count) problems"
    }
}
