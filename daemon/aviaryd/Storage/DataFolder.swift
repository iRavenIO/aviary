import AviaryKit
import Foundation

/// The data folder: `~/Library/Application Support/Aviary`, or `storage.root`.
///
/// The home folder is always a parameter. Nothing in this file asks the system for the real
/// home folder, so a caller that passes a temporary folder can never reach the real one.
public struct DataFolder: Sendable, Equatable {
    /// The absolute path of the data folder.
    public let root: URL

    /// The subfolders `open` creates, parents before children. `projects/`
    /// comes with the task that first writes there.
    public static let subfolderNames = [
        "blobs", "logs", "downloads", "images", "images/base", "images/project",
        "images/.building", "vms", "runs", "browser",
    ]

    /// The folders kept out of Time Machine because they are large and can be rebuilt.
    public static let timeMachineExcludedNames = ["vms", "images", "downloads"]

    public var blobs: URL { root.appendingPathComponent("blobs", isDirectory: true) }
    public var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public var downloads: URL { root.appendingPathComponent("downloads", isDirectory: true) }
    /// `registry-cache/`: the container image cache of av-registry. Made by
    /// the daemon when it starts the helper, not by `open`.
    public var registryCache: URL {
        root.appendingPathComponent("registry-cache", isDirectory: true)
    }
    public var images: URL { root.appendingPathComponent("images", isDirectory: true) }
    public var baseImages: URL { images.appendingPathComponent("base", isDirectory: true) }
    public var projectImages: URL { images.appendingPathComponent("project", isDirectory: true) }
    public var buildingImages: URL { images.appendingPathComponent(".building", isDirectory: true) }
    /// `images/custom/`: the golden images a person prepares by hand. Made on the first install, not by `open`.
    public var customImages: URL { images.appendingPathComponent("custom", isDirectory: true) }
    public var vms: URL { root.appendingPathComponent("vms", isDirectory: true) }

    public var runs: URL { root.appendingPathComponent("runs", isDirectory: true) }
    /// `browser/`: the browser data scopes of the agent browser.
    public var browser: URL { root.appendingPathComponent("browser", isDirectory: true) }

    /// `runs/<run-id>/`.
    public func runFolder(_ id: RunID) -> URL {
        runs.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    /// `runs/<run-id>/baseline/`.
    public func baseline(_ id: RunID) -> URL {
        runFolder(id).appendingPathComponent("baseline", isDirectory: true)
    }

    /// `runs/<run-id>/staging/`: never shared.
    public func staging(_ id: RunID) -> URL {
        runFolder(id).appendingPathComponent("staging", isDirectory: true)
    }

    /// `runs/<run-id>/workspace/`: where the workspace moves after the VM stops.
    public func workspace(_ id: RunID) -> URL {
        runFolder(id).appendingPathComponent("workspace", isDirectory: true)
    }

    /// `vms/<vm-id>/share/`.
    public func shareFolder(_ id: VMID) throws -> URL {
        try vmFolder(id).appendingPathComponent("share", isDirectory: true)
    }

    /// `vms/<vm-id>/share/workspace/`.
    public func shareWorkspace(_ id: VMID) throws -> URL {
        try shareFolder(id).appendingPathComponent("workspace", isDirectory: true)
    }

    /// `images/base/<base-id>/`.
    public func baseImageFolder(_ id: BaseImageID) -> URL {
        baseImages.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    /// `images/project/<image-id>/`.
    public func projectImageFolder(_ id: ImageID) -> URL {
        projectImages.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    /// `images/custom/<cimg-id>/`.
    public func customImageFolder(_ id: CustomImageID) -> URL {
        customImages.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    /// `images/.building/<build-id>/`.
    public func buildFolder(_ id: BuildID) -> URL {
        buildingImages.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    /// `vms/<vm-id>/`. The id must be a well-formed VM id, so it can never name a path outside
    /// `vms/`.
    public func vmFolder(_ id: VMID) throws -> URL {
        guard id.number != nil else {
            throw AviaryError(.invalidState, message: "\"\(id.rawValue)\" is not a VM id.")
        }
        return vms.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    /// The call that keeps one folder out of Time Machine.
    public typealias TimeMachineExclusion = @Sendable (URL) throws -> Void

    /// The real call: `tmutil addexclusion <path>`. Only the daemon passes this; no test does.
    public static let tmutilExclusion: TimeMachineExclusion = { url in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
        process.arguments = ["addexclusion", url.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(
                decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw AviaryError(
                .internal,
                message:
                    "tmutil could not exclude \(url.path) from Time Machine: \(text.trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }
    }

    /// Keeps `vms/`, `images/` and `downloads/` out of Time Machine by calling
    /// `exclude` once for each. `open` never does this by itself.
    public func excludeFromTimeMachine(using exclude: TimeMachineExclusion) throws {
        for name in Self.timeMachineExcludedNames {
            try exclude(root.appendingPathComponent(name, isDirectory: true))
        }
    }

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
            // A relative storage.root is read as relative to the home folder.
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

    /// Opens a data folder that already exists, for reading only (the CLI reads the
    /// data folder and never changes it). Creates nothing and changes no mode. Returns nil when
    /// nothing is at `root`. Refuses a root that is a symbolic link or not a folder, as `open`
    /// does. Subfolders may be missing; a reader treats a missing one as empty.
    public static func openReadOnly(root: URL) throws -> DataFolder? {
        let path = root.path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw AviaryError(
                .internal,
                message:
                    "The data folder at \(path) could not be read: \(String(cString: strerror(errno)))"
            )
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            return DataFolder(root: URL(fileURLWithPath: path, isDirectory: true))
        case S_IFLNK:
            throw AviaryError(
                .invalidState,
                message: "The data folder at \(path) is a symbolic link. Aviary refuses it.")
        default:
            throw AviaryError(
                .invalidState, message: "The data folder at \(path) exists and is not a folder.")
        }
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

// MARK: Log reserve

extension DataFolder {
    /// The size of the log reserve: room for the failure record and the end markers.
    public static let logReserveBytes: UInt64 = 64 << 20

    /// `log-reserve`: a file of real, allocated blocks that holds disk space for the log.
    public var logReserve: URL { root.appendingPathComponent("log-reserve", isDirectory: false) }

    /// Makes the reserve file, or keeps it when it already holds `bytes` of allocated blocks.
    /// The blocks are written, not only promised, so another writer cannot take the space. A
    /// symbolic link or anything other than a plain file in its place is refused and left as it
    /// is. A partial file is removed again when the space runs out.
    public func makeLogReserve(bytes: UInt64 = DataFolder.logReserveBytes) throws {
        let path = logReserve.path
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP {
                throw AviaryError(
                    .invalidState,
                    message: "The log reserve at \(path) is a symbolic link. Aviary refuses it.")
            }
            throw Self.reserveError(path, code)
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.reserveError(path, errno) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw AviaryError(
                .invalidState,
                message: "The log reserve at \(path) is not a plain file. Aviary refuses it.")
        }
        if info.st_size == off_t(bytes), UInt64(info.st_blocks) * 512 >= bytes { return }
        do {
            try Self.fillReserve(fd, bytes: bytes, path: path)
        } catch {
            _ = ftruncate(fd, 0)
            _ = unlink(path)
            throw error
        }
    }

    /// Removes the reserve file, so its space is free for the failure record. Nothing there is
    /// not an error.
    public func releaseLogReserve() throws {
        if unlink(logReserve.path) != 0 && errno != ENOENT {
            throw Self.reserveError(logReserve.path, errno)
        }
    }

    private static func fillReserve(_ fd: Int32, bytes: UInt64, path: String) throws {
        guard ftruncate(fd, 0) == 0 else { throw reserveError(path, errno) }
        let chunk = [UInt8](repeating: 0, count: 1 << 20)
        var written: UInt64 = 0
        while written < bytes {
            let count = Int(min(UInt64(chunk.count), bytes - written))
            let result = chunk.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, count) }
            if result < 0 {
                if errno == EINTR { continue }
                throw reserveError(path, errno)
            }
            written += UInt64(result)
        }
        if fcntl(fd, F_FULLFSYNC) != 0 && fsync(fd) != 0 { throw reserveError(path, errno) }
    }

    private static func reserveError(_ path: String, _ code: Int32) -> AviaryError {
        AviaryError(
            .internal,
            message:
                "The log reserve at \(path) could not be made: \(String(cString: strerror(code)))")
    }
}
