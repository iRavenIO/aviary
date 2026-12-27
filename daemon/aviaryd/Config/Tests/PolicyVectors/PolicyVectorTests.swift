import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// The vectors of a policy: `tests/fixtures/policy-vectors/` (`docs/policy-contract.md`).
enum PolicyVectors {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let folder = root.appendingPathComponent("tests/fixtures/policy-vectors")
    /// Where a run that finds a difference puts what the code writes now.
    static let scratch = root.appendingPathComponent(".build/policy-vectors")

    /// `make vectors-write` sets it: the vectors are written in place of being compared.
    static var writes: Bool { ProcessInfo.processInfo.environment["AVIARY_WRITE_VECTORS"] == "1" }

    struct Group {
        var file: String
        var cases: [PolicyVector]
        var answer: ([String: JSONValue]) throws -> JSONValue

        /// The cases whose answer is not the one written by hand.
        func faults() -> [String] {
            cases.compactMap { item in
                do {
                    let given = try answer(item.input)
                    if given == item.answer { return nil }
                    let texts = try [item.answer, given].map { try CanonicalJSON.string($0) }
                    return "\(file) \(item.name): must be \(texts[0]) and is \(texts[1])"
                } catch { return "\(file) \(item.name): \(error)" }
            }
        }
    }

    static func groups() throws -> [Group] {
        [
            Group(
                file: "documents.json", cases: try DocumentVectors.cases(),
                answer: PolicyAnswers.document),
            Group(file: "fold.json", cases: try FoldVectors.cases(), answer: PolicyAnswers.fold),
            Group(file: "locks.json", cases: try FoldVectors.locks(), answer: PolicyAnswers.lock),
            Group(file: "gate.json", cases: try GateVectors.cases(), answer: PolicyAnswers.gate),
            Group(file: "places.json", cases: try KeyVectors.places(), answer: KeyVectors.place),
            Group(
                file: "patterns.json", cases: FoldVectors.patterns(), answer: PolicyAnswers.pattern),
        ]
    }

    /// Every file of the folder but the README, and the contract with its table, by the path from
    /// the root.
    static func generate() throws -> [String: Data] {
        var files: [String: Data] = [:]
        for group in try groups() {
            files["tests/fixtures/policy-vectors/" + group.file] = try VectorJSON.file([
                "cases": .array(group.cases.map(\.json))
            ])
        }
        files["tests/fixtures/policy-vectors/keys.json"] = try VectorJSON.file([
            "keys": .array(KeyVectors.keys().map(KeyVectors.json))
        ])
        let contract = "docs/policy-contract.md"
        let text = try String(contentsOf: root.appendingPathComponent(contract), encoding: .utf8)
        files[contract] = Data(try KeyVectors.contract(text).utf8)
        return files
    }
}

@Suite struct PolicyVectorTests {
    /// An answer of the code that differs from the one written by hand fails here, and nothing
    /// is written.
    @Test func theCodeStillWritesTheVectors() throws {
        let groups = try PolicyVectors.groups()
        for group in groups {
            #expect(Set(group.cases.map(\.name)).count == group.cases.count, "\(group.file)")
        }
        let faults = groups.flatMap { $0.faults() }
        #expect(faults.isEmpty, "\(faults.joined(separator: "\n"))")
        guard faults.isEmpty else { return }
        let files = try PolicyVectors.generate()
        let manager = FileManager.default
        if !PolicyVectors.writes { try? manager.removeItem(at: PolicyVectors.scratch) }
        for (path, data) in files.sorted(by: { $0.key < $1.key }) {
            let place = PolicyVectors.root.appendingPathComponent(path)
            if PolicyVectors.writes {
                try data.write(to: place)
                continue
            }
            guard (try? Data(contentsOf: place)) != data else { continue }
            let new = PolicyVectors.scratch.appendingPathComponent(place.lastPathComponent)
            try manager.createDirectory(
                at: PolicyVectors.scratch, withIntermediateDirectories: true)
            try data.write(to: new)
            Issue.record(
                "\(path) is not what the code writes; see \(new.path), then make vectors-write")
        }
        let there = try manager.contentsOfDirectory(atPath: PolicyVectors.folder.path)
            // The orders are written by hand (`PolicyOrderTests`).
            .filter { $0.hasSuffix(".json") && $0 != "orders.json" }
        #expect(Set(there.map { "tests/fixtures/policy-vectors/" + $0 }).isSubset(of: files.keys))
    }

    /// The files alone hold what a program needs to give the same answers. The strict reader of the
    /// log is not used: it refuses null, which is a value of a policy.
    @Test func theFilesAnswerFromTheirOwnContent() throws {
        for group in try PolicyVectors.groups() {
            let data = try Data(contentsOf: PolicyVectors.folder.appendingPathComponent(group.file))
            let file = try VectorJSON.read(data)
            let cases = try #require(file.members?["cases"]?.elements)
            #expect(cases.count == group.cases.count, "\(group.file)")
            var read = group
            read.cases = try cases.map { try PolicyVector($0) }
            let faults = read.faults()
            #expect(faults.isEmpty, "\(faults.joined(separator: "\n"))")
        }
    }
}
