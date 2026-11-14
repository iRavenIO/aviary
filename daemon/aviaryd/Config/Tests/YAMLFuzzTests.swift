import AviaryKit
import Foundation
import Testing

@testable import AviaryConfig

/// Fuzz level of spec 17.1 for the YAML pass (plan task 26): every configuration fixture,
/// mutated byte by byte from a seed, must give either a document or diagnostics, never a crash,
/// a hang, or both at once, and every diagnostic must point inside the file.
///
/// `AVIARY_PROPERTY_ITERATIONS` sets the number of mutated files (default 500) and
/// `AVIARY_PROPERTY_SEED` the first seed (decimal or `0x` hex). A failure names its seed.
@Suite struct YAMLFuzzTests {
    static let defaultSeed: UInt64 = 0x5EED_0013_0007
    static let shardCount = 8
    static let shards = Array(0..<shardCount)

    static var iterations: Int {
        guard let text = ProcessInfo.processInfo.environment["AVIARY_PROPERTY_ITERATIONS"],
            let n = Int(text), n > 0
        else { return 500 }
        return n
    }

    static var baseSeed: UInt64 {
        guard let text = ProcessInfo.processInfo.environment["AVIARY_PROPERTY_SEED"] else {
            return defaultSeed
        }
        if text.hasPrefix("0x") { return UInt64(text.dropFirst(2), radix: 16) ?? defaultSeed }
        return UInt64(text) ?? defaultSeed
    }

    /// Every YAML and JSON fixture under `tests/fixtures/config/` (JSON is YAML 1.2 too).
    static let corpus: [[UInt8]] = {
        let root = MeaningPassTests.repositoryRoot.appendingPathComponent("tests/fixtures/config")
        let files =
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { ["yaml", "json"].contains($0.pathExtension) }
            .sorted { $0.path < $1.path } ?? []
        return files.compactMap { try? [UInt8](Data(contentsOf: $0)) }
    }()

    /// Bytes that matter to YAML, to UTF-8 and to the scan.
    static let interesting: [UInt8] =
        Array(" \t\n\r:-?,[]{}#&*!|>'\"%@`~.0123456789eExo+".utf8)
        + [0x00, 0x07, 0x80, 0xBF, 0xC3, 0xE2, 0xED, 0xEF, 0xF0, 0xFF]

    static func mutate(_ input: [UInt8], _ rng: inout SeededGenerator) -> [UInt8] {
        var bytes = input
        for _ in 0..<Int.random(in: 1...8, using: &rng) {
            let position = bytes.isEmpty ? 0 : Int.random(in: 0..<bytes.count, using: &rng)
            switch Int.random(in: 0..<7, using: &rng) {
            case 0 where !bytes.isEmpty:
                bytes[position] = rng.pick(interesting)
            case 1:
                bytes.insert(rng.pick(interesting), at: position)
            case 2 where !bytes.isEmpty:
                let end = min(bytes.count, position + Int.random(in: 1...40, using: &rng))
                bytes.removeSubrange(position..<end)
            case 3 where !bytes.isEmpty:
                // Repeat a slice, which makes duplicate keys and deeper nesting.
                let end = min(bytes.count, position + Int.random(in: 1...80, using: &rng))
                bytes.insert(contentsOf: bytes[position..<end], at: position)
            case 4:
                bytes = Array(bytes.prefix(position))
            case 5 where !bytes.isEmpty:
                bytes[position] ^= UInt8(1 << Int.random(in: 0..<8, using: &rng))
            default:
                let snippets = ["&a ", "*a", "!x ", "!!int ", "<<: ", "? ", "- ", "[", "{", "|\n"]
                bytes.insert(contentsOf: Array(rng.pick(snippets).utf8), at: position)
            }
        }
        return bytes
    }

    /// What is wrong with the outcome for `bytes`, or `nil`.
    static func problem(_ bytes: [UInt8]) -> String? {
        let url = URL(fileURLWithPath: "/fuzz/config.yaml")
        let outcome = YAMLPass.run(Data(bytes), fileURL: url)
        switch outcome {
        case .document(let document):
            if document.root.mark.file != url.path { return "root mark names another file" }
        case .invalid(let diagnostics):
            if diagnostics.isEmpty { return "invalid with no diagnostics" }
            let lines = bytes.filter { $0 == 0x0A || $0 == 0x0D }.count + 1
            for d in diagnostics {
                if d.filePath != url.path { return "diagnostic for another file: \(d.render())" }
                if d.line < 1 || d.column < 1 || d.line > lines + 1 || d.problem.isEmpty {
                    return "diagnostic outside the file: \(d.render())"
                }
            }
        }
        do {
            _ = try YamsParser().parse(Data(bytes), fileURL: url)
            if outcome.document == nil { return "the parser returned a document the pass refused" }
        } catch let error as AviaryError {
            if error.code != .configInvalid || error.diagnostics != outcome.diagnostics {
                return "the parser threw \(error)"
            }
        } catch {
            return "the parser threw a foreign error \(error)"
        }
        return nil
    }

    @Test func corpusIsFound() {
        #expect(Self.corpus.count >= 30)
    }

    @Test(arguments: shards) func mutatedFixtures(shard: Int) {
        guard !Self.corpus.isEmpty else { return }
        for i in stride(from: shard, to: Self.iterations, by: Self.shardCount) {
            let seed = Self.baseSeed &+ UInt64(i)
            var rng = SeededGenerator(seed: seed)
            let bytes = Self.mutate(rng.pick(Self.corpus), &rng)
            let start = Date()
            if let problem = Self.problem(bytes) {
                Issue.record(
                    """
                    seed \(seed): \(problem); rerun with AVIARY_PROPERTY_SEED=\(seed) \
                    AVIARY_PROPERTY_ITERATIONS=1
                    input: \(String(decoding: bytes, as: UTF8.self).debugDescription)
                    """)
                return
            }
            let seconds = Date().timeIntervalSince(start)
            if seconds > 2 {
                Issue.record("seed \(seed): took \(seconds) s")
                return
            }
        }
    }
}
