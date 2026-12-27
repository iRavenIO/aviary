import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

/// The streaming writer of the blob store: a part spooled in chunks is stored as
/// the same blob `put` makes, and a spool that changed after it was hashed is refused.
@Suite struct BlobSpoolTests {
    private func store() throws -> (BlobStore, URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-blob-spool-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return (BlobStore(folder: try DataFolder.open(home: home)), home)
    }

    private func bytes(_ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) }
    }

    @Test func aSpooledPartIsTheBlobPutWouldMake() throws {
        let (blobs, home) = try store()
        defer { try? FileManager.default.removeItem(at: home) }
        // Over one read of the compressor, in uneven chunks.
        let all = bytes(3 << 20 + 12345)
        let spool = blobs.openSpool()
        var offset = 0
        while offset < all.count {
            let end = min(all.count, offset + 65_536 - offset % 7)
            spool.append(Array(all[offset..<end]))
            offset = end
        }
        let finished = spool.finish()
        #expect(finished.failure == nil && finished.size == UInt64(all.count))
        #expect(finished.sha256 == ContentHash.sha256Hex(Data(all)))
        let stored = try blobs.putSpoolBeforeCommit(finished)
        #expect(stored.created && stored.hash == finished.sha256)
        #expect(try blobs.get(hash: stored.hash) == Data(all))
        // The same bytes again change nothing.
        #expect(try blobs.putSpoolBeforeCommit(finished).created == false)
        blobs.removeSpool(finished)
        let left = try FileManager.default.contentsOfDirectory(atPath: blobs.spoolFolder.path)
        #expect(left.isEmpty)
    }

    @Test func anEmptyPartIsStored() throws {
        let (blobs, home) = try store()
        defer { try? FileManager.default.removeItem(at: home) }
        let finished = blobs.openSpool().finish()
        let stored = try blobs.putSpoolBeforeCommit(finished)
        #expect(try blobs.get(hash: stored.hash) == Data())
    }

    /// Security negative: a spool whose bytes changed after they were hashed is never stored
    /// under the hash, and leaves no blob and no temporary file.
    @Test func aChangedSpoolIsRefused() throws {
        let (blobs, home) = try store()
        defer { try? FileManager.default.removeItem(at: home) }
        let spool = blobs.openSpool()
        spool.append(bytes(1000))
        let finished = spool.finish()
        let url = try #require(finished.url)
        var changed = try Data(contentsOf: url)
        changed[10] ^= 0xFF
        try changed.write(to: url)
        #expect(throws: AviaryError.self) { try blobs.putSpoolBeforeCommit(finished) }
        #expect(try blobs.contains(hash: finished.sha256) == false)
        let shard = try blobs.path(forHash: finished.sha256).deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: shard.path)) ?? []
        #expect(names.isEmpty, "left: \(names)")
    }

    @Test func aFailedSpoolIsRefused() throws {
        let (blobs, home) = try store()
        defer { try? FileManager.default.removeItem(at: home) }
        let spool = BlobSpool(url: nil, failure: "disk full")
        spool.append([1])
        #expect(throws: AviaryError.self) { try blobs.putSpoolBeforeCommit(spool.finish()) }
    }

    @Test func leftSpoolsAreRemoved() throws {
        let (blobs, home) = try store()
        defer { try? FileManager.default.removeItem(at: home) }
        for _ in 0..<3 { blobs.openSpool().append([1, 2]) }
        blobs.removeSpools()
        let left = try FileManager.default.contentsOfDirectory(atPath: blobs.spoolFolder.path)
        #expect(left.isEmpty)
    }
}
