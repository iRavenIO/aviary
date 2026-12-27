import AviaryKit
import CryptoKit
import Foundation
import GRDB

// The SHA-384 of each blob, by its SHA-256 name. The record of an
// event carries both digests of every blob it names. Every blob write that a run owns records its
// digest in the same transaction as its `blob_refs` row.

public enum BlobDigests {
    /// Lower-case hex of the SHA-384 of `data`.
    public static func sha384Hex(_ data: Data) -> String {
        SHA384.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension GRDB.Database {
    /// Records the SHA-384 of the blob named `sha256`. A second record of the same blob changes
    /// nothing (the same bytes always have the same digests).
    public func recordBlobDigest(sha256: String, sha384: String) throws {
        try execute(
            sql: "INSERT OR IGNORE INTO blob_digests (sha256, sha384) VALUES (?, ?)",
            arguments: [sha256, sha384])
    }

    /// The SHA-384 (hex) of the blob named `sha256`, or nil when none was recorded.
    public func blobDigest(sha256: String) throws -> String? {
        try String.fetchOne(
            self, sql: "SELECT sha384 FROM blob_digests WHERE sha256 = ?", arguments: [sha256])
    }
}
