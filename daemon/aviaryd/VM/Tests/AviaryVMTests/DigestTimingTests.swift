import Foundation
import Testing

@testable import AviaryVM

/// Measures how long it takes to hash a 100 GiB sparse RAW file (plan section 9, risk of task 7).
/// The file is sparse, so it uses no disk. The test runs only with `AVIARY_MEASURE=1`.
@Suite struct DigestTimingTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AVIARY_MEASURE"] == "1"))
    func hashingAHundredGiBSparseFile() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-digest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("disk.raw")
        try Data().write(to: file)
        let size: UInt64 = 100 << 30
        try DiskOps.grow(file: file, to: size)

        let start = ContinuousClock.now
        let digest = try DiskOps.sha256Hex(of: file)
        let elapsed = ContinuousClock.now - start

        let seconds =
            Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18
        print(
            "DIGEST_TIMING: hashed \(size >> 30) GiB sparse in "
                + String(format: "%.1f", seconds) + " seconds, "
                + String(format: "%.2f", Double(size) / seconds / 1e9) + " GB/s")
        #expect(digest.count == 64)
    }
}
