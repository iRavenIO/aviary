import Foundation

/// Desktop SSH plan, D7: makes `Host aviary` known to Claude Desktop without the person editing
/// files, and only when he asks (`aviary desktop enable`).
///
/// Two files change, both under `home` (injected, so a test never touches the real one):
/// `~/.aviary/ssh/config` (ours, 0600, in a 0700 folder) holds the `Host aviary` block, and
/// `~/.ssh/config` gets three marked lines at its top that include it. Nothing else in
/// `~/.ssh/config` is read for meaning or changed, byte for byte.
public struct DesktopSSHSetup: Sendable {
    public enum State: Equatable, Sendable {
        case enabled, notEnabled, damaged
    }

    public enum Failure: Error, CustomStringConvertible, Sendable {
        case refused(String)
        case io(String)

        public var description: String {
            switch self {
            case .refused(let text), .io(let text): return text
            }
        }
    }

    public static let beginMarker = "# BEGIN Aviary (added by aviary desktop enable)"
    public static let includeLine = "Include ~/.aviary/ssh/config"
    public static let endMarker = "# END Aviary"

    public let home: String

    public init(home: String) { self.home = home }

    public var ourConfig: String { home + "/.aviary/ssh/config" }
    public var sshConfig: String { home + "/.ssh/config" }

    // MARK: - Public

    /// Writes `block` as `~/.aviary/ssh/config` and puts the marked include at the top of
    /// `~/.ssh/config`. Twice is the same as once.
    public func enable(block: String) throws {
        // Check the file we do not own first, so a refusal leaves everything as it was.
        let target = try resolveSSHConfig()
        let existing = try readTarget(target)
        let lines = Self.split(existing ?? Data())
        let found = try Self.locate(lines, path: sshConfig)

        try makeFolder(home + "/.aviary")
        try makeFolder(home + "/.aviary/ssh")
        try writeAtomically(Data((block + "\n").utf8), to: ourConfig, mode: 0o600)

        if found != nil { return }
        try makeFolder((target.path as NSString).deletingLastPathComponent)
        var data = Data()
        for line in [Self.beginMarker, Self.includeLine, Self.endMarker] {
            data.append(Data((line + "\n").utf8))
        }
        data.append(existing ?? Data())
        try writeAtomically(data, to: target.path, mode: target.mode ?? 0o600)
    }

    /// Removes the marked block, and only it, and `~/.aviary/ssh/config`.
    public func disable() throws {
        let target = try resolveSSHConfig()
        if let existing = try readTarget(target) {
            let lines = Self.split(existing)
            if let range = try Self.locate(lines, path: sshConfig) {
                var rest = lines
                rest.removeSubrange(range)
                let data = rest.reduce(into: Data()) { $0.append($1) }
                if data.isEmpty {
                    try? FileManager.default.removeItem(atPath: target.path)
                } else {
                    try writeAtomically(data, to: target.path, mode: target.mode ?? 0o600)
                }
            }
        }
        try? FileManager.default.removeItem(atPath: ourConfig)
        // The folder goes only when it is empty; anything else in it is not ours.
        rmdir(home + "/.aviary/ssh")
    }

    /// Enabled: block and file. Not enabled: neither. Damaged: one without the other, a marker
    /// that is not a whole block, or a ProxyCommand program that is missing or not executable.
    public func status() throws -> State {
        let target = try resolveSSHConfig()
        var marked = false
        if let existing = try readTarget(target) {
            do {
                marked = try Self.locate(Self.split(existing), path: sshConfig) != nil
            } catch {
                return .damaged
            }
        }
        var isFile = ObjCBool(false)
        let hasFile =
            FileManager.default.fileExists(atPath: ourConfig, isDirectory: &isFile)
            && !isFile.boolValue
        switch (marked, hasFile) {
        case (true, true):
            // The app may have moved: a ProxyCommand program that is gone or not executable
            // needs Repair, which writes the block again with the current path.
            if let text = try? String(contentsOfFile: ourConfig, encoding: .utf8),
                let program = SSHHostBlock.proxyProgram(inConfig: text),
                !FileManager.default.isExecutableFile(atPath: program)
            {
                return .damaged
            }
            return .enabled
        case (false, false): return .notEnabled
        default: return .damaged
        }
    }

    // MARK: - The block in ~/.ssh/config

    /// The lines of `data`, each with its line break; the last may have none.
    static func split(_ data: Data) -> [Data] {
        var out: [Data] = []
        var start = data.startIndex
        for index in data.indices where data[index] == 0x0A {
            out.append(Data(data[start...index]))
            start = index + 1
        }
        if start < data.endIndex { out.append(Data(data[start...])) }
        return out
    }

    private static func stripped(_ line: Data) -> String {
        var text = String(decoding: line, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        return text
    }

    /// The range of our three lines, nil when there is no marker at all. A marker that is not
    /// exactly one block of the three lines is damage, and is refused, never guessed at.
    static func locate(_ lines: [Data], path: String) throws -> Range<Int>? {
        let text = lines.map(stripped)
        let begins = text.indices.filter { text[$0] == beginMarker }
        let ends = text.indices.filter { text[$0] == endMarker }
        if begins.isEmpty && ends.isEmpty { return nil }
        guard begins.count == 1, ends.count == 1, ends[0] == begins[0] + 2,
            text[begins[0] + 1] == includeLine
        else {
            throw Failure.refused(
                "\(path) has an Aviary marker that is not a whole block. Fix or remove the "
                    + "lines from \"\(beginMarker)\" to \"\(endMarker)\" by hand.")
        }
        return begins[0]..<(ends[0] + 1)
    }

    // MARK: - Files

    /// Where `~/.ssh/config` really is, and its mode when it exists.
    struct Target {
        var path: String
        var mode: mode_t?
    }

    /// `~/.ssh/config`, or the file a symlink there points to. A symlink is followed only when
    /// its target is a regular file owned by this user; any other target is refused. A missing
    /// file is fine (it is made), a dangling symlink is not.
    private func resolveSSHConfig() throws -> Target {
        var info = stat()
        if lstat(sshConfig, &info) != 0 {
            guard errno == ENOENT || errno == ENOTDIR else {
                throw Failure.io("Could not look at \(sshConfig).")
            }
            return Target(path: sshConfig, mode: nil)
        }
        var path = sshConfig
        if (info.st_mode & S_IFMT) == S_IFLNK {
            let real = URL(fileURLWithPath: sshConfig).resolvingSymlinksInPath().path
            var target = stat()
            guard stat(real, &target) == 0, (target.st_mode & S_IFMT) == S_IFREG,
                target.st_uid == getuid()
            else {
                throw Failure.refused(
                    "\(sshConfig) is a symbolic link that does not lead to a regular file of "
                        + "yours. Aviary does not follow it. Nothing was changed.")
            }
            path = real
            info = target
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
            throw Failure.refused(
                "\(sshConfig) is not a regular file of yours. Nothing was changed.")
        }
        return Target(path: path, mode: info.st_mode & 0o7777)
    }

    private func readTarget(_ target: Target) throws -> Data? {
        guard target.mode != nil else { return nil }
        guard let data = FileManager.default.contents(atPath: target.path) else {
            throw Failure.io("Could not read \(target.path).")
        }
        return data
    }

    /// Makes `path` as a 0700 folder when it is missing; an existing folder is left as it is.
    private func makeFolder(_ path: String) throws {
        let fm = FileManager.default
        var isFolder = ObjCBool(false)
        if fm.fileExists(atPath: path, isDirectory: &isFolder) {
            guard isFolder.boolValue else { throw Failure.io("\(path) is not a folder.") }
            return
        }
        do {
            try fm.createDirectory(
                atPath: path, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure.io("Could not create \(path).")
        }
    }

    /// A new file beside `path` with `mode` from its first byte, then a rename over `path`.
    private func writeAtomically(_ data: Data, to path: String, mode: mode_t) throws {
        let temp = path + ".aviary-tmp-\(UUID().uuidString)"
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.io("Could not write \(path).") }
        var ok = fchmod(fd, mode) == 0
        if ok {
            ok = data.withUnsafeBytes { buffer -> Bool in
                var offset = 0
                while offset < buffer.count {
                    let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if written <= 0 { return false }
                    offset += written
                }
                return true
            }
        }
        ok = (fsync(fd) == 0) && ok
        close(fd)
        guard ok, rename(temp, path) == 0 else {
            unlink(temp)
            throw Failure.io("Could not replace \(path).")
        }
    }
}
