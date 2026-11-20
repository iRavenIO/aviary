import AviaryKit
import Foundation

/// The file side of the blob store (spec 13.11): bodies named by the SHA-256 of their
/// uncompressed content, stored LZ4-compressed under `blobs/<h0h1>/<h2h3>/<sha256>.lz4`.
///
/// No reference counting here: the `blob_refs` side is task 29.
public struct BlobStore: Sendable {
    public let folder: DataFolder
    /// The read side, which `BlobReader` alone owns.
    private let reader: BlobReader

    public init(folder: DataFolder) {
        self.folder = folder
        self.reader = BlobReader(folder: folder)
    }

    /// The path a blob with this hash lives at. Throws for anything but 64 lowercase hex.
    public func path(forHash hash: String) throws -> URL {
        try reader.path(forHash: hash)
    }

    public func contains(hash: String) throws -> Bool {
        try reader.contains(hash: hash)
    }

    /// Stores `data` and returns its SHA-256. Storing the same bytes again changes nothing.
    @discardableResult
    public func put(_ data: Data) throws -> String {
        let hash = ContentHash.sha256Hex(data)
        let target = try path(forHash: hash)
        if try contains(hash: hash) { return hash }

        let compressed: Data
        do {
            compressed = try (data as NSData).compressed(using: .lz4) as Data
        } catch {
            throw AviaryError(
                .internal, message: "A blob could not be compressed: \(error.localizedDescription)")
        }

        let directory = target.deletingLastPathComponent()
        try DataFolder.ensureDirectory(
            directory.deletingLastPathComponent(), mode: 0o700, label: "A blob folder")
        try DataFolder.ensureDirectory(directory, mode: 0o700, label: "A blob folder")

        // Temporary file in the same folder, so the rename stays on one volume.
        let temporary = directory.appendingPathComponent(".tmp-\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw AviaryError(
                .internal,
                message: "A blob could not be written: \(String(cString: strerror(errno)))")
        }
        var failure: String?
        compressed.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = String(cString: strerror(errno))
                    return
                }
                offset += written
            }
        }
        if failure == nil && fchmod(descriptor, 0o600) != 0 {
            failure = String(cString: strerror(errno))
        }
        if failure == nil && fsync(descriptor) != 0 { failure = String(cString: strerror(errno)) }
        close(descriptor)
        if failure == nil && rename(temporary.path, target.path) != 0 {
            failure = String(cString: strerror(errno))
        }
        if let failure {
            unlink(temporary.path)
            throw AviaryError(.internal, message: "A blob could not be written: \(failure)")
        }
        return hash
    }

    /// The uncompressed bytes of the blob. A missing blob is `notFound`; a blob that does not
    /// decompress or whose hash differs from its name is `internal`.
    public func get(hash: String) throws -> Data {
        try reader.get(hash: hash)
    }

    /// Removes the blob. Returns false when there was none. Empty shard folders stay.
    @discardableResult
    public func delete(hash: String) throws -> Bool {
        let target = try path(forHash: hash)
        if unlink(target.path) == 0 { return true }
        if errno == ENOENT { return false }
        throw AviaryError(
            .internal,
            message: "The blob \(hash) could not be deleted: \(String(cString: strerror(errno)))")
    }
}

/// The read side of the blob store: paths, presence and content, and nothing that writes.
/// The CLI reads build logs with it from a folder opened by `DataFolder.openReadOnly` (ruling
/// Q2), so a read never creates a folder or a file.
public struct BlobReader: Sendable {
    public let folder: DataFolder

    public init(folder: DataFolder) {
        self.folder = folder
    }

    /// The path a blob with this hash lives at. Throws for anything but 64 lowercase hex.
    public func path(forHash hash: String) throws -> URL {
        guard ContentHash.isSHA256Hex(hash) else {
            throw AviaryError(.invalidState, message: "\"\(hash)\" is not a blob hash.")
        }
        let characters = Array(hash)
        return folder.blobs
            .appendingPathComponent(String(characters[0...1]), isDirectory: true)
            .appendingPathComponent(String(characters[2...3]), isDirectory: true)
            .appendingPathComponent("\(hash).lz4", isDirectory: false)
    }

    public func contains(hash: String) throws -> Bool {
        var info = stat()
        return lstat(try path(forHash: hash).path, &info) == 0
    }

    /// The uncompressed bytes of the blob. A missing blob is `notFound`; a blob that does not
    /// decompress or whose hash differs from its name is `internal`.
    public func get(hash: String) throws -> Data {
        let source = try path(forHash: hash)
        let stored: Data
        do {
            stored = try Data(contentsOf: source)
        } catch {
            if !FileManager.default.fileExists(atPath: source.path) {
                throw AviaryError(.notFound, message: "No blob \(hash).")
            }
            throw AviaryError(
                .internal,
                message: "The blob \(hash) could not be read: \(error.localizedDescription)")
        }
        let data: Data
        do {
            data = try (stored as NSData).decompressed(using: .lz4) as Data
        } catch {
            throw AviaryError(
                .internal, message: "The blob \(hash) is damaged: it does not decompress.")
        }
        guard ContentHash.sha256Hex(data) == hash else {
            throw AviaryError(
                .internal,
                message: "The blob \(hash) is damaged: its content does not match its hash.")
        }
        return data
    }
}
