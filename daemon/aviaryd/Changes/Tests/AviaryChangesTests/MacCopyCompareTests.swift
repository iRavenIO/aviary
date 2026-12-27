import Darwin
import Foundation
import Testing

@testable import AviaryChanges

struct MacCopyCompareTests {
    private let stampA = Date(timeIntervalSince1970: 1_700_000_000)
    private let stampB = Date(timeIntervalSince1970: 1_700_000_500)

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("compare-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ bytes: [UInt8], _ name: String, in dir: URL, _ time: Date) throws {
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: url.path)
    }

    private func with<T>(
        _ one: URL, _ two: URL, _ body: (Int32, Int32) throws -> T
    ) throws -> T {
        let left = open(one.path, MacCopyCompare.folderFlags)
        let right = open(two.path, MacCopyCompare.folderFlags)
        defer {
            Darwin.close(left)
            Darwin.close(right)
        }
        return try body(left, right)
    }

    @Test func theLimitIs64MiB() {
        #expect(MacCopyCompare.maxContentBytes == 64 << 20)
    }

    @Test func aFileOverOneMiBWithAnotherTimeAndTheSameContentIsSame() throws {
        let one = try folder()
        let two = try folder()
        defer {
            try? FileManager.default.removeItem(at: one)
            try? FileManager.default.removeItem(at: two)
        }
        let bytes = [UInt8](repeating: 7, count: (1 << 20) + 5)
        try write(bytes, "a.bin", in: one, stampA)
        try write(bytes, "a.bin", in: two, stampB)
        try with(one, two) { mac, base in
            #expect(!MacCopyCompare.differs(macParent: mac, baseParent: base, name: "a.bin"))
        }
    }

    @Test func aDifferenceInTheLastByteOfALargeFileIsFound() throws {
        let one = try folder()
        let two = try folder()
        defer {
            try? FileManager.default.removeItem(at: one)
            try? FileManager.default.removeItem(at: two)
        }
        var bytes = [UInt8](repeating: 7, count: 3 * MacCopyCompare.chunkBytes + 11)
        try write(bytes, "a.bin", in: one, stampA)
        bytes[bytes.count - 1] = 8
        try write(bytes, "a.bin", in: two, stampB)
        try with(one, two) { mac, base in
            #expect(MacCopyCompare.differs(macParent: mac, baseParent: base, name: "a.bin"))
        }
    }

    @Test func aDifferenceInTheFirstChunkIsFound() throws {
        let one = try folder()
        let two = try folder()
        defer {
            try? FileManager.default.removeItem(at: one)
            try? FileManager.default.removeItem(at: two)
        }
        var bytes = [UInt8](repeating: 7, count: 2 * MacCopyCompare.chunkBytes)
        try write(bytes, "a.bin", in: one, stampA)
        bytes[0] = 1
        try write(bytes, "a.bin", in: two, stampB)
        try with(one, two) { mac, base in
            #expect(MacCopyCompare.differs(macParent: mac, baseParent: base, name: "a.bin"))
        }
    }

    @Test func aFileOverTheLimitWithAnotherTimeCountsAsDifferent() throws {
        let one = try folder()
        let two = try folder()
        defer {
            try? FileManager.default.removeItem(at: one)
            try? FileManager.default.removeItem(at: two)
        }
        let bytes = [UInt8](repeating: 7, count: 100)
        try write(bytes, "a.bin", in: one, stampA)
        try write(bytes, "a.bin", in: two, stampB)
        try with(one, two) { mac, base in
            #expect(
                MacCopyCompare.differs(macParent: mac, baseParent: base, name: "a.bin", limit: 99))
            #expect(
                !MacCopyCompare.differs(macParent: mac, baseParent: base, name: "a.bin", limit: 100)
            )
            #expect(
                !MacCopyCompare.sameContent(mac, base, name: "a.bin", size: 100, limit: 99))
        }
    }

    @Test func aRealFileOver64MiBIsDifferentWithoutBeingRead() throws {
        let one = try folder()
        let two = try folder()
        defer {
            try? FileManager.default.removeItem(at: one)
            try? FileManager.default.removeItem(at: two)
        }
        let size = off_t(MacCopyCompare.maxContentBytes) + 1
        for (dir, time) in [(one, stampA), (two, stampB)] {
            let path = dir.appendingPathComponent("big.bin").path
            let fd = open(path, O_CREAT | O_WRONLY, 0o600)
            #expect(fd >= 0)
            #expect(ftruncate(fd, size) == 0)
            Darwin.close(fd)
            try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: path)
        }
        try with(one, two) { mac, base in
            #expect(MacCopyCompare.differs(macParent: mac, baseParent: base, name: "big.bin"))
        }
    }

    @Test func aFileAtTheLimitIsComparedByContent() throws {
        let one = try folder()
        let two = try folder()
        defer {
            try? FileManager.default.removeItem(at: one)
            try? FileManager.default.removeItem(at: two)
        }
        let size = off_t(MacCopyCompare.maxContentBytes)
        for (dir, time) in [(one, stampA), (two, stampB)] {
            let path = dir.appendingPathComponent("big.bin").path
            let fd = open(path, O_CREAT | O_WRONLY, 0o600)
            #expect(ftruncate(fd, size) == 0)
            Darwin.close(fd)
            try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: path)
        }
        try with(one, two) { mac, base in
            #expect(!MacCopyCompare.differs(macParent: mac, baseParent: base, name: "big.bin"))
        }
    }

    @Test func differsTakesAnyTwoParents() throws {
        let one = try folder()
        let two = try folder()
        defer {
            try? FileManager.default.removeItem(at: one)
            try? FileManager.default.removeItem(at: two)
        }
        try write([1, 2, 3], "x", in: one, stampA)
        try write([1, 2, 3], "x", in: two, stampB)
        try with(one, two) { first, second in
            #expect(!MacCopyCompare.differs(macParent: first, baseParent: second, name: "x"))
            #expect(!MacCopyCompare.differs(macParent: second, baseParent: first, name: "x"))
            #expect(MacCopyCompare.differs(macParent: first, baseParent: nil, name: "x"))
            #expect(!MacCopyCompare.differs(macParent: nil, baseParent: nil, name: "x"))
        }
    }
}
