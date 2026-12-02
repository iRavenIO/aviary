import AviaryKit
import Darwin
import Foundation

/// The system calls the folder probe makes, so a test can return `EPERM`.
protocol FolderSystem {
    /// Opens `path` as a folder and returns its descriptor, or -1 with `errno` set.
    func open(_ path: String) -> Int32
    /// Reads up to `limit` entries from the folder behind `fd`; returns 0 or an `errno`.
    func readEntries(_ fd: Int32, limit: Int) -> Int32
    func close(_ fd: Int32)
}

struct RealFolderSystem: FolderSystem {
    func open(_ path: String) -> Int32 {
        Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    }

    func readEntries(_ fd: Int32, limit: Int) -> Int32 {
        let copy = dup(fd)
        guard copy >= 0, let dir = fdopendir(copy) else {
            let code = errno
            if copy >= 0 { Darwin.close(copy) }
            return code
        }
        defer { closedir(dir) }
        var seen = 0
        while seen < limit {
            errno = 0
            guard readdir(dir) != nil else { return errno }
            seen += 1
        }
        return 0
    }

    func close(_ fd: Int32) { Darwin.close(fd) }
}

/// Checks that the daemon can read a project root before the workspace is made (amendment B9,
/// ruling T6). Reads only the top of the folder and takes nothing from the guest.
enum FolderAccess {
    /// Starting value: how many entries the probe reads.
    static let entryLimit = 16

    /// Throws `.shareRefused` when macOS or the file mode denies the folder.
    static func probe(
        _ path: String, homeFolder: String? = nil, system: any FolderSystem = RealFolderSystem()
    ) throws {
        let fd = system.open(path)
        if fd < 0 { throw error(for: errno, path: path, homeFolder: homeFolder) }
        defer { system.close(fd) }
        let code = system.readEntries(fd, limit: entryLimit)
        if code != 0 { throw error(for: code, path: path, homeFolder: homeFolder) }
    }

    /// The error for an `errno` on `path`. Only `EPERM` and `EACCES` give the access message.
    static func error(for code: Int32, path: String, homeFolder: String? = nil) -> AviaryError {
        switch code {
        case EPERM, EACCES:
            let grant = "allow access in System Settings, Privacy & Security, Files and Folders."
            var message = "Aviary can't read \(path)."
            if let kind = protectedKind(path, homeFolder: homeFolder) {
                message += " macOS protects \(kind). Please " + grant
            } else {
                message += " Check the folder's permissions, or " + grant
            }
            return AviaryError(.shareRefused, message: message)
        case ENOENT:
            // The sentence the share check already gives for a missing folder.
            return AviaryError(
                .shareRefused, message: "\(path) does not exist, which a VM can't share.")
        default:
            return AviaryError(
                .internal, message: "Can't read \(path): \(String(cString: strerror(code))).")
        }
    }

    /// Names the macOS-protected place that holds `path`, or nil. Used only to choose the sentence.
    static func protectedKind(_ path: String, homeFolder: String? = nil) -> String? {
        let home = homeFolder ?? NSHomeDirectory()
        let places: [(String, String)] = [
            (home + "/Desktop", "the Desktop folder"),
            (home + "/Documents", "the Documents folder"),
            (home + "/Downloads", "the Downloads folder"),
            (home + "/Library/Mobile Documents", "iCloud Drive"),
            ("/Volumes", "removable and network volumes"),
        ]
        for (prefix, name) in places where path == prefix || path.hasPrefix(prefix + "/") {
            return name
        }
        return nil
    }
}
