import AviaryKit
import Compression
import CryptoKit
import Foundation

/// The file side of the blob store: bodies named by the SHA-256 of their
/// uncompressed content, stored LZ4-compressed under `blobs/<h0h1>/<h2h3>/<sha256>.lz4`.
///
/// No reference counting here: `blob_refs` is kept elsewhere.
public struct BlobStore: Sendable {
    /// Where a test can make a write fail, or count the flushes. Test seam only.
    /// `flush` is the file's `F_FULLFSYNC` (`put`), `plainFlush` its `fsync`
    /// (`putBeforeCommit`), `folderFlush` the blob's folder, `parentFlush` the parent of a shard
    /// folder that was just made.
    enum Fault: Sendable { case flush, plainFlush, rename, folderFlush, parentFlush }

    public let folder: DataFolder
    private let faultHook: (@Sendable (Fault) throws -> Void)?
    /// The read side, which `BlobReader` alone owns.
    private let reader: BlobReader

    public init(folder: DataFolder) {
        self.init(folder: folder, faultHook: nil)
    }

    init(folder: DataFolder, faultHook: (@Sendable (Fault) throws -> Void)?) {
        self.folder = folder
        self.faultHook = faultHook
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
    ///
    /// Durable: the temporary file is flushed with `F_FULLFSYNC` (plain `fsync` only where
    /// the volume reports `ENOTSUP` or `EINVAL`), renamed, and the folder is flushed. A failed
    /// flush throws and is never tried again; the temporary file is removed and nothing is left
    /// under the final name.
    @discardableResult
    public func put(_ data: Data) throws -> String {
        try store(data, full: true).hash
    }

    /// Stores `data` for a batch whose SQLite commit comes next. The file is
    /// flushed with plain `fsync`, renamed, and its folder flushed with `fsync`; no `F_FULLFSYNC`
    /// runs here. The blob is durable only once the caller's transaction commits with
    /// `fullfsync`, whose `F_FULLFSYNC` empties the drive's cache, this file included. So the
    /// caller must call it inside the write transaction that names the blob, never on its own.
    /// A failed write or flush throws, as for `put`.
    /// `created` is true when this call made the file, so a caller whose transaction then
    /// fails knows which files it left.
    @discardableResult
    public func putBeforeCommit(_ data: Data) throws -> (hash: String, created: Bool) {
        try store(data, full: false)
    }

    private func store(_ data: Data, full: Bool) throws -> (hash: String, created: Bool) {
        let hash = ContentHash.sha256Hex(data)
        let target = try path(forHash: hash)
        if try contains(hash: hash) { return (hash, false) }

        let compressed: Data
        do {
            compressed = try (data as NSData).compressed(using: .lz4) as Data
        } catch {
            throw AviaryError(
                .internal, message: "A blob could not be compressed: \(error.localizedDescription)")
        }

        let directory = target.deletingLastPathComponent()
        try ensureShard(directory.deletingLastPathComponent())
        try ensureShard(directory)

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
                let written = write(
                    descriptor, buffer.baseAddress! + offset, buffer.count - offset)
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
        if failure == nil { failure = full ? flush(descriptor) : plainFlush(descriptor) }
        close(descriptor)
        if failure == nil {
            do {
                try faultHook?(.rename)
                if rename(temporary.path, target.path) != 0 {
                    failure = String(cString: strerror(errno))
                }
            } catch {
                failure = "\(error)"
            }
        }
        if let failure {
            unlink(temporary.path)
            throw AviaryError(.internal, message: "A blob could not be written: \(failure)")
        }
        if let failure = flushFolder(directory, point: .folderFlush) {
            // The name is not known to be durable: do not leave it for `contains` to trust.
            unlink(target.path)
            throw AviaryError(.internal, message: "A blob could not be written: \(failure)")
        }
        return (hash, true)
    }

    // MARK: Streamed parts

    /// The folder of the spool files of parts that are still arriving.
    public var spoolFolder: URL { folder.blobs.appendingPathComponent(".spool", isDirectory: true) }

    /// Starts a spool file for a part whose bytes arrive in chunks. The part is
    /// never held in memory: each chunk is appended to the file and to a running SHA-256 and
    /// SHA-384.
    public func openSpool() -> BlobSpool {
        do {
            try DataFolder.ensureDirectory(spoolFolder, mode: 0o700, label: "The blob spool folder")
        } catch {
            return BlobSpool(url: nil, failure: "\(error)")
        }
        let url = spoolFolder.appendingPathComponent(UUID().uuidString, isDirectory: false)
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            return BlobSpool(url: nil, failure: String(cString: strerror(errno)))
        }
        close(descriptor)
        return BlobSpool(url: url, failure: nil)
    }

    /// Stores a finished spool as the blob of its SHA-256, for a batch whose SQLite commit comes
    /// next (as `putBeforeCommit`): the spool is read in pieces, checked against
    /// the hash it was named by, compressed into a temporary file in the shard folder, flushed
    /// with plain `fsync`, renamed, and the folder flushed. The spool itself stays; the caller
    /// removes it with `removeSpool` whether the batch commits or not. A spool that failed, or
    /// whose bytes changed on disk, throws.
    @discardableResult
    public func putSpoolBeforeCommit(_ spool: BlobSpool.Finished) throws -> (
        hash: String, created: Bool
    ) {
        if let failure = spool.failure {
            throw AviaryError(.internal, message: "A blob could not be written: \(failure)")
        }
        guard let source = spool.url else {
            throw AviaryError(.internal, message: "A blob could not be written: no spool file")
        }
        let hash = spool.sha256
        let target = try path(forHash: hash)
        if try contains(hash: hash) { return (hash, false) }
        let directory = target.deletingLastPathComponent()
        try ensureShard(directory.deletingLastPathComponent())
        try ensureShard(directory)
        let temporary = directory.appendingPathComponent(".tmp-\(UUID().uuidString)")
        var failure = Self.compress(spool: source, into: temporary, expecting: spool)
        if failure == nil {
            let descriptor = open(temporary.path, O_WRONLY | O_NOFOLLOW)
            if descriptor < 0 {
                failure = String(cString: strerror(errno))
            } else {
                if fchmod(descriptor, 0o600) != 0 { failure = String(cString: strerror(errno)) }
                if failure == nil { failure = plainFlush(descriptor) }
                close(descriptor)
            }
        }
        if failure == nil {
            do {
                try faultHook?(.rename)
                if rename(temporary.path, target.path) != 0 {
                    failure = String(cString: strerror(errno))
                }
            } catch {
                failure = "\(error)"
            }
        }
        if let failure {
            unlink(temporary.path)
            throw AviaryError(.internal, message: "A blob could not be written: \(failure)")
        }
        if let failure = flushFolder(directory, point: .folderFlush) {
            unlink(target.path)
            throw AviaryError(.internal, message: "A blob could not be written: \(failure)")
        }
        return (hash, true)
    }

    /// Removes a spool file. Missing files are fine.
    public func removeSpool(_ spool: BlobSpool.Finished) {
        if let url = spool.url { unlink(url.path) }
    }

    /// Removes every spool file, for spools a stopped daemon left (no part is ever resumed).
    public func removeSpools() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: spoolFolder.path)) ?? []
        for name in names { unlink(spoolFolder.appendingPathComponent(name).path) }
    }

    /// The size of one read of a spool while it is compressed.
    static let spoolReadBytes = 1 << 20

    /// Reads `source` in pieces into an LZ4 stream written to `target` (the format of
    /// `NSData.compressed(using: .lz4)`). Returns the failure text, or nil. The bytes read must
    /// have the spool's size and SHA-256, so a changed spool is never stored under the name.
    private static func compress(
        spool source: URL, into target: URL, expecting spool: BlobSpool.Finished
    ) -> String? {
        let input = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard input >= 0 else { return String(cString: strerror(errno)) }
        defer { close(input) }
        let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard output >= 0 else { return String(cString: strerror(errno)) }
        defer { close(output) }
        let placeholder = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { placeholder.deallocate() }
        var stream = compression_stream(
            dst_ptr: placeholder, dst_size: 0, src_ptr: placeholder, src_size: 0, state: nil)
        let started = compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_LZ4)
        guard started == COMPRESSION_STATUS_OK else { return "the compressor did not start" }
        defer { compression_stream_destroy(&stream) }
        let readBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: spoolReadBytes)
        defer { readBuffer.deallocate() }
        let outCapacity = 1 << 16
        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outCapacity)
        defer { outBuffer.deallocate() }
        var hasher = SHA256()
        var total: UInt64 = 0
        var finished = false
        while !finished {
            var count = read(input, readBuffer, spoolReadBytes)
            while count < 0 && errno == EINTR { count = read(input, readBuffer, spoolReadBytes) }
            guard count >= 0 else { return String(cString: strerror(errno)) }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: readBuffer, count: count))
            total += UInt64(count)
            let last = count == 0
            stream.src_ptr = UnsafePointer(readBuffer)
            stream.src_size = count
            repeat {
                stream.dst_ptr = outBuffer
                stream.dst_size = outCapacity
                let flags = last ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                let status = compression_stream_process(&stream, flags)
                guard status != COMPRESSION_STATUS_ERROR else { return "the compressor failed" }
                if let failure = writeAll(output, outBuffer, outCapacity - stream.dst_size) {
                    return failure
                }
                if status == COMPRESSION_STATUS_END { finished = true }
            } while stream.src_size > 0 || (last && !finished)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == spool.size, digest == spool.sha256 else {
            return "the spool changed after it was hashed"
        }
        return nil
    }

    private static func writeAll(
        _ descriptor: Int32, _ base: UnsafeMutablePointer<UInt8>, _ count: Int
    )
        -> String?
    {
        var offset = 0
        while offset < count {
            let written = write(descriptor, base + offset, count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                return String(cString: strerror(errno))
            }
            offset += written
        }
        return nil
    }

    /// Makes a shard folder when it is missing, and then flushes its parent, so the new folder
    /// entry survives a crash with the blob inside it.
    private func ensureShard(_ directory: URL) throws {
        var info = stat()
        let existed = lstat(directory.path, &info) == 0
        try DataFolder.ensureDirectory(directory, mode: 0o700, label: "A blob folder")
        guard !existed else { return }
        if let failure = flushFolder(directory.deletingLastPathComponent(), point: .parentFlush) {
            throw AviaryError(.internal, message: "A blob folder could not be flushed: \(failure)")
        }
    }

    /// Flushes the file to the drive. Returns the failure text, or nil.
    private func flush(_ descriptor: Int32) -> String? {
        do {
            try faultHook?(.flush)
        } catch {
            return "\(error)"
        }
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return nil }
        let code = errno
        if code == ENOTSUP || code == EINVAL {
            return fsync(descriptor) == 0 ? nil : String(cString: strerror(errno))
        }
        return String(cString: strerror(code))
    }

    /// Flushes the file to the volume with plain `fsync`. Returns the failure
    /// text, or nil.
    private func plainFlush(_ descriptor: Int32) -> String? {
        do {
            try faultHook?(.plainFlush)
        } catch {
            return "\(error)"
        }
        return fsync(descriptor) == 0 ? nil : String(cString: strerror(errno))
    }

    /// Flushes a folder so its names survive a crash. Returns the failure text, or nil.
    private func flushFolder(_ directory: URL, point: Fault) -> String? {
        do {
            try faultHook?(point)
        } catch {
            return "\(error)"
        }
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY)
        guard descriptor >= 0 else { return String(cString: strerror(errno)) }
        defer { close(descriptor) }
        return fsync(descriptor) == 0 ? nil : String(cString: strerror(errno))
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

/// One part that arrives in chunks, appended to a spool file as it comes, with its
/// running size, SHA-256 (the blob's name) and SHA-384 (the record's check). Not thread-safe:
/// the record sink uses one only under its own lock, and hands on only the `Finished` value.
public final class BlobSpool: @unchecked Sendable {
    /// A spool whose last chunk came. `failure` is set when a write failed; the part is then
    /// not stored.
    public struct Finished: Sendable, Equatable {
        public var url: URL?
        public var sha256: String
        public var sha384: String
        public var size: UInt64
        public var failure: String?
    }

    private let url: URL?
    private var failure: String?
    private var sha256 = SHA256()
    private var sha384 = SHA384()
    public private(set) var size: UInt64 = 0

    public init(url: URL?, failure: String?) {
        self.url = url
        self.failure = failure
    }

    /// Appends one chunk. A failed write is kept and reported by `finish`; later chunks are
    /// still hashed so the digest check stays meaningful.
    public func append(_ bytes: [UInt8]) {
        sha256.update(data: bytes)
        sha384.update(data: bytes)
        size += UInt64(bytes.count)
        guard failure == nil, let url, !bytes.isEmpty else { return }
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW)
        guard descriptor >= 0 else {
            failure = String(cString: strerror(errno))
            return
        }
        defer { close(descriptor) }
        bytes.withUnsafeBytes { buffer in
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
    }

    public func finish() -> Finished {
        Finished(
            url: url, sha256: Self.hex(sha256.finalize()), sha384: Self.hex(sha384.finalize()),
            size: size, failure: failure)
    }

    /// Removes the spool file of a part that will not be stored.
    public func discard() {
        if let url { unlink(url.path) }
    }

    private static func hex(_ digest: some Sequence<UInt8>) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// The read side of the blob store: paths, presence and content, and nothing that writes.
/// The CLI reads build logs with it from a folder opened by `DataFolder.openReadOnly`, so a read never creates a folder or a file.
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
