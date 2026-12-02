import CryptoKit
import Foundation
import Testing

@testable import AviaryWorkspace

/// Builds `.git/index` files by hand, in the layout of git's `Documentation/gitformat-index`.
enum IndexBytes {
    struct Entry {
        var path: [UInt8]
        var mode: UInt32 = 0o100644
        var extended: UInt16?
        var stage: UInt16 = 0

        init(_ path: String, mode: UInt32 = 0o100644, extended: UInt16? = nil) {
            self.path = Array(path.utf8)
            self.mode = mode
            self.extended = extended
        }

        init(bytes: [UInt8]) { path = bytes }
    }

    static func be32(_ value: UInt32) -> [UInt8] {
        [
            UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF),
            UInt8(value & 0xFF),
        ]
    }

    static func be16(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }

    /// Git's `encode_varint`.
    static func varint(_ number: Int) -> [UInt8] {
        var value = number
        var out: [UInt8] = [UInt8(value & 0x7F)]
        value >>= 7
        while value != 0 {
            value -= 1
            out.insert(0x80 | UInt8(value & 0x7F), at: 0)
            value >>= 7
        }
        return out
    }

    /// The bytes of an index without its checksum.
    static func body(
        version: UInt32, entries: [Entry], extensions: [(String, [UInt8])] = [],
        hashSize: Int = 20, count: UInt32? = nil
    ) -> [UInt8] {
        var out = Array("DIRC".utf8) + be32(version) + be32(count ?? UInt32(entries.count))
        var previous: [UInt8] = []
        for entry in entries {
            let start = out.count
            out += [UInt8](repeating: 1, count: 24)
            out += be32(entry.mode)
            out += [UInt8](repeating: 2, count: 12)
            out += [UInt8](repeating: 0xAB, count: hashSize)
            var flags = UInt16(min(entry.path.count, 0xFFF)) | entry.stage << 12
            if entry.extended != nil { flags |= 0x4000 }
            out += be16(flags)
            if let extended = entry.extended { out += be16(extended) }
            if version == 4 {
                var common = 0
                while common < min(previous.count, entry.path.count),
                    previous[common] == entry.path[common]
                {
                    common += 1
                }
                out += varint(previous.count - common)
                out += entry.path[common...] + [0]
            } else {
                let size = (out.count - start + entry.path.count + 8) & ~7
                out += entry.path
                out += [UInt8](repeating: 0, count: start + size - out.count)
            }
            previous = entry.path
        }
        for (signature, data) in extensions {
            out += Array(signature.utf8) + be32(UInt32(data.count)) + data
        }
        return out
    }

    /// Appends the checksum git writes: SHA-1, or SHA-256 when `hashSize` is 32.
    static func seal(_ body: [UInt8], hashSize: Int = 20) -> [UInt8] {
        hashSize == 32
            ? body + Array(SHA256.hash(data: body)) : body + Array(Insecure.SHA1.hash(data: body))
    }

    static func index(
        version: UInt32, _ entries: [Entry], extensions: [(String, [UInt8])] = []
    ) -> [UInt8] {
        seal(body(version: version, entries: entries, extensions: extensions))
    }

    static let sample: [Entry] = [
        Entry(".env"), Entry("README.md"), Entry("app/b/.env.local"), Entry("app/b/site.pem"),
        Entry("bin/run", mode: 0o100755), Entry("link", mode: 0o120000),
        Entry("vendor/lib", mode: 0o160000),
    ]
}

/// A small deterministic generator, so a failing mutation can be found again.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct GitIndexReaderTests {
    private func paths(_ result: GitIndexResult) -> [String]? {
        guard case .tracked(let entries) = result else { return nil }
        return entries.map(\.path)
    }

    private func reason(_ result: GitIndexResult) -> String? {
        guard case .notListed(let reason) = result else { return nil }
        return reason
    }

    @Test func readsVersion2WithModes() {
        let result = GitIndexReader.parse(IndexBytes.index(version: 2, IndexBytes.sample))
        guard case .tracked(let entries) = result else {
            Issue.record("not listed: \(result)")
            return
        }
        #expect(
            entries.map(\.path)
                == IndexBytes.sample.map { String(decoding: $0.path, as: UTF8.self) })
        #expect(entries.map(\.mode) == IndexBytes.sample.map(\.mode))
        #expect(entries.filter(\.isGitlink).map(\.path) == ["vendor/lib"])
    }

    @Test func readsVersion3WithExtendedFlags() {
        var entries = IndexBytes.sample
        entries[1].extended = 0x4000  // skip-worktree
        entries[2].extended = 0x2000  // intent-to-add
        let parsed = paths(GitIndexReader.parse(IndexBytes.index(version: 3, entries)))
        #expect(parsed == entries.map { String(decoding: $0.path, as: UTF8.self) })

        // A reserved extended bit, and extended flags in version 2, are refused.
        entries[1].extended = 0x8000
        #expect(reason(GitIndexReader.parse(IndexBytes.index(version: 3, entries))) != nil)
        entries[1].extended = 0x4000
        #expect(reason(GitIndexReader.parse(IndexBytes.index(version: 2, entries))) != nil)
    }

    @Test func readsVersion4WithPrefixCompression() {
        let names = [
            "app/a.txt", "app/b/.env", "app/b/c.pem", "app/b/c.pem.bak", "docs/x", "z",
        ]
        let bytes = IndexBytes.index(version: 4, names.map { IndexBytes.Entry($0) })
        #expect(paths(GitIndexReader.parse(bytes)) == names)
        // The names are compressed: the second entry strips 5 bytes ("a.txt") and adds "b/.env".
        #expect(
            bytes.count < IndexBytes.index(version: 2, names.map { IndexBytes.Entry($0) }).count)
        #expect(IndexBytes.varint(200) == [0x80, 0x48])
    }

    @Test func version4StripLongerThanThePreviousNameIsRefused() {
        var body = IndexBytes.body(
            version: 4, entries: [IndexBytes.Entry("ab"), IndexBytes.Entry("cd")])
        // The second entry's strip count is the byte after its fixed part: make it 3 (> 2).
        let second = 12 + 62 + 1 + 3  // header, first entry fixed part, varint, "ab\0"
        #expect(body[second + 62] == 2)
        body[second + 62] = 3
        #expect(reason(GitIndexReader.parse(IndexBytes.seal(body))) != nil)
        // A varint that never ends.
        body[second + 62] = 0x81
        body[second + 63] = 0x81
        #expect(reason(GitIndexReader.parse(IndexBytes.seal(body))) != nil)
    }

    @Test func readsSHA256AndSkipHashIndexes() {
        let entries = [IndexBytes.Entry(".env"), IndexBytes.Entry("a")]
        let sha256 = IndexBytes.seal(
            IndexBytes.body(version: 2, entries: entries, hashSize: 32), hashSize: 32)
        #expect(paths(GitIndexReader.parse(sha256)) == [".env", "a"])
        let zero20 =
            IndexBytes.body(version: 2, entries: entries) + [UInt8](repeating: 0, count: 20)
        #expect(paths(GitIndexReader.parse(zero20)) == [".env", "a"])
        let zero32 =
            IndexBytes.body(version: 2, entries: entries, hashSize: 32)
            + [UInt8](repeating: 0, count: 32)
        #expect(paths(GitIndexReader.parse(zero32)) == [".env", "a"])
        var damaged = IndexBytes.index(version: 2, entries)
        damaged[20] ^= 1
        #expect(reason(GitIndexReader.parse(damaged))?.contains("checksum") == true)
    }

    /// The checked scan calls `visit` for one reading only, also when a skip-hash index is
    /// tried as SHA-1 and then read as SHA-256 (review A finding 1.3).
    @Test func checkedScanVisitsEachEntryOnce() {
        let entries = [IndexBytes.Entry(".env"), IndexBytes.Entry("a"), IndexBytes.Entry("b")]
        let zero32 =
            IndexBytes.body(version: 2, entries: entries, hashSize: 32)
            + [UInt8](repeating: 0, count: 32)
        var seen: [String] = []
        #expect(GitIndexReader.scanChecked(zero32) { seen.append($0.path) } == nil)
        #expect(seen == [".env", "a", "b"])

        var damaged = IndexBytes.index(version: 2, entries)
        damaged[20] ^= 1
        var none = 0
        #expect(
            GitIndexReader.scanChecked(damaged) { _ in none += 1 }?.contains("checksum") == true)
        #expect(none == 0)
    }

    @Test func extensionsAreSkippedButSplitAndSparseAreNotListed() {
        let entries = [IndexBytes.Entry(".env")]
        let tree = IndexBytes.index(version: 2, entries, extensions: [("TREE", [1, 2, 3])])
        #expect(paths(GitIndexReader.parse(tree)) == [".env"])

        let link = IndexBytes.index(
            version: 2, entries, extensions: [("link", [UInt8](repeating: 0, count: 20))])
        #expect(reason(GitIndexReader.parse(link))?.contains("split index") == true)

        let sdir = IndexBytes.index(version: 3, entries, extensions: [("sdir", [])])
        #expect(reason(GitIndexReader.parse(sdir))?.contains("sparse index") == true)

        let folder = IndexBytes.index(version: 3, [IndexBytes.Entry("app/", mode: 0o040000)])
        #expect(reason(GitIndexReader.parse(folder))?.contains("sparse index") == true)

        let unknown = IndexBytes.index(version: 2, entries, extensions: [("zzzz", [])])
        #expect(reason(GitIndexReader.parse(unknown)) != nil)

        let overlong = IndexBytes.seal(
            IndexBytes.body(version: 2, entries: entries) + Array("TREE".utf8)
                + IndexBytes.be32(1000))
        #expect(reason(GitIndexReader.parse(overlong)) != nil)
    }

    @Test func truncatedAtEveryLengthIsNotListed() {
        for version: UInt32 in [2, 3, 4] {
            let full = IndexBytes.index(version: version, IndexBytes.sample)
            for length in 0..<full.count {
                let cut = Array(full[..<length])
                #expect(reason(GitIndexReader.parse(cut)) != nil, "v\(version) length \(length)")
                #expect(
                    reason(GitIndexReader.parseUnchecked(cut, hashSize: 20)) != nil,
                    "v\(version) length \(length)")
                // Cut and sealed again, so the checksum holds and the parser itself must refuse.
                let resealed = IndexBytes.seal(Array(full[..<min(length, full.count - 20)]))
                if length < full.count - 20 {
                    #expect(reason(GitIndexReader.parse(resealed)) != nil, "v\(version) \(length)")
                }
            }
        }
    }

    @Test func wrongSignatureAndVersion() {
        var bytes = IndexBytes.body(version: 2, entries: [IndexBytes.Entry("a")])
        bytes[0] = UInt8(ascii: "X")
        #expect(reason(GitIndexReader.parse(IndexBytes.seal(bytes)))?.contains("DIRC") == true)
        for version: UInt32 in [0, 1, 5, 0xFFFF_FFFF] {
            let wrong = IndexBytes.index(version: version, [IndexBytes.Entry("a")])
            #expect(reason(GitIndexReader.parse(wrong))?.contains("version") == true)
        }
    }

    @Test func entryCountLargerThanTheData() {
        let bytes = IndexBytes.seal(
            IndexBytes.body(version: 2, entries: [IndexBytes.Entry("a")], count: 1000))
        #expect(reason(GitIndexReader.parse(bytes))?.contains("more entries than it holds") == true)
        let huge = IndexBytes.seal(
            IndexBytes.body(version: 2, entries: [IndexBytes.Entry("a")], count: 0xFFFF_FFFF))
        #expect(reason(GitIndexReader.parse(huge))?.contains("more than 2000000") == true)
    }

    @Test func nameWithoutTerminator() {
        // One entry whose name runs to the checksum with no zero byte.
        var body = IndexBytes.body(version: 2, entries: [IndexBytes.Entry("abcdef")])
        body.removeLast(body.count - (12 + 62 + 6))
        body += Array("ghijklmnop".utf8)
        #expect(reason(GitIndexReader.parse(IndexBytes.seal(body)))?.contains("terminator") == true)
        var v4 = IndexBytes.body(version: 4, entries: [IndexBytes.Entry("abcdef")])
        v4.removeLast()
        v4 += Array("ghij".utf8)
        #expect(reason(GitIndexReader.parse(IndexBytes.seal(v4)))?.contains("terminator") == true)
    }

    @Test func nameOverTheLimit() {
        let long = String(repeating: "a", count: GitIndexReader.maxNameBytes + 1)
        let v2 = IndexBytes.index(version: 2, [IndexBytes.Entry(long)])
        #expect(reason(GitIndexReader.parse(v2))?.contains("longer than 4096") == true)
        let atLimit = String(repeating: "a", count: GitIndexReader.maxNameBytes)
        #expect(
            paths(GitIndexReader.parse(IndexBytes.index(version: 2, [IndexBytes.Entry(atLimit)])))
                == [atLimit])
        // Version 4: two short suffixes that expand past the limit.
        let first = String(repeating: "b", count: 4000)
        let second = first + String(repeating: "c", count: 200)
        let v4 = IndexBytes.index(version: 4, [IndexBytes.Entry(first), IndexBytes.Entry(second)])
        #expect(reason(GitIndexReader.parse(v4))?.contains("longer than 4096") == true)
    }

    @Test func lengthFieldMustMatchTheName() {
        var body = IndexBytes.body(version: 2, entries: [IndexBytes.Entry("abc")])
        body[12 + 61] = 2  // the low byte of the flags
        #expect(reason(GitIndexReader.parse(IndexBytes.seal(body)))?.contains("length") == true)
    }

    @Test func nonUTF8NamesAreReplacedNotDropped() {
        let entry = IndexBytes.Entry(bytes: Array(".env.".utf8) + [0xFF])
        let parsed = paths(GitIndexReader.parse(IndexBytes.index(version: 2, [entry])))
        #expect(parsed == [".env.\u{FFFD}"])
    }

    /// 2,000 random mutations of valid indexes, resealed so the checksum holds and the parser
    /// itself is exercised. Nothing may crash (an out-of-bounds index traps in Swift), and a
    /// result that is listed must keep to the limits.
    @Test func randomMutationsNeverCrash() {
        var rng = SplitMix64(state: 0xA51A_7)
        let seeds = [2, 3, 4].map { version in
            IndexBytes.body(
                version: UInt32(version), entries: IndexBytes.sample,
                extensions: [("TREE", [0, 1])])
        }
        for round in 0..<2000 {
            var bytes = seeds[round % seeds.count]
            for _ in 0..<Int.random(in: 1...6, using: &rng) {
                switch Int.random(in: 0..<5, using: &rng) {
                case 0, 1:
                    let at = Int.random(in: 0..<bytes.count, using: &rng)
                    bytes[at] = UInt8.random(in: 0...255, using: &rng)
                case 2:
                    let at = Int.random(in: 0..<bytes.count, using: &rng)
                    bytes[at] = [0x00, 0x7F, 0x80, 0xFF][Int.random(in: 0..<4, using: &rng)]
                case 3:
                    bytes.removeLast(Int.random(in: 0...min(16, bytes.count - 1), using: &rng))
                default:
                    let at = Int.random(in: 0...bytes.count, using: &rng)
                    bytes.insert(UInt8.random(in: 0...255, using: &rng), at: at)
                }
            }
            for result in [
                GitIndexReader.parse(IndexBytes.seal(bytes)),
                GitIndexReader.parse(IndexBytes.seal(bytes, hashSize: 32)),
                GitIndexReader.parseUnchecked(bytes, hashSize: 20),
                GitIndexReader.parseUnchecked(bytes, hashSize: 32),
            ] {
                if case .tracked(let entries) = result {
                    #expect(entries.count <= GitIndexReader.maxEntries)
                    #expect(entries.allSatisfy { !$0.path.isEmpty })
                }
            }
        }
    }
}
