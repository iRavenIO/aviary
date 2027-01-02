import Foundation
import Testing

@testable import AviaryKit

/// Tests of the terminal filter. Negative tests first: what an
/// adversarial program prints must not reach the terminal, however the bytes are cut up.
///
/// `AVIARY_PROPERTY_ITERATIONS` sets the number of random inputs (default 20,000) and
/// `AVIARY_PROPERTY_SEED` the first seed (decimal or `0x` hex). A failure names its seed.
@Suite struct TerminalFilterTests {
    static let esc: [UInt8] = [0x1B]
    static let st: [UInt8] = [0x1B, 0x5C]

    static func b(_ text: String) -> [UInt8] { Array(text.utf8) }

    /// One call over the whole input.
    static func whole(_ input: [UInt8]) -> [UInt8] {
        var filter = TerminalFilter()
        return filter.filter(input) + filter.finish()
    }

    /// One byte per call.
    static func bytewise(_ input: [UInt8]) -> [UInt8] {
        var filter = TerminalFilter()
        var result: [UInt8] = []
        for byte in input {
            result += filter.filter([byte])
            #expect(filter.heldByteCount <= TerminalFilter.maxHeld)
        }
        return result + filter.finish()
    }

    /// The result of the whole-input run, checked to equal the byte-by-byte run.
    static func run(_ input: [UInt8], sourceLocation: SourceLocation = #_sourceLocation) -> [UInt8]
    {
        let result = whole(input)
        #expect(
            bytewise(input) == result, "split at every byte differs", sourceLocation: sourceLocation
        )
        return result
    }

    static func text(_ input: [UInt8]) -> String { String(decoding: input, as: UTF8.self) }

    // MARK: Table

    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        let input: [UInt8]
        let expected: [UInt8]
        var testDescription: String { name }
    }

    /// The cases that the filter of the client of a cluster has too.
    static let table: [Row] = {
        struct Case: Decodable { let name, input, expected: String }
        let url = GeneratedTypesTests.repositoryRoot.appending(
            path: "tests/fixtures/terminal-filter/cases.json")
        guard let data = try? Data(contentsOf: url),
            let cases = try? JSONDecoder().decode([Case].self, from: data)
        else { return [] }
        return cases.map {
            Row(name: $0.name, input: bytes($0.input), expected: bytes($0.expected))
        }
    }()

    static func bytes(_ hex: String) -> [UInt8] {
        let digits = Array(hex.utf8).map { $0 > 0x39 ? $0 - 0x57 : $0 - 0x30 }
        return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
    }

    @Test func theCasesAreThere() { #expect(Self.table.count > 60) }

    @Test("table", arguments: table)
    func tableRow(_ row: Row) {
        #expect(Self.run(row.input) == row.expected, "\(row.name)")
    }

    // MARK: Hold-back limit

    @Test func unterminatedOSCOver4KiBIsDroppedAndHeldAtMost4KiB() {
        var filter = TerminalFilter()
        var result = filter.filter(Self.esc + Self.b("]52;c;"))
        for _ in 0..<10_000 {
            result += filter.filter([0x41])
            #expect(filter.heldByteCount <= TerminalFilter.maxHeld)
        }
        #expect(result.isEmpty)
        // The terminator of the dropped string is swallowed, and text after it passes.
        result += filter.filter(Self.b("tail") + [0x07] + Self.b("after"))
        result += filter.finish()
        #expect(result == Self.b("after"))
    }

    @Test func unterminatedOSCDoesNotSwallowTheNextSequenceAfterAbort() {
        var filter = TerminalFilter()
        var result = filter.filter(Self.esc + Self.b("]0;") + [UInt8](repeating: 0x61, count: 5000))
        result += filter.filter(Self.esc + Self.b("[1mok"))
        #expect(result == Self.esc + Self.b("[1mok"))
    }

    @Test func longTitleIsDroppedAtTheLimitAndCutAt256Below() {
        let long = Self.esc + Self.b("]0;") + [UInt8](repeating: 0x61, count: 5000) + [0x07]
        #expect(Self.run(long).isEmpty)
        let mid = Self.esc + Self.b("]0;") + [UInt8](repeating: 0x61, count: 3000) + [0x07]
        let got = Self.run(mid)
        #expect(got == Self.esc + Self.b("]0;") + [UInt8](repeating: 0x61, count: 256) + [0x07])
        let wide =
            Self.esc + Self.b("]2;") + Array(String(repeating: "\u{E9}", count: 300).utf8) + [0x07]
        let cut = Self.run(wide)
        #expect(
            cut == Self.esc + Self.b("]2;") + Array(String(repeating: "\u{E9}", count: 256).utf8)
                + [0x07])
    }

    @Test func sequencesThatChangeTheCodingAreDropped() {
        // ESC % @ would leave UTF-8, after which the bytes of a right double quote (E2 80 9D)
        // read as an 8-bit OSC. ESC SP G turns 8-bit controls on.
        let quoteOpen: [UInt8] = [0xE2, 0x80, 0x9D]
        let quoteClose: [UInt8] = [0xE2, 0x80, 0x9C]
        let attack =
            Self.esc + Self.b("%@") + quoteOpen + Self.b("52;c;aGk=") + quoteClose
        #expect(Self.run(attack) == quoteOpen + Self.b("52;c;aGk=") + quoteClose)
        #expect(Self.run(Self.esc + Self.b("%G") + Self.b("a")) == Self.b("a"))
        #expect(Self.run(Self.esc + Self.b(" G") + Self.b("a")) == Self.b("a"))
        #expect(Self.run(Self.esc + Self.b(" F") + Self.b("a")) == Self.b("a"))
        // Character set selection is not a coding change and still passes.
        #expect(Self.run(Self.esc + Self.b("(B")) == Self.esc + Self.b("(B"))
    }

    @Test func longCSIIsDropped() {
        let input =
            Self.esc + Self.b("[") + [UInt8](repeating: 0x31, count: 6000) + Self.b("m")
            + Self.b("x")
        #expect(Self.run(input) == Self.b("x"))
    }

    @Test func longDCSHoldsNothing() {
        var filter = TerminalFilter()
        _ = filter.filter(Self.esc + Self.b("P"))
        for _ in 0..<10_000 { _ = filter.filter([0x41]) }
        #expect(filter.heldByteCount <= 2)
    }

    @Test func finishDropsAnUnfinishedSequence() {
        var filter = TerminalFilter()
        var result = filter.filter(Self.esc + Self.b("]0;title"))
        #expect(result.isEmpty)
        result += filter.finish()
        #expect(result.isEmpty)
        #expect(filter.heldByteCount == 0)
        #expect(filter.filter(Self.b("ok")) == Self.b("ok"))
    }

    // MARK: Splits

    @Test func everyTwoWaySplitGivesTheSameOutput() {
        for row in Self.table {
            let expected = Self.whole(row.input)
            for cut in 0...row.input.count {
                var filter = TerminalFilter()
                var result = filter.filter(row.input[..<cut])
                result += filter.filter(row.input[cut...])
                result += filter.finish()
                #expect(result == expected, "\(row.name) cut at \(cut)")
            }
        }
    }

    // MARK: Property

    static var iterations: Int {
        guard let text = ProcessInfo.processInfo.environment["AVIARY_PROPERTY_ITERATIONS"],
            let n = Int(text), n > 0
        else { return 20_000 }
        return n
    }

    static var baseSeed: UInt64 {
        let fallback: UInt64 = 0x5EED_0014_0004
        guard let text = ProcessInfo.processInfo.environment["AVIARY_PROPERTY_SEED"] else {
            return fallback
        }
        if text.hasPrefix("0x") { return UInt64(text.dropFirst(2), radix: 16) ?? fallback }
        return UInt64(text) ?? fallback
    }

    struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    }

    static let fragments: [[UInt8]] = [
        b("hello"), b("\r\n"), b("\u{E9}\u{201C}\u{1F600}"),
        [0x1B], [0x1B, 0x5B], [0x1B, 0x5D], [0x1B, 0x50], [0x1B, 0x5F], [0x1B, 0x5E], [0x1B, 0x58],
        [0x1B, 0x5C], [0x9B], [0x9D], [0x90], [0x98], [0x9E], [0x9F], [0x9C], [0x07], [0x18],
        [0x1A],
        [0xC2, 0x9B], [0xE2, 0x80], [0xE2], [0xF0, 0x9F], [0xFF], [0xC0], [0xA0],
        b("20t"), b("21t"), b("[20t"), b("[21t"), b("1;2"), b("m"), b("H"), b("?2004h"),
        b("]52;c;eA=="), b("]1337;x"), b("]7;file:///"), b("]133;A"), b("]633;B"), b("]0;title"),
        b("]8;;https://a.b/"), b("]8;;javascript:x"), b("]8;;file:///x"), b("]8;id=q;http://a"),
        b("P1$q"), b("_Gx"), b("^pm"), b("Xsos"), b(";"), b("\u{1}\u{7F}"),
        [UInt8](repeating: 0x41, count: 4200),
    ]

    static func randomInput(_ g: inout Generator) -> [UInt8] {
        var input: [UInt8] = []
        for _ in 0..<(1 + g.below(14)) {
            if g.below(8) == 0 {
                input.append(UInt8(truncatingIfNeeded: g.next()))
            } else {
                input += fragments[g.below(fragments.count - (g.below(12) == 0 ? 0 : 1))]
            }
        }
        return input
    }

    /// Checks the output rules: valid UTF-8, no C1 scalar, and every ESC starts a kept sequence.
    static func audit(_ output: [UInt8]) -> String? {
        guard let decoded = String(validatingUTF8: output.map { CChar(bitPattern: $0) } + [0])
        else {
            if output.contains(0) { return nil }
            return "output is not valid UTF-8"
        }
        for scalar in decoded.unicodeScalars where scalar.value >= 0x80 && scalar.value <= 0x9F {
            return "output holds the C1 scalar \(scalar.value)"
        }
        var i = 0
        while i < output.count {
            defer { i += 1 }
            guard output[i] == 0x1B else { continue }
            guard i + 1 < output.count else { return "ESC at the end" }
            let next = output[i + 1]
            switch next {
            case 0x50, 0x5F, 0x5E, 0x58: return "dropped introducer ESC \(next)"
            case 0x5B:
                var j = i + 2
                while j < output.count, output[j] >= 0x20, output[j] <= 0x3F { j += 1 }
                guard j < output.count, output[j] >= 0x40, output[j] <= 0x7E else {
                    return "CSI not complete in output"
                }
                if output[j] == 0x74 {
                    let params = String(decoding: output[(i + 2)..<j], as: UTF8.self)
                    let first =
                        params.split(omittingEmptySubsequences: false) { $0 == ";" || $0 == ":" }
                        .first ?? ""
                    if let v = Int(first.filter { $0.isNumber }), v == 20 || v == 21 {
                        return "title report in output"
                    }
                }
            case 0x5D:
                var j = i + 2
                while j < output.count, output[j] != 0x07, output[j] != 0x1B { j += 1 }
                guard j < output.count else { return "OSC not terminated in output" }
                let body = String(decoding: output[(i + 2)..<j], as: UTF8.self)
                let ps = body.prefix { $0 != ";" }
                guard ["0", "1", "2", "8"].contains(String(ps)) else {
                    return "OSC \(ps) in output"
                }
                if ps == "8" {
                    let parts = body.split(
                        separator: ";", maxSplits: 2, omittingEmptySubsequences: false)
                    guard parts.count == 3 else { return "OSC 8 shape" }
                    let target = parts[2].lowercased()
                    if !(target.isEmpty || target.hasPrefix("http://")
                        || target.hasPrefix("https://"))
                    {
                        return "OSC 8 target \(target)"
                    }
                }
            default: break
            }
        }
        return nil
    }

    @Test func randomInputsAreChunkInvariantAndSafe() {
        let count = Self.iterations
        let seed = Self.baseSeed
        for n in 0..<count {
            let thisSeed = seed &+ UInt64(n)
            var g = Generator(state: thisSeed)
            let input = Self.randomInput(&g)
            let expected = Self.whole(input)
            if let problem = Self.audit(expected) {
                Issue.record(
                    "seed \(thisSeed): \(problem); output \(expected.map { String($0, radix: 16) })"
                )
                return
            }
            var filter = TerminalFilter()
            var result: [UInt8] = []
            var index = 0
            while index < input.count {
                let size = 1 + g.below(g.below(4) == 0 ? 300 : 7)
                let end = min(input.count, index + size)
                result += filter.filter(input[index..<end])
                if filter.heldByteCount > TerminalFilter.maxHeld {
                    Issue.record("seed \(thisSeed): held \(filter.heldByteCount) bytes")
                    return
                }
                index = end
            }
            result += filter.finish()
            if result != expected {
                Issue.record("seed \(thisSeed): chunked output differs from whole output")
                return
            }
        }
    }
}
