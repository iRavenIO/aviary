import AviaryGateway
import AviaryKit
import AviaryStorage
import AviaryVM
import Foundation
import Testing

@testable import AviaryImages

/// Task K3: the container image cache folder of av-registry, in temporary folders only.
@Suite struct RegistryCacheStoreTests {
    /// A cache folder in av-registry's layout.
    private struct Cache {
        let root: URL
        var store: RegistryCacheStore { RegistryCacheStore(root: root) }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("aviary-k3-\(UUID().uuidString)", isDirectory: true)
            for folder in ["blobs/sha256", "manifests/sha256", "tags", "tmp"] {
                try FileManager.default.createDirectory(
                    at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        static func hex(_ seed: Character) -> String { String(repeating: seed, count: 64) }

        @discardableResult
        func blob(_ seed: Character, bytes: Int, age: TimeInterval) throws -> String {
            let hex = Self.hex(seed)
            let url = root.appendingPathComponent("blobs/sha256/\(hex)")
            try Data(repeating: 7, count: bytes).write(to: url)
            try "library/python\n".write(
                to: url.appendingPathExtension("repos"), atomically: true, encoding: .utf8)
            try setAge(url, age)
            return hex
        }

        @discardableResult
        func manifest(
            _ seed: Character, config: Character? = nil, layers: [Character] = [],
            children: [Character] = [], age: TimeInterval
        ) throws -> String {
            let hex = Self.hex(seed)
            var object: [String: Any] = ["schemaVersion": 2]
            if let config { object["config"] = ["digest": "sha256:" + Self.hex(config)] }
            if !layers.isEmpty {
                object["layers"] = layers.map { ["digest": "sha256:" + Self.hex($0), "size": 1] }
            }
            if !children.isEmpty {
                object["manifests"] = children.map { ["digest": "sha256:" + Self.hex($0)] }
            }
            let url = root.appendingPathComponent("manifests/sha256/\(hex)")
            try JSONSerialization.data(withJSONObject: object).write(to: url)
            try "application/vnd.oci.image.manifest.v1+json".write(
                to: url.appendingPathExtension("type"), atomically: true, encoding: .utf8)
            try setAge(url, age)
            return hex
        }

        func tag(_ repository: String, _ tag: String, _ seed: Character, age: TimeInterval) throws {
            let folder = root.appendingPathComponent("tags/\(repository)/_tags", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(tag)
            try ("sha256:" + Self.hex(seed)).write(to: url, atomically: true, encoding: .utf8)
            try setAge(url, age)
        }

        func exists(_ path: String) -> Bool {
            FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path)
        }

        func blobExists(_ seed: Character) -> Bool { exists("blobs/sha256/\(Self.hex(seed))") }
        func manifestExists(_ seed: Character) -> Bool {
            exists("manifests/sha256/\(Self.hex(seed))")
        }

        private func setAge(_ url: URL, _ age: TimeInterval) throws {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        }
    }

    /// Two images: python:3.12 (manifest m, config c, layers 1 and 2) and alpine:3 (manifest n,
    /// config d, layers 2 and 3). Layer 2 is shared. Alpine is used more recently.
    private static func twoImages() throws -> Cache {
        let cache = try Cache()
        try cache.blob("c", bytes: 10, age: 500)
        try cache.blob("1", bytes: 1000, age: 500)
        try cache.blob("2", bytes: 2000, age: 100)
        try cache.blob("d", bytes: 20, age: 100)
        try cache.blob("3", bytes: 3000, age: 100)
        try cache.manifest("a", config: "c", layers: ["1", "2"], age: 500)
        try cache.manifest("b", config: "d", layers: ["2", "3"], age: 100)
        try cache.tag("library/python", "3.12", "a", age: 500)
        try cache.tag("library/alpine", "3", "b", age: 100)
        return cache
    }

    @Test func listsEachTagWithItsDigestSizeAndLastUse() throws {
        let cache = try Self.twoImages()
        defer { cache.remove() }
        let entries = cache.store.entries()
        #expect(
            entries.map { "\($0.repository):\($0.tag)" } == [
                "library/python:3.12", "library/alpine:3",
            ])
        let python = try #require(entries.first)
        #expect(python.digest == "sha256:" + Cache.hex("a"))
        // Manifest and its type file, config, two layers, and each blob's .repos file.
        let manifestBytes =
            try FileManager.default.attributesOfItem(
                atPath: cache.root.appendingPathComponent("manifests/sha256/\(Cache.hex("a"))").path
            )[
                .size] as! Int
        let typeBytes = "application/vnd.oci.image.manifest.v1+json".utf8.count
        let reposBytes = "library/python\n".utf8.count * 3
        #expect(
            python.sizeBytes == Int64(manifestBytes + typeBytes + 10 + 1000 + 2000 + reposBytes))
        #expect(abs(python.lastUsed.timeIntervalSinceNow + 500) < 5)
        #expect(entries[1].lastUsed > python.lastUsed)
    }

    @Test func totalCountsEveryFileButTheHelpersPartialDownloads() throws {
        let cache = try Self.twoImages()
        defer { cache.remove() }
        let before = cache.store.totalBytes()
        try Data(repeating: 1, count: 50_000).write(
            to: cache.root.appendingPathComponent("tmp/part-1"))
        #expect(cache.store.totalBytes() == before)
        #expect(before > 6030)
        #expect(
            RegistryCacheStore(root: cache.root.appendingPathComponent("none")).totalBytes() == 0)
    }

    @Test func removingATagKeepsSharedBlobsAndDropsTheRest() throws {
        let cache = try Self.twoImages()
        defer { cache.remove() }
        try cache.store.remove(repository: "library/python", tag: "3.12")
        #expect(!cache.manifestExists("a"))
        #expect(!cache.exists("manifests/sha256/\(Cache.hex("a")).type"))
        #expect(!cache.blobExists("c"))
        #expect(!cache.blobExists("1"))
        #expect(!cache.exists("blobs/sha256/\(Cache.hex("1")).repos"))
        #expect(cache.blobExists("2"))
        #expect(cache.blobExists("3"))
        #expect(cache.manifestExists("b"))
        #expect(!cache.exists("tags/library/python"))
        #expect(cache.exists("tags/library/alpine/_tags/3"))
        #expect(cache.store.entries().map(\.tag) == ["3"])
    }

    @Test func removingAnIndexTagRemovesItsChildManifests() throws {
        let cache = try Cache()
        defer { cache.remove() }
        try cache.blob("c", bytes: 10, age: 10)
        try cache.blob("1", bytes: 10, age: 10)
        try cache.manifest("e", config: "c", layers: ["1"], age: 10)
        try cache.manifest("f", children: ["e"], age: 10)
        try cache.tag("library/python", "3.12", "f", age: 10)
        #expect(cache.store.entries().first?.sizeBytes ?? 0 > 20)
        try cache.store.remove(repository: "library/python", tag: "3.12")
        #expect(!cache.manifestExists("f"))
        #expect(!cache.manifestExists("e"))
        #expect(!cache.blobExists("1"))
    }

    @Test func aBadNameOrAMissingTagIsRefused() throws {
        let cache = try Self.twoImages()
        defer { cache.remove() }
        for (repository, tag) in [
            ("../etc", "3"), ("library/Python", "3"), ("library//python", "3"),
            ("library/python", "../3"), ("library/python", ".3"), ("", "3"),
            ("library/python", "3.13"), ("library/ruby", "3"),
        ] {
            #expect(throws: AviaryError.self, "\(repository):\(tag)") {
                try cache.store.remove(repository: repository, tag: tag)
            }
        }
        #expect(cache.store.entries().count == 2)
    }

    @Test func clearRemovesEverythingButTheFoldersAndPartialDownloads() throws {
        let cache = try Self.twoImages()
        defer { cache.remove() }
        try Data([1]).write(to: cache.root.appendingPathComponent("tmp/part-1"))
        cache.store.clear()
        #expect(cache.store.entries().isEmpty)
        #expect(cache.store.totalBytes() == 0)
        #expect(cache.exists("blobs/sha256"))
        #expect(cache.exists("manifests/sha256"))
        #expect(cache.exists("tags"))
        #expect(cache.exists("tmp/part-1"))
    }

    @Test func theLimitRemovesTheOldestUsedContentFirst() throws {
        let cache = try Self.twoImages()
        defer { cache.remove() }
        let total = cache.store.totalBytes()
        #expect(cache.store.enforce(limit: total) == 0)
        // Dropping the oldest content (python's manifest, config and layer 1) is enough.
        let removed = cache.store.enforce(limit: total - 1000)
        #expect(removed >= 1000)
        #expect(cache.store.totalBytes() <= total - 1000)
        #expect(!cache.blobExists("1"))
        #expect(cache.blobExists("2"))
        #expect(cache.blobExists("3"))
        #expect(cache.manifestExists("b"))
        #expect(cache.store.entries().map(\.repository).contains("library/alpine"))
        // Past python's content the limit reaches alpine's; the tag whose manifest went goes.
        cache.store.enforce(limit: cache.store.totalBytes() - 2000)
        #expect(!cache.manifestExists("a"))
        #expect(!cache.exists("tags/library/python"))
        #expect(cache.blobExists("3"))
        // A limit of 0 empties the cache.
        cache.store.enforce(limit: 0)
        #expect(cache.store.totalBytes() == 0)
        #expect(cache.store.entries().isEmpty)
    }

    @Test func aSymbolicLinkIsNeverFollowed() throws {
        let cache = try Self.twoImages()
        defer { cache.remove() }
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-k3-outside-\(UUID().uuidString)")
        try Data(repeating: 1, count: 100).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = cache.root.appendingPathComponent("blobs/sha256/\(Cache.hex("9"))")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let total = cache.store.totalBytes()
        cache.store.clear()
        #expect(FileManager.default.fileExists(atPath: outside.path))
        #expect(total > 0)
    }

    @Test func theLimitSettingIsInGiBWithADefaultOf20() {
        #expect(GlobalSettingKey.containerCacheLimitGiB == "images.containerCacheLimitGiB")
        #expect(RegistryCacheStore.limitBytes(gib: nil) == 20 << 30)
        #expect(RegistryCacheStore.limitBytes(gib: 0) == 20 << 30)
        #expect(RegistryCacheStore.limitBytes(gib: 3) == 3 << 30)
    }

    @Test func theDataFolderNamesTheCacheBesideDownloads() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-k3-home-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = try DataFolder.open(home: home)
        #expect(
            folder.registryCache.deletingLastPathComponent().path
                == folder.downloads.deletingLastPathComponent().path)
        #expect(folder.registryCache.lastPathComponent == "registry-cache")
    }

    @Test func aRegisteredPlanCarriesThePortOfTheRunningCache() {
        let plans = GatewayPlans()
        let entry = GatewayPlanEntry(mode: .allowlist)
        let url = URL(fileURLWithPath: "/tmp")
        let vm = VMID(rawValue: "vm-1")
        #expect(plans.registryPort == 0)
        #expect(
            entry.plan(
                vm: vm, macAddress: "02:00:00:00:00:01", helpersFolder: url, sandboxFolder: url,
                rulesFolder: url, registryPort: plans.registryPort
            ).start.registryPort == 0)
        plans.registryPort = 41234
        #expect(
            entry.plan(
                vm: vm, macAddress: "02:00:00:00:00:01", helpersFolder: url, sandboxFolder: url,
                rulesFolder: url, registryPort: plans.registryPort
            ).start.registryPort == 41234)
    }
}
