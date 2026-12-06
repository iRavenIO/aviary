import AviaryKit
import CryptoKit
import Darwin
import Foundation

// The notebook of a memory link (design C72): plain Markdown files that Aviary keeps on the Mac
// in `<data>/memory/<link-id>/`, folders mode 0700, files mode 0600, outside any agent's sealed
// state. Only an approved proposal writes a notebook file; a run gets a read-only copy. Every
// open goes by descriptor with `O_NOFOLLOW`, so a link placed in the notebook folder is never
// followed, and a file name is always one plain name, never a path.

/// Text an agent wrote, made safe to keep, show and log.
public enum MemoryText {
    /// `text` without escape sequences, other control characters and bidirectional overrides.
    /// A line break and a tab stay. The same rules as the CLI's `SafeText`, kept here because
    /// the notebook, the replies and the VM copy all hold text that came from an agent.
    public static func clean(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            switch scalar.value {
            case 0x1B:
                index = skipSequence(scalars, from: index)
            case 0x0A, 0x09:
                out.append(scalar)
            case 0x00...0x1F, 0x7F, 0x80...0x9F, 0x202A...0x202E, 0x2066...0x2069:
                break
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    private static func skipSequence(_ scalars: [Unicode.Scalar], from start: Int) -> Int {
        guard start < scalars.count else { return start }
        var index = start
        switch scalars[index].value {
        case 0x5B:
            index += 1
            while index < scalars.count {
                let value = scalars[index].value
                if value >= 0x20 && value <= 0x3F {
                    index += 1
                } else {
                    if value >= 0x40 && value <= 0x7E { index += 1 }
                    break
                }
            }
            return index
        case 0x5D, 0x50, 0x58, 0x5E, 0x5F:
            index += 1
            while index < scalars.count {
                let value = scalars[index].value
                if value == 0x07 { return index + 1 }
                if value == 0x1B {
                    return index + 1 < scalars.count && scalars[index + 1].value == 0x5C
                        ? index + 2 : index
                }
                index += 1
            }
            return index
        default:
            return scalars[index].value >= 0x20 && scalars[index].value <= 0x7E ? index + 1 : index
        }
    }

    /// The first `maxBytes` UTF-8 bytes of `text`, cut on a character boundary.
    public static func prefix(_ text: String, maxBytes: Int) -> (text: String, cut: Bool) {
        guard text.utf8.count > maxBytes else { return (text, false) }
        var used = 0
        var out = ""
        for character in text {
            let size = character.utf8.count
            if used + size > maxBytes { break }
            out.append(character)
            used += size
        }
        return (out, true)
    }

    /// True when `text` holds a string that looks like a credential. Spec is silent: the
    /// prefixes of common keys and tokens, a private key block, and a run of 32 or more letters,
    /// digits, `_` or `-` that mixes letters and digits.
    public static func looksLikeToken(_ text: String) -> Bool {
        let prefixes = [
            "sk-", "sk_live_", "ghp_", "gho_", "ghs_", "github_pat_", "glpat-", "xoxb-", "xoxp-",
            "AKIA", "AIza", "-----BEGIN",
        ]
        for word in text.split(whereSeparator: {
            $0.isWhitespace || "\"'`=:,;()[]{}<>".contains($0)
        }) {
            if prefixes.contains(where: { word.hasPrefix($0) && word.count >= $0.count + 8 }) {
                return true
            }
            if word.contains("-----BEGIN") { return true }
            let run = word.unicodeScalars
            if run.count >= 32,
                run.allSatisfy({
                    $0.isASCII
                        && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "_"
                            || $0 == "-")
                }),
                run.contains(where: { ("0"..."9").contains($0) }),
                run.contains(where: { $0.properties.isAlphabetic })
            {
                return true
            }
        }
        return text.contains("-----BEGIN")
    }

    /// The sha256 of `text` as UTF-8, in lowercase hex.
    public static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// One file of a notebook.
public struct MemoryNotebookFile: Sendable, Equatable {
    public let name: String
    public let sizeBytes: Int64
}

/// The notebooks below `<data>/memory`.
public struct MemoryNotebookStore: Sendable {
    /// The data folder, `storage.root`. Tests pass a temporary folder.
    public let storageRoot: String
    /// The largest notebook file read or written. Spec is silent: the bound of one proposal.
    public static let maxFileBytes = MemoryLimits.maxTextBytes
    /// The most files of one notebook.
    public static let maxFiles = MemoryLimits.maxFilesPerRow

    public init(storageRoot: String) {
        self.storageRoot = storageRoot
    }

    /// The files of a notebook, by name. Anything that is not a regular file with a plain
    /// Markdown name is left out. Empty when the notebook has no folder yet.
    public func files(link: MemoryLinkID) throws -> [MemoryNotebookFile] {
        guard let dir = try openFolder(link, create: false) else { return [] }
        defer { Darwin.close(dir) }
        var out: [MemoryNotebookFile] = []
        for name in Self.names(dir) where MemoryLimits.isNotebookFileName(name) {
            var info = stat()
            guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                info.st_mode & S_IFMT == S_IFREG
            else { continue }
            out.append(MemoryNotebookFile(name: name, sizeBytes: Int64(info.st_size)))
            if out.count >= Self.maxFiles { break }
        }
        return out.sorted { $0.name < $1.name }
    }

    /// The text of one file, or nil when it does not exist. Throws for a link, a file that is
    /// not regular, or a file over `maxFileBytes`: a notebook file is written only by an
    /// approval, so a larger one was not made by Aviary.
    public func read(link: MemoryLinkID, name: String) throws -> String? {
        try Self.checkName(name)
        guard let dir = try openFolder(link, create: false) else { return nil }
        defer { Darwin.close(dir) }
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw AviaryError(.invalidState, message: "A notebook file cannot be opened safely.")
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_size <= Self.maxFileBytes
        else {
            throw AviaryError(
                .invalidState, message: "A notebook file is not a regular file of at most 64 KiB.")
        }
        let size = Int(info.st_size)
        var bytes = [UInt8](repeating: 0, count: size)
        var done = 0
        while done < size {
            let got = bytes.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress! + done, size - done, off_t(done))
            }
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { break }
            done += got
        }
        return String(decoding: bytes.prefix(done), as: UTF8.self)
    }

    /// The hash of one file as `MemoryText.hash` gives it; empty when it does not exist.
    public func hash(link: MemoryLinkID, name: String) throws -> String {
        try read(link: link, name: name).map(MemoryText.hash) ?? ""
    }

    /// Writes one file, mode 0600, through a temporary name and a rename. The text is cleaned
    /// and must fit `maxFileBytes`.
    public func write(link: MemoryLinkID, name: String, text: String) throws {
        try Self.checkName(name)
        let clean = MemoryText.clean(text)
        guard clean.utf8.count <= Self.maxFileBytes else {
            throw AviaryError(.capacity, message: "A notebook file is larger than 64 KiB.")
        }
        guard let dir = try openFolder(link, create: true) else {
            throw AviaryError(.internal, message: "The notebook folder could not be made.")
        }
        defer { Darwin.close(dir) }
        let temporary = ".tmp-" + UUID().uuidString
        let fd = openat(
            dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AviaryError(.internal, message: "A notebook file could not be written.")
        }
        let bytes = Array(clean.utf8)
        var done = 0
        var failed = false
        while done < bytes.count {
            let wrote = bytes.withUnsafeBytes {
                Darwin.write(fd, $0.baseAddress! + done, bytes.count - done)
            }
            if wrote < 0, errno == EINTR { continue }
            guard wrote > 0 else {
                failed = true
                break
            }
            done += wrote
        }
        if fsync(fd) != 0 { failed = true }
        Darwin.close(fd)
        guard !failed, renameat(dir, temporary, dir, name) == 0 else {
            unlinkat(dir, temporary, 0)
            throw AviaryError(.internal, message: "A notebook file could not be written.")
        }
    }

    /// Removes one file; nothing when it does not exist.
    public func remove(link: MemoryLinkID, name: String) throws {
        try Self.checkName(name)
        guard let dir = try openFolder(link, create: false) else { return }
        defer { Darwin.close(dir) }
        if unlinkat(dir, name, 0) != 0, errno != ENOENT {
            throw AviaryError(.internal, message: "A notebook file could not be removed.")
        }
    }

    /// The notebook as one Markdown text for a run, at most `maxBytes`: each file under a
    /// heading with its name. A larger notebook is cut with a note (design C72). Nil when the
    /// notebook has no file.
    public func copyText(link: MemoryLinkID, maxBytes: Int = MemoryLimits.maxNotebookCopyBytes)
        throws -> (text: String, cut: Bool)?
    {
        let files = try files(link: link)
        guard !files.isEmpty else { return nil }
        let note =
            "\n\n(The notebook is longer than \(maxBytes / 1024) KiB; the rest is left out.)\n"
        var text = ""
        for file in files {
            guard let body = try read(link: link, name: file.name) else { continue }
            text += "## \(file.name)\n\n" + MemoryText.clean(body) + "\n\n"
        }
        let cut = MemoryText.prefix(text, maxBytes: maxBytes - note.utf8.count)
        return cut.cut ? (cut.text + note, true) : (text, false)
    }

    /// Removes a notebook folder and its files, for a deleted link. Never follows a link.
    public func removeNotebook(link: MemoryLinkID) throws {
        guard let dir = try openFolder(link, create: false) else { return }
        for name in Self.names(dir) { unlinkat(dir, name, 0) }
        Darwin.close(dir)
        guard let parent = try openParent(create: false) else { return }
        defer { Darwin.close(parent) }
        unlinkat(parent, link.rawValue, AT_REMOVEDIR)
    }

    static func checkName(_ name: String) throws {
        guard MemoryLimits.isNotebookFileName(name) else {
            throw AviaryError(
                .invalidState, message: "A notebook file name must be one plain Markdown name.")
        }
    }

    private func openParent(create: Bool) throws -> Int32? {
        var fd = Darwin.open(storageRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            throw AviaryError(.internal, message: "The data folder cannot be opened.")
        }
        var next = openat(fd, "memory", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if next < 0, errno == ENOENT, create {
            _ = mkdirat(fd, "memory", 0o700)
            next = openat(fd, "memory", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        let code = errno
        Darwin.close(fd)
        if next < 0 {
            if code == ENOENT { return nil }
            throw AviaryError(
                .invalidState,
                message: "The memory folder is a link or not a folder, so it is not used.")
        }
        fd = next
        return fd
    }

    private func openFolder(_ link: MemoryLinkID, create: Bool) throws -> Int32? {
        guard let parent = try openParent(create: create) else { return nil }
        defer { Darwin.close(parent) }
        var fd = openat(parent, link.rawValue, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT {
            guard create else { return nil }
            _ = mkdirat(parent, link.rawValue, 0o700)
            fd = openat(parent, link.rawValue, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            throw AviaryError(
                .invalidState,
                message: "A notebook folder is a link or not a folder, so it is not used.")
        }
        return fd
    }

    private static func names(_ dir: Int32) -> [String] {
        let copy = dup(dir)
        guard copy >= 0, let stream = fdopendir(copy) else { return [] }
        defer { closedir(stream) }
        var out: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { out.append(name) }
        }
        return out
    }
}
