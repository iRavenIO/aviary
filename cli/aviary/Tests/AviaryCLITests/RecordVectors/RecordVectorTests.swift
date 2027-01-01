import Foundation
import Testing

@testable import AviaryKit
@testable import aviary

/// The vectors of the log: `tests/fixtures/record-vectors/` (record contract, section 16).
enum RecordVectors {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let folder = root.appendingPathComponent("tests/fixtures/record-vectors")
    /// Where a run that finds a difference puts what the code writes now.
    static let scratch = root.appendingPathComponent(".build/record-vectors")

    /// `make vectors-write` sets it: the vectors are written in place of being compared.
    static var writes: Bool { ProcessInfo.processInfo.environment["AVIARY_WRITE_VECTORS"] == "1" }

    static func data(_ path: String) throws -> Data {
        try Data(contentsOf: folder.appendingPathComponent(path).standardizedFileURL)
    }

    static func members(_ path: String) throws -> [String: JSONValue] {
        try #require(try CanonicalJSON.parseStrict(data(path)).members)
    }

    static func pairs() throws -> [VectorKeys] {
        [try VectorKeys("base"), try VectorKeys("other")]
    }

    /// The kept signatures; none when the file is not there yet.
    static func signatures() throws -> [SignatureBook.Entry] {
        guard let data = try? data("signatures.json") else { return [] }
        let list = try CanonicalJSON.parseStrict(data).members?["signatures"]?.elements ?? []
        return try list.map { try #require(SignatureBook.Entry($0)) }
    }

    struct Generated {
        var files: [String: Data]
        var cases: [VectorCase]
        var signaturesMade: Int
    }

    /// Every file of the folder but the README, by its path.
    static func generate(kept: [SignatureBook.Entry]) async throws -> Generated {
        let pairs = try pairs()
        let book = SignatureBook(kept: kept, signers: pairs)
        let world = try await VectorWorld(book: book, keys: pairs[0], otherKeys: pairs[1])
        let groups = [
            try await world.recordGroup(), try world.actorGroup(), try world.chainGroup(),
            try world.markerGroup(), try world.sealGroup(), try await world.installLogGroup(),
            try world.exportGroup(),
        ]
        var files: [String: Data] = [
            "canonical.json": try VectorCanonical.file(), "envelope.json": try world.envelope(),
            "test-keys.json": try VectorJSON.file(["keys": .array(pairs.map(\.json))]),
        ]
        for group in groups { files.merge(try group.complete()) { _, new in new } }
        files["signatures.json"] = try VectorJSON.file([
            "signatures": .array(book.entries.map(\.json))
        ])
        return Generated(files: files, cases: groups.flatMap(\.cases), signaturesMade: book.made)
    }

    /// The files that are there, by path, without the README.
    static func present() throws -> Set<String> {
        let all = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        return Set(all.filter { $0.contains(".json") })
    }

    static func put(_ files: [String: Data], in target: URL) throws {
        for (path, data) in files {
            let url = target.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }
}

/// The Swift code and the vectors agree in both directions: the code still writes every file, and
/// it gives the expected answer for every file as it stands on the disk. `make vectors` runs this
/// suite, `make vectors-write` writes the files again.
@Suite(.serialized) struct RecordVectorTests {
    /// What the code writes is on the disk, byte for byte, and nothing else is there. Signatures
    /// are random, so they are taken from `signatures.json`; one that is not there, or that no
    /// longer verifies, is made new, and then the files differ.
    @Test func theCodeStillWritesTheVectors() async throws {
        let made = try await RecordVectors.generate(kept: try RecordVectors.signatures())
        // A wrong answer is never written: the expectation comes from the contract.
        var right = true
        for item in made.cases {
            let data = try made.files[item.file] ?? RecordVectors.data(item.file)
            let answer = try item.answered(data)
            #expect(answer == item, "\(item.file) \(item.name)")
            right = right && answer == item
        }
        guard right else { return }
        if RecordVectors.writes {
            try RecordVectors.put(made.files, in: RecordVectors.folder)
            for path in try RecordVectors.present().subtracting(made.files.keys) {
                Issue.record("\(path) is no vector any more: remove it by hand")
            }
            return
        }
        var differ: [String: Data] = [:]
        for (path, data) in made.files where (try? RecordVectors.data(path)) != data {
            differ[path] = data
        }
        // Only this test writes there; what an earlier run left would mislead.
        try? FileManager.default.removeItem(at: RecordVectors.scratch)
        try RecordVectors.put(differ, in: RecordVectors.scratch)
        #expect(
            differ.isEmpty,
            """
            \(differ.keys.sorted().joined(separator: ", ")): not what the code writes; that is in \
            .build/record-vectors. When the change is right, run make vectors-write
            """)
        #expect(try RecordVectors.present().subtracting(made.files.keys) == [])
        #expect(made.signaturesMade == 0, "signatures.json lacks a signature")
    }

    /// The honest file is what `aviary run export` writes.
    @Test func theBaseIsAnExportOfTheProduct() async throws {
        let pairs = try RecordVectors.pairs()
        let book = SignatureBook(kept: try RecordVectors.signatures(), signers: pairs)
        let world = try await VectorWorld(book: book, keys: pairs[0], otherKeys: pairs[1])
        let file = try world.base.file()
        #expect(
            try world.exported(world.base, entries: world.keyEntries + world.base.entries) == file)
        #expect(try RecordVectors.data("chain/base.jsonl") == file)
        // The functions that build a changed log give the honest one when nothing is changed.
        #expect(try world.rebuilt([:]).file() == file)
    }

    @Test(arguments: ["actor", "chain", "markers", "seals", "install-log", "exports", "records"])
    func theVerifierGivesTheExpectedAnswer(group: String) throws {
        let list = try #require(try RecordVectors.members("\(group)/cases.json")["cases"]?.elements)
        #expect(!list.isEmpty)
        for json in list {
            let item = try #require(VectorCase(json))
            #expect(try item.answered(RecordVectors.data(item.file)) == item, "\(item.name)")
        }
    }

    /// The files that the Go code writes: what a runtime reports of itself, and logs of a service, whose schema this
    /// verifier does not know. `older.json` has the answers of a reader without that schema.
    @Test func theVectorsOfTheGoCode() throws {
        let folder = RecordVectors.root.appendingPathComponent("tests/fixtures/record-vectors-go")
        let data = try Data(contentsOf: folder.appendingPathComponent("older.json"))
        let list = try #require(
            try CanonicalJSON.parseStrict(data).members?["cases"]?.elements)
        #expect(!list.isEmpty)
        for json in list {
            let item = try #require(VectorCase(json))
            let file = try Data(contentsOf: folder.appendingPathComponent(item.file))
            #expect(try item.answered(file) == item, "\(item.name)")
        }
    }

    @Test func theSignaturesVerify() throws {
        let pairs = try RecordVectors.pairs()
        let entries = try RecordVectors.signatures()
        #expect(!entries.isEmpty)
        for entry in entries {
            #expect(entry.isValid(pairs), "\(entry.alg) over \(entry.message)")
        }
    }

    @Test func theCanonicalFormAndTheHash() throws {
        let file = try RecordVectors.members("canonical.json")
        for item in try #require(file["read"]?.elements) {
            let m = try #require(item.members)
            let name = m["name"]?.text ?? ""
            let hex = Array(try #require(m["input_hex"]?.text))
            let input = Data(
                stride(from: 0, to: hex.count, by: 2).compactMap {
                    UInt8(String(hex[$0..<($0 + 2)]), radix: 16)
                })
            let read = try? CanonicalJSON.parseStrict(input)
            #expect((read != nil) == (m["accepted"] == .bool(true)), "\(name)")
            if let read {
                let canonical = Data(try #require(m["canonical"]?.text).utf8)
                #expect(try CanonicalJSON.encodeStrict(read) == canonical, "\(name)")
                #expect(try CanonicalJSON.parseStrict(canonical) == read, "\(name)")
            }
        }
        for item in try #require(file["write"]?.elements) {
            var value: [String: JSONValue] = [:]
            for member in try #require(item.members?["members"]?.elements) {
                value[try #require(member.members?["name"]?.text)] = member.members?["value"]
            }
            let canonical = try #require(item.members?["canonical"]?.text)
            #expect(try CanonicalJSON.encode(.object(value)) == Data(canonical.utf8))
        }
        for item in try #require(file["hash"]?.elements) {
            let bytes = Data(try #require(item.members?["bytes"]?.text).utf8)
            #expect(CanonicalEvent.hash(bytes) == item.members?["hash"]?.text)
            #expect(CanonicalEvent.hash(bytes) != item.members?["not_the_hash"]?.text)
        }
    }

    /// Each record has its hash, the members that its case names out of those of section 4.2, and
    /// its place in the export file of its run.
    @Test func theRecordsAreTheOnesTheCasesName() throws {
        let file = try RecordVectors.members("records/records.json")
        var kinds = Set<String>()
        for item in try #require(file["records"]?.elements) {
            let m = try #require(item.members)
            let name = m["name"]?.text ?? ""
            let bytes = Data(try #require(m["record"]?.text).utf8)
            let record = try #require(CanonicalEvent.members(of: bytes), "\(name)")
            #expect(m["hash"]?.text == CanonicalEvent.hash(bytes), "\(name)")
            #expect(m["bytes"]?.whole == Int64(bytes.count), "\(name)")
            let moved = VectorWorld.movable.intersection(record.keys).sorted()
            #expect(m["moved"]?.elements?.compactMap(\.text) == moved, "\(name)")
            if name == "bytes-32768" { #expect(bytes.count == CanonicalEvent.maxBytes) }
            let export = try RecordVectors.data(try #require(m["file"]?.text))
            let lines = export.split(separator: 0x0A)
            #expect(Data(lines[Int(try #require(record["seq"]?.whole))]) == bytes, "\(name)")
            kinds.insert(record["kind"]?.text ?? "")
        }
        #expect(kinds == Set(EventKind.allCases.map(\.rawValue)))
    }
}
