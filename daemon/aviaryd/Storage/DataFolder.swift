import AviaryKit
import Foundation

/// The data folder of spec 13.9: `~/Library/Application Support/Aviary`, or `storage.root`.
///
/// The home folder is always a parameter. Nothing in this file asks the system for the real
/// home folder, so a caller that passes a temporary folder can never reach the real one.
public struct DataFolder: Sendable, Equatable {
    /// The absolute path of the data folder.
    public let root: URL

    /// The subfolders M0 needs (spec 13.9). Later tasks add the others.
    public static let subfolderNames = ["blobs", "logs"]

    public var blobs: URL { root.appendingPathComponent("blobs", isDirectory: true) }
    public var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }

    private init(root: URL) {
        self.root = root
    }

    /// The folder the data lives in: `storageRoot` when given (a leading `~` means `home`),
    /// else `<home>/Library/Application Support/Aviary`. Pure path work, touches nothing.
    public static func resolveRoot(home: URL, storageRoot: String? = nil) -> URL {
        guard let configured = storageRoot, !configured.isEmpty else {
            return
                home
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("Aviary", isDirectory: true)
        }
        var path = configured
        if path == "~" {
            path = home.path
        } else if path.hasPrefix("~/") {
            path = home.path + "/" + path.dropFirst(2)
        }
        if !path.hasPrefix("/") {
            // Spec is silent: a relative storage.root is read as relative to the home folder.
            path = home.path + "/" + path
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    /// Resolves the folder, creates it (mode 0700) and its subfolders, and returns it.
    /// Refuses a root that is a symbolic link. An existing folder is tightened to 0700.
    public static func open(home: URL, storageRoot: String? = nil) throws -> DataFolder {
        let root = resolveRoot(home: home, storageRoot: storageRoot)
        let folder = DataFolder(root: root)
        try Self.ensureDirectory(root, mode: 0o700, label: "The data folder")
        for name in subfolderNames {
            try Self.ensureDirectory(
                root.appendingPathComponent(name, isDirectory: true),
                mode: 0o700,
                label: "The folder \(name)"
            )
        }
        return folder
    }

    /// Creates `url` (and missing parents with default modes) and sets its mode. A symbolic
    /// link or a file in its place is an error.
    static func ensureDirectory(_ url: URL, mode: mode_t, label: String) throws {
        let path = url.path
        var info = stat()
        if lstat(path, &info) == 0 {
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                throw AviaryError(
                    .invalidState,
                    message: "\(label) at \(path) is a symbolic link. Aviary refuses it."
                )
            case S_IFDIR:
                break
            default:
                throw AviaryError(
                    .invalidState,
                    message: "\(label) at \(path) exists and is not a folder."
                )
            }
        } else {
            let parent = url.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(
                    at: parent,
                    withIntermediateDirectories: true
                )
            } catch {
                throw AviaryError(
                    .internal,
                    message:
                        "\(label) could not be created at \(path): \(error.localizedDescription)"
                )
            }
            if mkdir(path, mode) != 0 && errno != EEXIST {
                throw AviaryError(
                    .internal,
                    message:
                        "\(label) could not be created at \(path): \(String(cString: strerror(errno)))"
                )
            }
            // Re-check: the folder must not have become a link between the calls.
            if lstat(path, &info) != 0 || (info.st_mode & S_IFMT) != S_IFDIR {
                throw AviaryError(
                    .invalidState,
                    message: "\(label) at \(path) is not a plain folder."
                )
            }
        }
        if chmod(path, mode) != 0 {
            throw AviaryError(
                .internal,
                message:
                    "\(label) at \(path) could not be set to its mode: \(String(cString: strerror(errno)))"
            )
        }
    }
}
