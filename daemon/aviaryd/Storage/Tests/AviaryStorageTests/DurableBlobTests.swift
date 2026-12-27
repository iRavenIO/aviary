import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

@Suite struct DurableBlobTests {
    private struct Injected: Error {}

    private func leftovers(_ store: BlobStore) -> [String] {
        let enumerator = FileManager.default.enumerator(atPath: store.folder.blobs.path)
        return (enumerator?.allObjects as? [String] ?? []).filter {
            $0.hasSuffix(".lz4") || $0.contains(".tmp-")
        }
    }

    @Test(arguments: [BlobStore.Fault.flush, .rename, .folderFlush])
    func failureLeavesNothingAndIsNotRetried(fault: BlobStore.Fault) throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let calls = Counter()
        let store = BlobStore(folder: try DataFolder.open(home: home)) { point in
            if point == fault {
                calls.increment()
                throw Injected()
            }
        }
        #expect(throws: AviaryError.self) { try store.put(Data("durable".utf8)) }
        #expect(calls.value == 1)
        #expect(leftovers(store).isEmpty)
        #expect(try store.contains(hash: ContentHash.sha256Hex(Data("durable".utf8))) == false)
    }

    @Test func putWithoutFaultStores() throws {
        let home = try makeTemporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = BlobStore(folder: try DataFolder.open(home: home))
        let hash = try store.put(Data("ok".utf8))
        #expect(try store.get(hash: hash) == Data("ok".utf8))
        #expect(leftovers(store).count == 1)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
