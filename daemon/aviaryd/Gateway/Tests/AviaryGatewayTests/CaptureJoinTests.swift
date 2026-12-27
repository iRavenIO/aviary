import AviaryStorage
import CryptoKit
import Foundation
import Testing

@testable import AviaryGateway

/// `CaptureJoin`: parts are spooled chunk by chunk, checked against the
/// size and SHA-384 of their last chunk, and their spools removed when they are not stored.
@Suite struct CaptureJoinTests {
    private func chunk(
        _ key: UInt64, _ part: String = "request-body", seq: Int, _ bytes: [UInt8],
        last: Bool = false, cut: Bool = false, whole: [UInt8]? = nil, size: UInt64? = nil
    ) -> GatewayCapture {
        var c = GatewayCapture(
            exchange: key, part: part, seq: seq, data: bytes, last: last, cut: cut)
        if last {
            let all = whole ?? bytes
            c.size = size ?? UInt64(all.count)
            c.sha384 = sha384Hex(all)
        }
        return c
    }

    /// A blob store in a fresh temporary home, never the real one.
    private func store() throws -> (BlobStore, URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(
            "aviary-capture-join-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return (BlobStore(folder: try DataFolder.open(home: home)), home)
    }

    private func spools(_ store: BlobStore) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: store.spoolFolder.path)) ?? []
    }

    @Test func chunksJoinInOrderWithTheirDigest() throws {
        let (blobs, home) = try store()
        defer { try? FileManager.default.removeItem(at: home) }
        var join = CaptureJoin(store: blobs)
        join.add(chunk(1, seq: 0, [1]))
        join.add(chunk(1, seq: 1, [2]))
        join.add(chunk(1, seq: 2, [3], last: true, whole: [1, 2, 3]))
        let took = join.take(1)
        let taken = try #require(took)
        let part = try #require(taken.parts[.requestBody])
        #expect(part.loss == nil && !part.cut && part.size == 3)
        #expect(part.spool.sha384 == sha384Hex([1, 2, 3]))
        let url = try #require(part.spool.url)
        #expect(try Data(contentsOf: url) == Data([1, 2, 3]))
        #expect(join.openExchanges == 0 && join.heldBytes == 3)
        join.release(3)
        CaptureJoin.discard(taken)
        #expect(join.heldBytes == 0 && spools(blobs).isEmpty)
    }

    /// Security negative: a part whose bytes differ from its last chunk's size or digest is
    /// marked, never taken as whole.
    @Test func aMismatchIsMarked() {
        var join = CaptureJoin()
        join.add(chunk(1, seq: 0, [1]))
        join.add(chunk(1, seq: 1, [2], last: true, whole: [1, 3]))
        join.add(chunk(1, "response-body", seq: 0, [1], last: true, size: 5))
        let taken = join.take(1)
        #expect(taken?.parts[.requestBody]?.loss == .digestMismatch)
        #expect(taken?.parts[.responseBody]?.loss == .digestMismatch)
        #expect(taken?.losses.count == 2)
    }

    @Test func aCutPartIsMarked() {
        var join = CaptureJoin()
        join.add(chunk(1, seq: 0, [1], last: true, cut: true))
        let taken = join.take(1)
        #expect(taken?.parts[.requestBody]?.loss == .cut)
    }

    /// Security negative: chunks out of order, duplicated or after the last drop their part and
    /// its spool, and nothing else.
    @Test func badChunksDropTheirPart() throws {
        let (blobs, home) = try store()
        defer { try? FileManager.default.removeItem(at: home) }
        var join = CaptureJoin(store: blobs)
        join.add(chunk(1, seq: 1, [1], last: true))  // does not start at 0
        join.add(chunk(2, seq: 0, [1]))
        join.add(chunk(2, seq: 0, [1], last: true))  // duplicate
        join.add(chunk(3, seq: 0, [1], last: true))
        join.add(chunk(3, seq: 1, [2], last: true))  // after the last
        join.add(chunk(3, "response-body", seq: 0, [7], last: true))
        #expect(join.dropTotal == 3)
        let one = join.take(1)
        let two = join.take(2)
        let took = join.take(3)
        #expect(one == nil && two == nil)
        let three = try #require(took)
        #expect(three.parts.keys.sorted { $0.rawValue < $1.rawValue } == [.responseBody])
        CaptureJoin.discard(three)
        #expect(spools(blobs).isEmpty)
    }

    /// A part with seq numbers far past the former 63 is fine (no chunk count bound).
    @Test func manyChunksAreFine() {
        var join = CaptureJoin()
        var all: [UInt8] = []
        for seq in 0..<200 {
            let byte = UInt8(truncatingIfNeeded: seq)
            all.append(byte)
            join.add(chunk(1, seq: seq, [byte], last: seq == 199, whole: all))
        }
        let taken = join.take(1)
        let part = taken?.parts[.requestBody]
        #expect(part?.size == 200 && part?.loss == nil)
    }

    @Test func aPartThatNeverEndedIsNotTakenAndItsSpoolGoes() throws {
        let (blobs, home) = try store()
        defer { try? FileManager.default.removeItem(at: home) }
        var join = CaptureJoin(store: blobs)
        join.add(chunk(1, seq: 0, [1]))
        #expect(spools(blobs).count == 1)
        let taken = join.take(1)
        #expect(taken == nil)
        #expect(spools(blobs).isEmpty)
    }

    @Test func clearRemovesEveryOpenSpool() throws {
        let (blobs, home) = try store()
        defer { try? FileManager.default.removeItem(at: home) }
        var join = CaptureJoin(store: blobs)
        for key in 1...5 { join.add(chunk(UInt64(key), seq: 0, [1])) }
        #expect(spools(blobs).count == 5 && join.openExchanges == 5)
        join.clear()
        #expect(spools(blobs).isEmpty && join.openExchanges == 0)
    }
}
