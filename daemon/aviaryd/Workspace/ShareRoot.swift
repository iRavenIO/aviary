import AviaryKit
import Darwin
import Foundation

/// Ends a folder scan that nobody waits for any more. The caller binds `requested` around the
/// check; the scan asks it between folders and between batches of names.
public enum FolderScanStop {
    @TaskLocal public static var requested: (@Sendable () -> Bool)?

    static var isRequested: Bool { requested?() == true }
}

/// How the folder check opens a folder below another, and which errors it may pass over.
enum FolderOpen {
    /// Set by a test: the `errno` an open of `name` fails with, nil for a real open.
    @TaskLocal static var fault: (@Sendable (_ name: String) -> Int32?)?

    static func at(_ dirFD: Int32, _ name: String, _ flags: Int32 = 0) -> Int32 {
        if let code = fault?(name) {
            errno = code
            return -1
        }
        return openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | flags)
    }

    /// The only errors the check passes over. An entry that is gone (ENOENT) is not there for
    /// the guest either. What the service itself may not read (EACCES, EPERM) the guest cannot
    /// read either: the share is served with the service's own rights. Anything else, such as no
    /// free descriptor, says nothing about what is in the folder, so the share is refused.
    static func mayPassOver(_ code: Int32) -> Bool {
        code == ENOENT || code == EACCES || code == EPERM
    }

    static func refusal(_ what: String, _ code: Int32) -> Refusal {
        Refusal("can't be checked (\(what): \(String(cString: strerror(code))))")
    }
}

/// The folders a share root must not be, contain or lie in.
///
/// Every folder is compared by device and inode, never by path text. A folder that does not
/// exist cannot be reached by a link or a mount, so it is skipped.
public struct ForbiddenFolders: Sendable, Equatable {
    /// The system folders. A root may not be one of them or lie below one.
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
    /// The sensitive folder of the home folder that a Direct mount root is or lies in, or nil. In a Direct mount the agent writes the Mac's own files, so a root inside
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

/// A folder of the Mac that a VM may reach, checked by identity and held by descriptor.
///
/// `open` opens the folder once and refuses it with `.shareRefused` when it is forbidden.
/// `verify()` repeats the check just before the share is made, so a path swapped for a link
/// between the two is refused. The descriptor stays open until `close()` or `deinit`.
public final class ShareRoot: @unchecked Sendable {
    /// What the folder is for.
    public enum Kind: Sendable {
        /// A project root (Direct mount, or the project itself).
        case project
        /// A workspace folder, which may lie inside the data folder.
        case workspace
    }

    /// The entries the scan below the root reads before it stops.
    public static let defaultScanLimit = 1_000_000
    /// The deepest folder the scan enters. A fixed bound keeps the open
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
    /// link finds a forbidden identity or a mount point. The scan stops at `scanLimit`
    /// entries and then refuses, and says so. With `scan` false the scan is left out: for a
    /// share folder of Aviary's own that was opened and scanned once already.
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
            let known = try Resolved(forbidden)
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

    /// The sensitive home folder this root is or lies in, or nil.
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
            let known = try Resolved(forbidden)
            try known.check(fd: now.fd, kind: kind)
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
    // Only the names of folders are kept: any other entry is counted and needs no further look.
    private static func scan(
        rootFD: Int32, rootDevice: dev_t, known: Resolved, limit: Int, maxDepth: Int
    ) throws {
        struct Level {
            let fd: Int32
            let owned: Bool
            let prefix: String
            var folders: [String]
        }
        var reader = FolderReader(limit: limit)
        var levels: [Level] = []
        defer {
            for level in levels where level.owned { Darwin.close(level.fd) }
        }
        levels.append(
            Level(fd: rootFD, owned: false, prefix: "", folders: try reader.folders(in: rootFD)))
        while var level = levels.popLast() {
            guard let name = level.folders.popLast() else {
                if level.owned { Darwin.close(level.fd) }
                continue
            }
            levels.append(level)
            if FolderScanStop.isRequested { throw Refusal("was not checked to the end") }
            // The descriptor, not the listed type, decides: a swap for a link fails here.
            let child = FolderOpen.at(level.fd, name, O_NOFOLLOW)
            if child < 0 {
                let code = errno
                if FolderOpen.mayPassOver(code) { continue }
                throw FolderOpen.refusal(level.prefix + name, code)
            }
            var opened = stat()
            guard fstat(child, &opened) == 0 else {
                let code = errno
                Darwin.close(child)
                throw FolderOpen.refusal(level.prefix + name, code)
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
                throw Refusal.ownSentence(
                    "is nested deeper than \(maxDepth) folders. Choose a folder further down.")
            }
            let folders: [String]
            do {
                folders = try reader.folders(in: child)
            } catch {
                Darwin.close(child)
                throw error
            }
            levels.append(Level(fd: child, owned: true, prefix: here + "/", folders: folders))
        }
    }
}

// MARK: - Reading a folder

/// Reads the folders in a folder, many entries in one call (`getattrlistbulk`), and counts every
/// entry of the whole scan while it reads. Above `limit` it refuses, so neither a huge folder
/// nor a huge tree is ever held in memory.
struct FolderReader {
    let limit: Int
    /// The entries read so far, in all folders.
    private(set) var count = 0
    private var buffer = [UInt8](repeating: 0, count: 128 * 1024)

    init(limit: Int) { self.limit = limit }

    /// The names of the folders in `dirFD`, without `.` and `..`. Empty when the service may not
    /// read the folder (`FolderOpen.mayPassOver`); any other failure refuses.
    mutating func folders(in dirFD: Int32) throws -> [String] {
        // A descriptor of its own, so the read starts at the first entry whatever was read before.
        let fd = FolderOpen.at(dirFD, ".")
        if fd < 0 {
            let code = errno
            if FolderOpen.mayPassOver(code) { return [] }
            throw FolderOpen.refusal("a folder could not be opened", code)
        }
        let before = count
        do {
            defer { Darwin.close(fd) }
            if let folders = try bulk(fd) { return folders }
        }
        // A file system without the bulk call, or a read that broke off: nothing may be left
        // out, so the folder is read again one entry at a time.
        count = before
        return try plain(dirFD)
    }

    private mutating func countOne() throws {
        count += 1
        guard count <= limit else {
            throw Refusal.ownSentence(
                "has more than \(limit.formatted(.number.locale(Locale(identifier: "en_US")))) "
                    + "files and folders. Choose the folder of one project inside it.")
        }
    }

    /// Nil when the call failed: the caller reads the folder the plain way.
    private mutating func bulk(_ fd: Int32) throws -> [String]? {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr =
            attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_ERROR) | attrgroup_t(ATTR_CMN_OBJTYPE)
        var folders: [String] = []
        while true {
            if FolderScanStop.isRequested { throw Refusal("was not checked to the end") }
            let found = buffer.withUnsafeMutableBytes {
                getattrlistbulk(fd, &list, $0.baseAddress!, $0.count, 0)
            }
            if found < 0 { return nil }
            if found == 0 { return folders }
            var offset = 0
            for _ in 0..<found {
                let entry = try buffer.withUnsafeBytes { raw -> (name: String, type: UInt32?)? in
                    let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                    guard length > 0, offset + length <= raw.count else {
                        throw Refusal("can't be scanned (a broken folder record)")
                    }
                    defer { offset += length }
                    var field = offset + MemoryLayout<UInt32>.size
                    let returned = raw.loadUnaligned(
                        fromByteOffset: field, as: attribute_set_t.self)
                    field += MemoryLayout<attribute_set_t>.size
                    var failed = false
                    if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                        failed = raw.loadUnaligned(fromByteOffset: field, as: UInt32.self) != 0
                        field += MemoryLayout<UInt32>.size
                    }
                    // An entry without a name can't be judged, so the plain read takes over.
                    guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { return nil }
                    let reference = raw.loadUnaligned(
                        fromByteOffset: field, as: attrreference_t.self)
                    let start = field + Int(reference.attr_dataoffset)
                    let end = start + Int(reference.attr_length)
                    guard start >= 0, end <= raw.count, start < end else { return nil }
                    let name = String(
                        decoding: raw[start..<end].prefix { $0 != 0 }, as: UTF8.self)
                    field += MemoryLayout<attrreference_t>.size
                    var type: UInt32?
                    if !failed, returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                        type = raw.loadUnaligned(fromByteOffset: field, as: UInt32.self)
                    }
                    return (name, type)
                }
                guard let entry else { return nil }
                try countOne()
                if let type = entry.type {
                    if type == VDIR.rawValue { folders.append(entry.name) }
                } else if try Self.isFolder(fd, entry.name) {
                    folders.append(entry.name)
                }
            }
        }
    }

    private mutating func plain(_ dirFD: Int32) throws -> [String] {
        let copy = FolderOpen.at(dirFD, ".")
        guard copy >= 0 else {
            let code = errno
            if FolderOpen.mayPassOver(code) { return [] }
            throw FolderOpen.refusal("a folder could not be opened", code)
        }
        guard let stream = fdopendir(copy) else {
            let code = errno
            Darwin.close(copy)
            throw FolderOpen.refusal("a folder could not be read", code)
        }
        defer { closedir(stream) }
        var folders: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                // The end of the folder leaves `errno` alone.
                let code = errno
                if code == 0 || FolderOpen.mayPassOver(code) { return folders }
                throw FolderOpen.refusal("a folder could not be read", code)
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            try countOne()
            if FolderScanStop.isRequested { throw Refusal("was not checked to the end") }
            if try Self.isFolder(copy, name) { folders.append(name) }
        }
    }

    private static func isFolder(_ dirFD: Int32, _ name: String) throws -> Bool {
        var st = stat()
        guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if FolderOpen.mayPassOver(code) { return false }
            throw FolderOpen.refusal(name, code)
        }
        return st.st_mode & S_IFMT == S_IFDIR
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
    /// on descriptors. `nil` when `path` can't be opened or walked (the path is followed, as a
    /// forbidden folder given as a link means its target).
    static func chain(ofPath path: String) -> [FileIdentity]? {
        (try? strictChain(ofPath: path)) ?? nil
    }

    /// As `chain(ofPath:)`; `nil` only when there is no folder to judge or the service may not
    /// read it. Any other failure refuses, so a folder is never left out of the rules.
    static func strictChain(ofPath path: String) throws -> [FileIdentity]? {
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            // Not a folder, or a link that leads nowhere: there is no folder to judge.
            if FolderOpen.mayPassOver(code) || code == ENOTDIR || code == ELOOP { return nil }
            throw FolderOpen.refusal(path, code)
        }
        return try walk(fd, path)
    }

    /// As `chain(ofPath:)`, for an open folder. Closes `fd`. Empty when the walk broke off.
    static func chain(ofDescriptor fd: Int32) -> [FileIdentity] {
        (try? walk(fd, "a folder")) ?? []
    }

    /// Closes `start`.
    private static func walk(_ start: Int32, _ what: String) throws -> [FileIdentity] {
        var current = start
        defer { if current >= 0 { Darwin.close(current) } }
        var result: [FileIdentity] = []
        for _ in 0..<4096 {
            var st = stat()
            guard fstat(current, &st) == 0 else { throw FolderOpen.refusal(what, errno) }
            let identity = FileIdentity(st)
            if result.last == identity { break }
            result.append(identity)
            let up = FolderOpen.at(current, "..")
            if up < 0 {
                let code = errno
                // As before: a parent the service may not read ends the chain there.
                if FolderOpen.mayPassOver(code) { break }
                throw FolderOpen.refusal(what, code)
            }
            Darwin.close(current)
            current = up
        }
        return result
    }
}

/// A rule broken, before the path is known.
struct Refusal: Error {
    let problem: String
    /// The problem says by itself what to do; no sentence is added to it.
    private var whole = false

    init(_ problem: String) { self.problem = problem }

    static func ownSentence(_ problem: String) -> Refusal {
        var refusal = Refusal(problem)
        refusal.whole = true
        return refusal
    }

    func error(path: String) -> AviaryError {
        AviaryError(
            .shareRefused,
            message: whole
                ? "\(path) \(problem)"
                : "\(path) \(problem), which a VM can't share. Use the project's own folder, "
                    + "such as ~/Projects/web-app.")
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

    init(_ forbidden: ForbiddenFolders) throws {
        home = try FileIdentity.strictChain(ofPath: forbidden.homeFolder)
        config = try FileIdentity.strictChain(ofPath: forbidden.configRoot)
        data = try FileIdentity.strictChain(ofPath: forbidden.dataFolder)
        system = try forbidden.systemFolders.compactMap { path in
            try FileIdentity.strictChain(ofPath: path).flatMap { $0.first }.map { (path, $0) }
        }
        slash = try FileIdentity.strictChain(ofPath: "/")?.first
        volumes = try FileIdentity.strictChain(ofPath: "/Volumes")?.first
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
        let up = FolderOpen.at(fd, "..")
        if up < 0, !FolderOpen.mayPassOver(errno) { throw FolderOpen.refusal("its parent", errno) }
        if up >= 0 {
            defer { Darwin.close(up) }
            var parent = stat()
            if fstat(up, &parent) == 0, parent.st_dev != root.device {
                throw Refusal("is the root of a volume")
            }
        }
    }
}
