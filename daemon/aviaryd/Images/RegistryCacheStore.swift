import AviaryKit
import Foundation

// The Mac's container image cache as aviaryd sees it (stage K, task K3): the folder av-registry
// keeps under `<data root>/registry-cache/`. The layout is the helper's
// (gateway/internal/regcache/cache.go):
//
//   blobs/sha256/<hex>              blob bytes            (+ <hex>.repos)
//   manifests/sha256/<hex>          manifest bytes        (+ <hex>.type, <hex>.repos)
//   tags/<repo>/_tags/<tag>         "sha256:<hex>" of the tag's manifest
//   tmp/                            partial downloads of the helper; never touched here
//
// A content file's mtime is its last-used time: the helper touches it on every hit. The folder
// is written by a sandboxed helper that fetches from the internet, so every name and digest read
// here is checked before it becomes a path, nothing but regular files is read, and no symbolic
// link is followed.

/// One tag of the cache.
public struct RegistryCacheEntry: Sendable, Equatable {
    /// The repository, such as `library/python`.
    public var repository: String
    public var tag: String
    /// `sha256:<hex>` of the tag's manifest.
    public var digest: String
    /// The bytes of the manifest and of everything it names that is in the cache (for an index,
    /// its child manifests and their blobs). Content shared with another tag counts in both.
    public var sizeBytes: Int64
    /// The latest mtime of the tag file and its manifest.
    public var lastUsed: Date

    public init(
        repository: String, tag: String, digest: String, sizeBytes: Int64, lastUsed: Date
    ) {
        self.repository = repository
        self.tag = tag
        self.digest = digest
        self.sizeBytes = sizeBytes
        self.lastUsed = lastUsed
    }
}

/// The cache folder of av-registry: list, size, remove one tag, clear, enforce the size limit.
public struct RegistryCacheStore: Sendable {
    /// The cache folder, `DataFolder.registryCache`.
    public let root: URL

    /// The longest manifest read, as the helper's limit (4 MiB).
    static let maxManifestBytes = 4 << 20
    /// The longest tag file read.
    static let maxTagFileBytes = 128
    /// The longest repository name, as the helper's `MaxNameLength`.
    static let maxNameLength = 255

    public init(root: URL) {
        self.root = root
    }

    /// The limit in bytes of `images.containerCacheLimitGiB`; nil or below 1 counts as the
    /// default.
    public static func limitBytes(gib: Int?) -> Int64 {
        let value = gib ?? GlobalSettingKey.defaultContainerCacheLimitGiB
        let checked = value >= 1 ? value : GlobalSettingKey.defaultContainerCacheLimitGiB
        // 1 GiB times at most Int64.max >> 30 GiB.
        return Int64(min(checked, Int(Int64.max >> 30))) << 30
    }

    // MARK: Paths

    private var blobsFolder: URL { root.appendingPathComponent("blobs/sha256", isDirectory: true) }
    private var manifestsFolder: URL {
        root.appendingPathComponent("manifests/sha256", isDirectory: true)
    }
    private var tagsFolder: URL { root.appendingPathComponent("tags", isDirectory: true) }

    private func blobPath(_ hex: String) -> URL { blobsFolder.appendingPathComponent(hex) }
    private func manifestPath(_ hex: String) -> URL { manifestsFolder.appendingPathComponent(hex) }

    // MARK: Listing

    /// Every tag of the cache, oldest last use first. A tag whose file does not hold a valid
    /// digest, or whose manifest is not in the cache, is left out.
    public func entries() -> [RegistryCacheEntry] {
        var out: [RegistryCacheEntry] = []
        for (repository, tag, file) in tagFiles() {
            guard let hex = tagDigestHex(file), let manifest = regularFile(manifestPath(hex))
            else { continue }
            var sizes: Int64 = 0
            var seen = Set<String>()
            for content in closure(ofManifest: hex) where seen.insert(content.path).inserted {
                sizes += regularFile(content)?.size ?? 0
            }
            let tagUsed = regularFile(file)?.modified ?? .distantPast
            out.append(
                RegistryCacheEntry(
                    repository: repository, tag: tag, digest: "sha256:" + hex, sizeBytes: sizes,
                    lastUsed: max(tagUsed, manifest.modified)))
        }
        return out.sorted {
            ($0.lastUsed, $0.repository, $0.tag) < ($1.lastUsed, $1.repository, $1.tag)
        }
    }

    /// The bytes of every regular file under `blobs/`, `manifests/` and `tags/`. `tmp/` is the
    /// helper's work in progress and is not counted.
    public func totalBytes() -> Int64 {
        var total: Int64 = 0
        for folder in [blobsFolder, manifestsFolder, tagsFolder] {
            for file in regularFiles(under: folder) { total += file.size }
        }
        return total
    }

    // MARK: Removing

    /// Removes the tag `repository:tag`, then the manifests only it reached and the blobs no
    /// remaining manifest names. Throws `invalidArgument` for a name or tag outside the OCI
    /// grammar (`notFound`: no such image can be cached) and `notFound` when it is not cached.
    public func remove(repository: String, tag: String) throws(AviaryError) {
        guard Self.isRepository(repository) else {
            throw AviaryError(.notFound, message: "\(repository) is not a repository name.")
        }
        guard Self.isTag(tag) else {
            throw AviaryError(.notFound, message: "\(tag) is not an image tag.")
        }
        let file = tagsFolder.appendingPathComponent(repository, isDirectory: true)
            .appendingPathComponent("_tags", isDirectory: true).appendingPathComponent(tag)
        guard regularFile(file) != nil, !hasLinkBelowRoot(file) else {
            throw AviaryError(
                .notFound, message: "The image \(repository):\(tag) is not in the cache.")
        }
        let removedHex = tagDigestHex(file)
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            throw AviaryError(
                .internal,
                message: "The image \(repository):\(tag) could not be removed: "
                    + "\(error.localizedDescription)")
        }
        removeEmptyFolders(from: file.deletingLastPathComponent())
        if let removedHex { collect(droppedManifest: removedHex) }
    }

    /// Removes every blob, manifest and tag. The folders stay, so a running helper goes on
    /// writing; its partial downloads in `tmp/` are left alone.
    public func clear() {
        for folder in [blobsFolder, manifestsFolder] {
            for name in children(of: folder) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        for name in children(of: tagsFolder) {
            try? FileManager.default.removeItem(at: tagsFolder.appendingPathComponent(name))
        }
    }

    /// Removes the oldest last-used blobs and manifests until the cache holds at most `limit`
    /// bytes, then the tags whose manifest went. Returns the bytes removed.
    @discardableResult
    public func enforce(limit: Int64) -> Int64 {
        var total = totalBytes()
        guard total > limit else { return 0 }
        var content: [(url: URL, size: Int64, modified: Date, isManifest: Bool)] = []
        for (folder, isManifest) in [(blobsFolder, false), (manifestsFolder, true)] {
            for name in children(of: folder) where Self.isHex(name) {
                let url = folder.appendingPathComponent(name)
                guard let file = regularFile(url) else { continue }
                // The side files go with their content, so they count with it.
                var size = file.size
                for side in Self.sideFiles(isManifest: isManifest) {
                    size += regularFile(url.appendingPathExtension(side))?.size ?? 0
                }
                content.append((url, size, file.modified, isManifest))
            }
        }
        content.sort { ($0.modified, $0.url.path) < ($1.modified, $1.url.path) }
        var removed: Int64 = 0
        for item in content where total > limit {
            removeContent(item.url, isManifest: item.isManifest)
            total -= item.size
            removed += item.size
        }
        removeDanglingTags()
        return removed
    }

    // MARK: Collection

    /// After the tag that named `hex` went: its manifest and child manifests that no remaining
    /// tag reaches, then every blob no remaining manifest names.
    private func collect(droppedManifest hex: String) {
        var reached = Set<String>()
        for (_, _, file) in tagFiles() {
            guard let tagHex = tagDigestHex(file) else { continue }
            reached.formUnion(manifestClosure(tagHex))
        }
        for gone in manifestClosure(hex) where !reached.contains(gone) {
            removeContent(manifestPath(gone), isManifest: true)
        }
        var named = Set<String>()
        for name in children(of: manifestsFolder) where Self.isHex(name) {
            named.formUnion(references(ofManifest: name).blobs)
        }
        for name in children(of: blobsFolder) where Self.isHex(name) && !named.contains(name) {
            removeContent(blobPath(name), isManifest: false)
        }
    }

    /// The tags whose manifest is not in the cache any more.
    private func removeDanglingTags() {
        for (_, _, file) in tagFiles() {
            guard let hex = tagDigestHex(file), regularFile(manifestPath(hex)) != nil else {
                try? FileManager.default.removeItem(at: file)
                removeEmptyFolders(from: file.deletingLastPathComponent())
                continue
            }
        }
    }

    private func removeContent(_ url: URL, isManifest: Bool) {
        try? FileManager.default.removeItem(at: url)
        for side in Self.sideFiles(isManifest: isManifest) {
            try? FileManager.default.removeItem(at: url.appendingPathExtension(side))
        }
    }

    private static func sideFiles(isManifest: Bool) -> [String] {
        isManifest ? ["type", "repos"] : ["repos"]
    }

    /// Removes empty folders from `folder` up to, not including, `tags/`.
    private func removeEmptyFolders(from folder: URL) {
        let stop = tagsFolder.standardizedFileURL.path
        var current = folder.standardizedFileURL
        while current.path.hasPrefix(stop + "/") {
            guard
                (try? FileManager.default.contentsOfDirectory(atPath: current.path))?.isEmpty
                    == true
            else { return }
            try? FileManager.default.removeItem(at: current)
            current = current.deletingLastPathComponent()
        }
    }

    // MARK: Manifests

    /// The manifest `hex`, its child manifests (for an index) and every blob they name, as
    /// paths, the ones present only.
    private func closure(ofManifest hex: String) -> [URL] {
        var urls: [URL] = []
        for manifest in manifestClosure(hex) {
            let path = manifestPath(manifest)
            guard regularFile(path) != nil else { continue }
            urls.append(path)
            for side in Self.sideFiles(isManifest: true) {
                urls.append(path.appendingPathExtension(side))
            }
            for blob in references(ofManifest: manifest).blobs {
                urls.append(blobPath(blob))
                urls.append(blobPath(blob).appendingPathExtension("repos"))
            }
        }
        return urls
    }

    /// `hex` and the child manifests it reaches through indexes that are in the cache.
    private func manifestClosure(_ hex: String) -> Set<String> {
        var seen: Set<String> = []
        var queue = [hex]
        // An index names at most a few hundred children; the bound stops a loop of digests.
        while let next = queue.popLast(), seen.count < 4096 {
            guard seen.insert(next).inserted else { continue }
            queue.append(contentsOf: references(ofManifest: next).manifests)
        }
        return seen
    }

    /// The blob and manifest digests (hex) a cached manifest names. Empty when it is missing or
    /// cannot be read.
    func references(ofManifest hex: String) -> (blobs: Set<String>, manifests: [String]) {
        guard let data = readRegular(manifestPath(hex), limit: Self.maxManifestBytes),
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return ([], []) }
        var blobs = Set<String>()
        if let config = object["config"] as? [String: Any], let hex = Self.hex(config["digest"]) {
            blobs.insert(hex)
        }
        for layer in object["layers"] as? [[String: Any]] ?? [] {
            if let hex = Self.hex(layer["digest"]) { blobs.insert(hex) }
        }
        let manifests = (object["manifests"] as? [[String: Any]] ?? []).compactMap {
            Self.hex($0["digest"])
        }
        return (blobs, manifests)
    }

    private static func hex(_ value: Any?) -> String? {
        guard let text = value as? String, text.hasPrefix("sha256:") else { return nil }
        let hex = String(text.dropFirst("sha256:".count))
        return isHex(hex) ? hex : nil
    }

    // MARK: Tags

    /// Every tag file: `tags/<repo>/_tags/<tag>` with a valid repository and tag.
    private func tagFiles() -> [(repository: String, tag: String, file: URL)] {
        var out: [(String, String, URL)] = []
        var stack: [(URL, [String])] = [(tagsFolder, [])]
        while let item = stack.popLast() {
            let (folder, parts) = item
            for name in children(of: folder) {
                let url = folder.appendingPathComponent(name, isDirectory: true)
                guard isFolder(url) else { continue }
                if name == "_tags" {
                    let repository = parts.joined(separator: "/")
                    guard Self.isRepository(repository) else { continue }
                    for tag in children(of: url) where Self.isTag(tag) {
                        let file = url.appendingPathComponent(tag)
                        if regularFile(file) != nil { out.append((repository, tag, file)) }
                    }
                } else if parts.count < 64 {
                    stack.append((url, parts + [name]))
                }
            }
        }
        return out
    }

    /// The hex digest a tag file names, or nil.
    private func tagDigestHex(_ file: URL) -> String? {
        guard let data = readRegular(file, limit: Self.maxTagFileBytes) else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(
            in: .whitespacesAndNewlines)
        return Self.hex(text)
    }

    // MARK: Names

    static func isHex(_ text: String) -> Bool {
        text.utf8.count == 64
            && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    /// The OCI name grammar: components of `[a-z0-9]+` joined by `.`, `_`, `__` or `-`s,
    /// separated by `/`, at most 255 characters.
    static func isRepository(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= maxNameLength else { return false }
        return name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            isComponent(Array($0.utf8))
        }
    }

    private static func isComponent(_ bytes: [UInt8]) -> Bool {
        func alnum(_ b: UInt8) -> Bool { (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) }
        guard let first = bytes.first, let last = bytes.last, alnum(first), alnum(last) else {
            return false
        }
        var index = 0
        while index < bytes.count {
            if alnum(bytes[index]) {
                index += 1
                continue
            }
            // A separator: ".", "_", "__" or one or more "-", then an alphanumeric.
            let start = index
            if bytes[index] == UInt8(ascii: "-") {
                while index < bytes.count && bytes[index] == UInt8(ascii: "-") { index += 1 }
            } else if bytes[index] == UInt8(ascii: "_") {
                index += 1
                if index < bytes.count && bytes[index] == UInt8(ascii: "_") { index += 1 }
            } else if bytes[index] == UInt8(ascii: ".") {
                index += 1
            } else {
                return false
            }
            guard index > start, index < bytes.count, alnum(bytes[index]) else { return false }
        }
        return true
    }

    /// `[A-Za-z0-9_][A-Za-z0-9._-]{0,127}`.
    static func isTag(_ tag: String) -> Bool {
        let bytes = Array(tag.utf8)
        func word(_ b: UInt8) -> Bool {
            (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39)
                || b == UInt8(ascii: "_")
        }
        guard let first = bytes.first, word(first), bytes.count <= 128 else { return false }
        return bytes.dropFirst().allSatisfy {
            word($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-")
        }
    }

    // MARK: Files

    private struct FileFacts {
        var size: Int64
        var modified: Date
    }

    /// Size and mtime of a regular file; nil for anything else, a symbolic link included.
    private func regularFile(_ url: URL) -> FileFacts? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let modified = Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
        return FileFacts(size: Int64(info.st_size), modified: modified)
    }

    private func isFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// True when a part of `url` below the root is a symbolic link.
    private func hasLinkBelowRoot(_ url: URL) -> Bool {
        let rootPath = root.standardizedFileURL.path
        var current = url.standardizedFileURL.deletingLastPathComponent()
        while current.path.hasPrefix(rootPath + "/") {
            var info = stat()
            if lstat(current.path, &info) != 0 || (info.st_mode & S_IFMT) == S_IFLNK { return true }
            current = current.deletingLastPathComponent()
        }
        return false
    }

    private func children(of folder: URL) -> [String] {
        guard isFolder(folder) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func regularFiles(under folder: URL) -> [FileFacts] {
        var out: [FileFacts] = []
        var stack = [folder]
        while let next = stack.popLast() {
            for name in children(of: next) {
                let url = next.appendingPathComponent(name)
                if let file = regularFile(url) {
                    out.append(file)
                } else if isFolder(url) {
                    stack.append(url)
                }
            }
        }
        return out
    }

    /// The bytes of a regular file of at most `limit` bytes, opened without following a link.
    private func readRegular(_ url: URL, limit: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= limit
        else { return nil }
        var data = Data(count: Int(info.st_size))
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, Int(info.st_size)) }
        guard count == Int(info.st_size) else { return nil }
        return data
    }
}
