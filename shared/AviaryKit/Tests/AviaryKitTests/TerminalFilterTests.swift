import Foundation
import Testing

@testable import AviaryKit

/// Tests of the terminal filter (spec 7.7, S-7, amendment B10). Negative tests first: what an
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

    static let table: [Row] = {
        func row(_ name: String, _ input: [UInt8], _ expected: [UInt8]) -> Row {
            Row(name: name, input: input, expected: expected)
        }
        let esc = Self.esc
        let st = Self.st
        let bel: [UInt8] = [0x07]
        let url = b("https://example.com/a?b=1;c")
        return [
            row("plain text", b("hello\r\n\t"), b("hello\r\n\t")),
            row(
                "utf-8 text", b("caf\u{E9} \u{201C}x\u{201D} \u{1F600}"),
                b("caf\u{E9} \u{201C}x\u{201D} \u{1F600}")),
            row(
                "colour", esc + b("[1;31mred") + esc + b("[0m"),
                esc + b("[1;31mred") + esc + b("[0m")),
            row("cursor", esc + b("[2;5H"), esc + b("[2;5H")),
            row(
                "private mode (paste, focus)", esc + b("[?2004h") + esc + b("[?1004l"),
                esc + b("[?2004h") + esc + b("[?1004l")),
            row("CSI with colon parameters", esc + b("[38:2::1:2:3m"), esc + b("[38:2::1:2:3m")),
            row("CSI intermediate", esc + b("[0 q"), esc + b("[0 q")),
            row("CSI 8-bit introducer is written 7-bit", [0x9B] + b("1m"), esc + b("[1m")),
            row("ESC c and ESC ( B", esc + b("c") + esc + b("(B"), esc + b("c") + esc + b("(B")),
            row("CSI 20 t dropped", b("a") + esc + b("[20t") + b("b"), b("ab")),
            row("CSI 21 t dropped", b("a") + esc + b("[21t") + b("b"), b("ab")),
            row("CSI 21 t with zeros and more", esc + b("[0021;1t"), []),
            row("CSI 20 t with prefix", esc + b("[?20t"), []),
            row("CSI 8-bit 21 t dropped", [0x9B] + b("21t"), []),
            row("CSI 22 t passes", esc + b("[22t"), esc + b("[22t")),
            row("CSI 2 0 t is not 20", esc + b("[2;0t"), esc + b("[2;0t")),
            row("OSC 0 BEL", esc + b("]0;title") + bel, esc + b("]0;title") + bel),
            row("OSC 2 ST", esc + b("]2;title") + st, esc + b("]2;title") + st),
            row(
                "OSC 1 8-bit introducer and ST", [0x9D] + b("1;icon") + [0x9C],
                esc + b("]1;icon") + st),
            row("OSC 52 dropped (BEL)", b("a") + esc + b("]52;c;ZWNobw==") + bel + b("b"), b("ab")),
            row("OSC 52 dropped (ST)", b("a") + esc + b("]52;c;?") + st + b("b"), b("ab")),
            row("OSC 1337 dropped", esc + b("]1337;File=inline=1:AAAA") + bel, []),
            row("OSC 7 dropped", esc + b("]7;file:///tmp") + bel, []),
            row("OSC 133 dropped", esc + b("]133;A") + st, []),
            row("OSC 633 dropped", esc + b("]633;A") + bel, []),
            row("OSC 10 dropped", esc + b("]10;?") + bel, []),
            row("OSC 00 dropped", esc + b("]00;t") + bel, []),
            row("OSC without a parameter dropped", esc + b("]0") + bel, []),
            row("DCS dropped", b("a") + esc + b("P1$qm") + st + b("b"), b("ab")),
            row("DCS 8-bit dropped", [0x90] + b("1$qm") + [0x9C] + b("b"), b("b")),
            row(
                "DCS is not ended by BEL", esc + b("Pxx") + bel + b("hidden") + st + b("shown"),
                b("shown")),
            row("APC dropped", esc + b("_Gi=1;AAAA") + st + b("b"), b("b")),
            row("PM dropped", esc + b("^secret") + st + b("b"), b("b")),
            row("SOS dropped", esc + b("Xsecret") + st + b("b"), b("b")),
            row(
                "OSC 8 https", esc + b("]8;;") + url + bel + b("x") + esc + b("]8;;") + bel,
                esc + b("]8;;") + url + bel + b("x") + esc + b("]8;;") + bel),
            row(
                "OSC 8 HTTP upper case", esc + b("]8;;HTTP://a.b") + st,
                esc + b("]8;;HTTP://a.b") + st),
            row(
                "OSC 8 id parameter", esc + b("]8;id=a-1;http://a.b") + bel,
                esc + b("]8;id=a-1;http://a.b") + bel),
            row("OSC 8 javascript dropped", esc + b("]8;;javascript:alert(1)") + bel, []),
            row("OSC 8 file dropped", esc + b("]8;;file:///etc/passwd") + bel, []),
            row(
                "OSC 8 other scheme dropped",
                esc + b("]8;;ssh://h") + bel + esc + b("]8;;ftp://h") + bel, []),
            row(
                "OSC 8 scheme prefix trick dropped",
                esc + b("]8;;httpx://a") + bel + esc + b("]8;;http:/a") + bel, []),
            row("OSC 8 empty host dropped", esc + b("]8;;https://") + bel, []),
            row("OSC 8 parameters dropped", esc + b("]8;foo=bar;https://a.b") + bel, []),
            row("OSC 8 id with odd characters dropped", esc + b("]8;id=a b;https://a.b") + bel, []),
            row("OSC 8 target with a control dropped", esc + b("]8;;https://a.b/\u{1}x") + bel, []),
            row("OSC 8 target with a space dropped", esc + b("]8;;https://a.b/ x") + bel, []),
            row("OSC 8 target with non-ASCII dropped", esc + b("]8;;https://a.b/\u{E9}") + bel, []),
            row("OSC 8 without a target field dropped", esc + b("]8;id=a") + bel, []),
            row(
                "title control characters removed",
                esc + b("]0;a\u{1}b\u{7F}c\n\u{85}d\u{202E}e") + bel, esc + b("]0;abcde") + bel),
            row(
                "title keeps UTF-8", esc + b("]2;caf\u{E9} \u{1F600}") + bel,
                esc + b("]2;caf\u{E9} \u{1F600}") + bel),
            row(
                "title with invalid UTF-8 is still valid",
                esc + b("]2;a") + [0xFF, 0xA0] + b("b") + bel,
                esc + b("]2;a\u{FFFD}\u{FFFD}b") + bel),
            row("CAN aborts a CSI", esc + b("[2") + [0x18] + b("0t"), b("0t")),
            row("SUB aborts a CSI", esc + b("[2") + [0x1A] + b("0t"), b("0t")),
            row("CAN aborts an OSC", esc + b("]52;c;x") + [0x18] + b("text"), b("text")),
            row("SUB aborts a DCS", esc + b("Pabc") + [0x1A] + b("text"), b("text")),
            row(
                "ESC inside an OSC starts a new sequence", esc + b("]52;c;x") + esc + b("[1mtext"),
                esc + b("[1mtext")),
            row(
                "ESC inside a DCS starts a new sequence", esc + b("Pabc") + esc + b("[1mtext"),
                esc + b("[1mtext")),
            row("OSC inside OSC", esc + b("]0;a") + esc + b("]52;c;x") + bel + b("z"), b("z")),
            row("introducer inside CSI", esc + b("[1") + esc + b("]52;x") + bel + b("z"), b("z")),
            row(
                "C1 introducer inside OSC abandons it",
                esc + b("]0;a") + [0x9D] + b("52;x") + bel + b("z"), b("z")),
            row("newline inside CSI aborts it", esc + b("[2\n0t"), b("\n0t")),
            row("lone ST is dropped", esc + b("\\") + b("x"), b("x")),
            row("stray C1 bytes dropped", [0x84, 0x85, 0x8E, 0x8F, 0x9C] + b("x"), b("x")),
            row("C1 scalar dropped", [0xC2, 0x9B] + b("1m"), b("1m")),
            row(
                "C1 scalar OSC introducer dropped", [0xC2, 0x9D] + b("52;c;x") + [0x07],
                b("52;c;x") + [0x07]),
            row("UTF-8 with 0x9B inside passes", b("\u{201B}\u{2E5B}"), b("\u{201B}\u{2E5B}")),
            row(
                "UTF-8 with 0x9C 0x90 0x9D inside passes",
                [0xE2, 0x80, 0x9C, 0xE2, 0x80, 0x90, 0xE2, 0x80, 0x9D],
                [0xE2, 0x80, 0x9C, 0xE2, 0x80, 0x90, 0xE2, 0x80, 0x9D]),
            row(
                "truncated UTF-8 then C1 introducer", [0xE2, 0x82, 0x9B] + b("1m"),
                [0xE2, 0x82, 0x9B] + b("1m")),
            row("lead byte then 0x9B introducer", [0xE0, 0x9B] + b("1m"), esc + b("[1m")),
            row(
                "overlong and surrogate bytes dropped",
                [0xC0, 0x80, 0xED, 0xA0, 0x80, 0xFF] + b("x"), b("x")),
            row("unfinished UTF-8 at ESC", [0xE2, 0x82, 0x1B] + b("[1m"), esc + b("[1m")),
            row("ESC then 8-bit CSI", esc + [0x9B] + b("20t") + b("x"), b("x")),
            row(
                "ESC is not written alone to join later text", esc + [0x9B] + b("20t") + b("[20t"),
                b("[20t")),
            row("ESC then control drops the ESC", esc + b("\n[20t"), b("\n[20t")),
            row(
                "ESC intermediate then dropped CSI then final",
                esc + b("(") + [0x9B] + b("20t") + b("B"), b("B")),
            row(
                "ESC intermediate completes", esc + b("#8") + esc + b("(0"),
                esc + b("#8") + esc + b("(0")),
        ]
    }()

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
