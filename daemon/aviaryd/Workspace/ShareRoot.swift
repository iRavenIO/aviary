import AviaryKit
import Darwin
import Foundation

/// The folders a share root must not be, contain or lie in (spec 9.13, amendment A8).
///
/// Every folder is compared by device and inode, never by path text. A folder that does not
/// exist cannot be reached by a link or a mount, so it is skipped.
public struct ForbiddenFolders: Sendable, Equatable {
    /// The system folders of spec 9.13. A root may not be one of them or lie below one.
    public static let specSystemFolders = [
        "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/private/var",
    ]

    /// The home folder. A root may be neither it nor an ancestor of it.
    public let homeFolder: String
    /// The configuration folder, `~/.aviary`.
    public let configRoot: String
    /// The data folder, `storage.root`.
    public let dataFolder: String
    /// The system folders. A parameter so that tests can run under a temporary folder.
    public let systemFolders: [String]

    public init(
        homeFolder: String, configRoot: String, dataFolder: String,
        systemFolders: [String] = ForbiddenFolders.specSystemFolders
    ) {
        self.homeFolder = homeFolder
        self.configRoot = configRoot
        self.dataFolder = dataFolder
        self.systemFolders = systemFolders
    }
}

extension ForbiddenFolders {
    /// The sensitive folder of the home folder that a Direct mount root is or lies in, or nil
    /// (review S8). In a Direct mount the agent writes the Mac's own files, so a root inside
    /// `~/Library`, `~/bin` or any dot-folder of the home folder (`~/.ssh`, `~/.gnupg`,
    /// `~/.aws`, `~/.config`, `~/.aviary` and so on) would let it plant keys, shell setup or
    /// launch agents. Components are compared with case ignored, as on the default volume.
    public func sensitiveFolder(forDirectRoot path: String) -> String? {
        func parts(_ text: String) -> [String] {
            text.split(separator: "/").map(String.init)
        }
        func resolved(_ text: String) -> String {
            guard let raw = realpath(text, nil) else { return text }
            defer { free(raw) }
            return String(cString: raw)
        }
        let root = parts(resolved(path))
        let home = parts(resolved(homeFolder))
        func below(_ base: [String], _ child: [String]) -> Bool {
            child.count >= base.count
                && zip(base, child).allSatisfy { $0.lowercased() == $1.lowercased() }
        }
        let config = parts(resolved(configRoot))
        if !config.isEmpty, below(config, root) { return configRoot }
        guard root.count > home.count, below(home, root) else { return nil }
        let first = root[home.count]
        if first.hasPrefix(".") || first.lowercased() == "bin" { return "~/" + first }
        guard first.lowercased() == "library" else { return nil }
        // ~/Library holds keychains, mail, cookies and app data; only its caches and the
        // developer folder may hold a project (the integration scenarios keep theirs in
        // ~/Library/Caches).
        if root.count > home.count + 2,
            ["caches", "developer"].contains(root[home.count + 1].lowercased())
        {
            return nil
        }
        return "~/" + first
    }
}

/// A folder of the Mac that a VM may reach, checked by identity and held by descriptor (spec
/// 9.13, amendment A8, ruling R9).
///
/// `open` opens the folder once and refuses it with `.shareRefused` when it is forbidden.
/// `verify()` repeats the check just before the share is made, so a path swapped for a link
/// between the two is refused (FS-12). The descriptor stays open until `close()` or `deinit`.
public final class ShareRoot: @unchecked Sendable {
    /// What the folder is for.
    public enum Kind: Sendable {
        /// A project root (Direct mount, or the project itself).
        case project
        /// A workspace folder, which may lie inside the data folder (spec 9.13, MC-3).
        case workspace
    }

    /// The entries the scan below the root reads before it stops (A8, task 3).
    public static let defaultScanLimit = 200_000
    /// The deepest folder the scan enters. Spec is silent: a fixed bound keeps the open
    /// descriptors few; a deeper tree is refused.
    public static let maxScanDepth = 100

    /// The verified folder, by its resolved path.
    public let url: URL
    /// The open descriptor of the folder. Valid until `close()`.
    public var descriptor: Int32 { lock.withLock { fd } }
    /// The device of the folder.
    public let device: dev_t
    /// The inode of the folder.
    public let inode: ino_t
    /// The kind it was opened for.
    public let kind: Kind

    private let forbidden: ForbiddenFolders
    private let lock = NSLock()
    private var fd: Int32

    private init(
        url: URL, fd: Int32, identity: FileIdentity, kind: Kind, forbidden: ForbiddenFolders
    ) {
        self.url = url
        self.fd = fd
        self.device = identity.device
        self.inode = identity.inode
        self.kind = kind
        self.forbidden = forbidden
    }

    deinit { close() }

    /// Closes the descriptor. Safe to call twice.
    public func close() {
        lock.withLock {
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }
    }

    // MARK: Open

    /// Opens `path` as a share root, or refuses it.
    ///
    /// The parents are resolved, then the last component is opened with `O_DIRECTORY` and
    /// `O_NOFOLLOW`. The root is refused when it, or an ancestor, is a forbidden folder; when it
    /// contains one; when it is the root of a volume; or when a scan below it that follows no
    /// link finds a forbidden identity or a mount point (R9). The scan stops at `scanLimit`
    /// entries and then refuses, and says so. With `scan` false the scan is left out: for a
    /// share folder of Aviary's own that was opened and scanned once already (review L3).
    public static func open(
        path: String, forbidden: ForbiddenFolders, kind: Kind = .project,
        scanLimit: Int = ShareRoot.defaultScanLimit,
        maxDepth: Int = ShareRoot.maxScanDepth, scan shouldScan: Bool = true
    ) throws -> ShareRoot {
        let opened: (fd: Int32, identity: FileIdentity, resolved: String)
        do {
            opened = try openFolder(path: path)
        } catch let refusal as Refusal {
            throw refusal.error(path: path)
        }
        do {
            let known = Resolved(forbidden)
            try known.check(fd: opened.fd, kind: kind)
            if shouldScan {
                try scan(
                    rootFD: opened.fd, rootDevice: opened.identity.device, known: known,
                    limit: scanLimit, maxDepth: maxDepth)
            }
        } catch let refusal as Refusal {
            Darwin.close(opened.fd)
            throw refusal.error(path: path)
        } catch {
            Darwin.close(opened.fd)
            throw error
        }
        return ShareRoot(
            url: URL(fileURLWithPath: opened.resolved, isDirectory: true), fd: opened.fd,
            identity: opened.identity, kind: kind, forbidden: forbidden)
    }

    /// The sensitive home folder this root is or lies in, or nil (review S8).
    public var sensitiveHomeFolder: String? {
        forbidden.sensitiveFolder(forDirectRoot: url.path)
    }

    /// Checks again, just before the share is made. It refuses when the path no longer leads to
    /// the same device and inode, when the path is now a link, when the folder was removed, or
    /// when the folder now breaks a rule of `open` (the forbidden folders are resolved afresh).
    /// The scan below the root is not repeated.
    public func verify() throws {
        let path = url.path
        let held = descriptor
        do {
            guard held >= 0 else { throw Refusal("was closed before it was verified") }
            var st = stat()
            guard fstat(held, &st) == 0 else { throw Refusal("can't be read any more") }
            guard FileIdentity(st) == FileIdentity(device: device, inode: inode) else {
                throw Refusal("changed identity")
            }
            guard st.st_nlink > 0 else { throw Refusal("was removed") }
            let now: (fd: Int32, identity: FileIdentity, resolved: String)
            do {
                now = try Self.openFolder(path: path)
            } catch let refusal as Refusal {
                throw Refusal("no longer leads to the folder that was checked: \(refusal.problem)")
            }
            defer { Darwin.close(now.fd) }
            guard now.identity == FileIdentity(device: device, inode: inode) else {
                throw Refusal(
                    "no longer leads to the folder that was checked (device or inode changed)")
            }
            try Resolved(forbidden).check(fd: now.fd, kind: kind)
        } catch let refusal as Refusal {
            throw refusal.error(path: path)
        }
    }

    // MARK: Opening one folder

    private static func openFolder(
        path: String
    ) throws -> (fd: Int32, identity: FileIdentity, resolved: String) {
        guard path.hasPrefix("/") else { throw Refusal("is not an absolute path") }
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed == "/" { throw Refusal("is the root folder") }
        let last = String(trimmed[trimmed.index(after: trimmed.lastIndex(of: "/")!)...])
        let parentText = String(trimmed[..<trimmed.lastIndex(of: "/")!])
        guard !last.isEmpty, last != ".", last != ".." else {
            throw Refusal("does not name a folder")
        }
        guard let parent = realPath(parentText.isEmpty ? "/" : parentText) else {
            throw Refusal("does not exist")
        }
        let resolved = (parent == "/" ? "" : parent) + "/" + last
        let fd = Darwin.open(resolved, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ELOOP || code == ENOTDIR || code == EMLINK {
                var link = stat()
                if lstat(resolved, &link) == 0, link.st_mode & S_IFMT == S_IFLNK {
                    throw Refusal("is a symbolic link\(linkTargetNote(resolved))")
                }
                throw Refusal("is not a folder")
            }
            if code == ENOENT { throw Refusal("does not exist") }
            throw Refusal("can't be opened (\(String(cString: strerror(code))))")
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            Darwin.close(fd)
            throw Refusal("can't be read")
        }
        return (fd, FileIdentity(st), resolved)
    }

    /// For a link used as a root: what its target would break, so the person sees the rule.
    private static func linkTargetNote(_ linkPath: String) -> String {
        guard let target = realPath(linkPath) else { return "" }
        return " to \(target)"
    }

    static func realPath(_ path: String) -> String? {
        guard let raw = realpath(path, nil) else { return nil }
        defer { free(raw) }
        return String(cString: raw)
    }

    // MARK: Scan below the root

    // A loop with its own stack, not recursion: a deep tree must not use up the thread's stack.
    private static func scan(
        rootFD: Int32, rootDevice: dev_t, known: Resolved, limit: Int, maxDepth: Int
    ) throws {
        struct Level {
            let fd: Int32
            let owned: Bool
            let prefix: String
            var names: [String]
        }
        var count = 0
        var levels: [Level] = []
        defer {
            for level in levels where level.owned { Darwin.close(level.fd) }
        }
        levels.append(
            Level(fd: rootFD, owned: false, prefix: "", names: try entryNames(rootFD) ?? []))
        while var level = levels.popLast() {
            guard let name = level.names.popLast() else {
                if level.owned { Darwin.close(level.fd) }
                continue
            }
            levels.append(level)
            count += 1
            if count > limit {
                throw Refusal(
                    "has more than \(limit) entries; the check stopped before it finished")
            }
            var st = stat()
            guard fstatat(level.fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                st.st_mode & S_IFMT == S_IFDIR
            else { continue }
            // The descriptor, not the earlier lstat, decides: a swap for a link fails here.
            let child = openat(level.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if child < 0 { continue }
            var opened = stat()
            guard fstat(child, &opened) == 0 else {
                Darwin.close(child)
                continue
            }
            let here = level.prefix + name
            if opened.st_dev != rootDevice {
                Darwin.close(child)
                throw Refusal("contains a mount point (\(here))")
            }
            if let label = known.label(of: FileIdentity(opened)) {
                Darwin.close(child)
                throw Refusal("contains \(label) (\(here))")
            }
            // `levels.count` is the depth of `child` below the root.
            guard levels.count <= maxDepth else {
                Darwin.close(child)
                throw Refusal("is nested deeper than \(maxDepth) folders; the check stopped")
            }
            let names: [String]
            do {
                names = try entryNames(child) ?? []
            } catch {
                Darwin.close(child)
                throw error
            }
            levels.append(Level(fd: child, owned: true, prefix: here + "/", names: names))
        }
    }

    /// The names in a folder, without `.` and `..`. Nil when the folder can't be read: the share
    /// could not read it either.
    /// Entries are counted while reading and the read stops with a refusal above `limit`, so a
    /// huge folder is never held in memory (finding L4). The default is the scan limit.
    private static func entryNames(
        _ dirFD: Int32, limit: Int = ShareRoot.defaultScanLimit
    ) throws -> [String]? {
        let copy = Darwin.dup(dirFD)
        guard copy >= 0 else { throw Refusal("can't be scanned (no descriptor)") }
        guard let stream = fdopendir(copy) else {
            Darwin.close(copy)
            return nil
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            guard names.count < limit else {
                throw Refusal(
                    "has a folder with more than \(limit) entries; "
                        + "the check stopped before it finished"
                )
            }
            names.append(name)
        }
        return names
    }
}

// MARK: - Identity

/// Device and inode of a file.
struct FileIdentity: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(device: dev_t, inode: ino_t) {
        self.device = device
        self.inode = inode
    }

    init(_ st: stat) {
        self.init(device: st.st_dev, inode: st.st_ino)
    }

    /// The identity of a folder and of each of its ancestors, nearest first, found through `..`
    /// on descriptors. `nil` when `path` can't be opened (the path is followed, as a forbidden
    /// folder given as a link means its target).
    static func chain(ofPath path: String) -> [FileIdentity]? {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        return chain(ofDescriptor: fd)
    }

    /// As `chain(ofPath:)`, for an open folder. Closes `fd`.
    static func chain(ofDescriptor fd: Int32) -> [FileIdentity] {
        var current = fd
        var result: [FileIdentity] = []
        for _ in 0..<4096 {
            var st = stat()
            guard fstat(current, &st) == 0 else { break }
            let identity = FileIdentity(st)
            if result.last == identity { break }
            result.append(identity)
            let up = openat(current, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            Darwin.close(current)
            current = -1
            if up < 0 { break }
            current = up
        }
        if current >= 0 { Darwin.close(current) }
        return result
    }
}

/// A rule broken, before the path is known.
struct Refusal: Error {
    let problem: String

    init(_ problem: String) { self.problem = problem }

    func error(path: String) -> AviaryError {
        AviaryError(
            .shareRefused,
            message:
                "\(path) \(problem), which a VM can't share. Use the project's own folder, such as ~/Projects/web-app."
        )
    }
}

/// The forbidden folders of one check, resolved to identities.
private struct Resolved {
    let home: [FileIdentity]?
    let config: [FileIdentity]?
    let data: [FileIdentity]?
    let system: [(path: String, identity: FileIdentity)]
    let slash: FileIdentity?
    let volumes: FileIdentity?

    init(_ forbidden: ForbiddenFolders) {
        home = FileIdentity.chain(ofPath: forbidden.homeFolder)
        config = FileIdentity.chain(ofPath: forbidden.configRoot)
        data = FileIdentity.chain(ofPath: forbidden.dataFolder)
        system = forbidden.systemFolders.compactMap { path in
            FileIdentity.chain(ofPath: path).flatMap { $0.first }.map { (path, $0) }
        }
        slash = FileIdentity.chain(ofPath: "/")?.first
        volumes = FileIdentity.chain(ofPath: "/Volumes")?.first
    }

    /// What a forbidden folder found below a root is called, or `nil` when it is not forbidden.
    func label(of identity: FileIdentity) -> String? {
        if identity == home?.first { return "the home folder" }
        if identity == config?.first { return "the configuration folder (~/.aviary)" }
        if identity == data?.first { return "the data folder (storage.root)" }
        if let hit = system.first(where: { $0.identity == identity }) {
            return "the system folder \(hit.path)"
        }
        if identity == slash { return "the root folder" }
        if identity == volumes { return "the folder of mounted volumes (/Volumes)" }
        return nil
    }

    /// Throws the rule the root at `fd` breaks, by identity.
    func check(fd: Int32, kind: ShareRoot.Kind) throws {
        let copy = Darwin.dup(fd)
        guard copy >= 0 else { throw Refusal("can't be checked (no descriptor)") }
        let chain = FileIdentity.chain(ofDescriptor: copy)
        guard let root = chain.first else { throw Refusal("can't be read") }
        let above = Set(chain.dropFirst())

        if root == slash { throw Refusal("is the root folder") }
        if root == volumes { throw Refusal("is the folder of mounted volumes (/Volumes)") }
        if root == home?.first { throw Refusal("is the home folder") }
        if let home, home.dropFirst().contains(root) {
            throw Refusal("contains the home folder")
        }
        if root == config?.first { throw Refusal("is the configuration folder (~/.aviary)") }
        if let config, config.dropFirst().contains(root) {
            throw Refusal("contains the configuration folder (~/.aviary)")
        }
        if let config, let first = config.first, above.contains(first) {
            throw Refusal("is inside the configuration folder (~/.aviary)")
        }
        if root == data?.first { throw Refusal("is the data folder (storage.root)") }
        if let data, data.dropFirst().contains(root) {
            throw Refusal("contains the data folder (storage.root)")
        }
        if let data, let first = data.first, above.contains(first), kind == .project {
            throw Refusal("is inside the data folder (storage.root) and is not a workspace")
        }
        for folder in system {
            if root == folder.identity { throw Refusal("is the system folder \(folder.path)") }
            if above.contains(folder.identity) {
                throw Refusal("is in the system folder \(folder.path)")
            }
        }
        // A volume's root: its device differs from its parent's.
        let up = openat(fd, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if up >= 0 {
            defer { Darwin.close(up) }
            var parent = stat()
            if fstat(up, &parent) == 0, parent.st_dev != root.device {
                throw Refusal("is the root of a volume")
            }
        }
    }
}
