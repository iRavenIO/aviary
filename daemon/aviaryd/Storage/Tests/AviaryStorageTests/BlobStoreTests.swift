import AviaryKit
import Foundation
import Testing

@testable import AviaryStorage

@Suite struct BlobStoreTests {
    private func makeStore() throws -> (BlobStore, URL) {
        let home = try makeTemporaryHome()
        let folder = try DataFolder.open(home: home)
        return (BlobStore(folder: folder), home)
    }

    @Test func putGetRoundTrip() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let data = Data("hello blob ".utf8) + Data(repeating: 0x41, count: 5000)
        let hash = try store.put(data)
        #expect(hash == ContentHash.sha256Hex(data))
        #expect(try store.get(hash: hash) == data)
    }

    @Test func emptyAndRandomData() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let empty = try store.put(Data())
        #expect(try store.get(hash: empty) == Data())
        var generator = SystemRandomNumberGenerator()
        let random = Data((0..<100_000).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let hash = try store.put(random)
        #expect(try store.get(hash: hash) == random)
    }

    @Test func pathAndModes() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let hash = try store.put(Data("layout".utf8))
        let file = try store.path(forHash: hash)
        let expected =
            store.folder.blobs.path
            + "/\(hash.prefix(2))/\(hash.dropFirst(2).prefix(2))/\(hash).lz4"
        #expect(file.path == expected)
        #expect(modeOf(file) == 0o600)
        #expect(modeOf(file.deletingLastPathComponent()) == 0o700)
        #expect(modeOf(file.deletingLastPathComponent().deletingLastPathComponent()) == 0o700)
    }

    @Test func storedFormIsCompressed() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let data = Data(repeating: 0x61, count: 100_000)
        let hash = try store.put(data)
        let stored = try Data(contentsOf: store.path(forHash: hash))
        #expect(stored.count < data.count / 10)
    }

    @Test func putIsIdempotent() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let data = Data("same".utf8)
        let first = try store.put(data)
        let file = try store.path(forHash: first)
        let before = try FileManager.default.attributesOfItem(atPath: file.path)
        let second = try store.put(data)
        let after = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(first == second)
        #expect(before[.systemFileNumber] as? UInt64 == after[.systemFileNumber] as? UInt64)
    }

    @Test func noTemporaryFilesLeftBehind() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try store.put(Data("one".utf8))
        _ = try store.put(Data("two".utf8))
        let enumerator = FileManager.default.enumerator(atPath: store.folder.blobs.path)!
        for case let name as String in enumerator {
            #expect(!name.contains(".tmp-"))
        }
    }

    @Test func corruptedBlobIsDetected() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let data = Data((0..<2000).map { UInt8($0 % 251) })
        let hash = try store.put(data)
        let file = try store.path(forHash: hash)
        var stored = try Data(contentsOf: file)
        stored[stored.count / 2] ^= 0xFF
        try stored.write(to: file)
        do {
            let result = try store.get(hash: hash)
            // A flipped byte may still decompress; the hash check must then catch it.
            Issue.record("corrupted blob was returned: \(result.count) bytes")
        } catch let error as AviaryError {
            #expect(error.code == .internal)
        }
    }

    @Test func swappedContentIsDetected() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let hashA = try store.put(Data("content A".utf8))
        let hashB = try store.put(Data("content B".utf8))
        let fileA = try store.path(forHash: hashA)
        let fileB = try store.path(forHash: hashB)
        try Data(contentsOf: fileB).write(to: fileA)
        #expect(throws: AviaryError.self) { try store.get(hash: hashA) }
    }

    @Test func garbageFileIsDetected() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let hash = try store.put(Data("victim".utf8))
        try Data("not lz4 at all".utf8).write(to: store.path(forHash: hash))
        #expect(throws: AviaryError.self) { try store.get(hash: hash) }
    }

    @Test func missingBlobIsNotFound() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let hash = ContentHash.sha256Hex("nothing")
        do {
            _ = try store.get(hash: hash)
            Issue.record("missing blob returned data")
        } catch let error as AviaryError {
            #expect(error.code == .notFound)
        }
    }

    @Test func badHashIsRefused() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        for bad in ["", "abc", "../../etc/passwd", String(repeating: "A", count: 64)] {
            #expect(throws: AviaryError.self) { try store.get(hash: bad) }
            #expect(throws: AviaryError.self) { try store.delete(hash: bad) }
        }
    }

    @Test func deleteRemovesAndIsIdempotent() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let hash = try store.put(Data("gone".utf8))
        #expect(try store.contains(hash: hash))
        #expect(try store.delete(hash: hash))
        #expect(try !store.contains(hash: hash))
        #expect(try !store.delete(hash: hash))
        #expect(throws: AviaryError.self) { try store.get(hash: hash) }
    }

    @Test func putAfterDeleteWorks() throws {
        let (store, home) = try makeStore()
        defer { try? FileManager.default.removeItem(at: home) }
        let data = Data("again".utf8)
        let hash = try store.put(data)
        try store.delete(hash: hash)
        #expect(try store.put(data) == hash)
        #expect(try store.get(hash: hash) == data)
    }
}
