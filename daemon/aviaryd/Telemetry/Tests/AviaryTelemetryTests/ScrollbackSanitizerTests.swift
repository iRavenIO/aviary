import Foundation
import Testing

@testable import AviaryTelemetry

@Suite struct ScrollbackSanitizerTests {
    private func clean(_ text: String) -> String {
        var sanitizer = ScrollbackSanitizer()
        return String(decoding: sanitizer.process(Array(text.utf8)), as: UTF8.self)
    }

    /// The text cut into chunks of `size` bytes, fed one after another.
    private func cleanSplit(_ text: String, every size: Int) -> String {
        var sanitizer = ScrollbackSanitizer()
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let end = min(index + size, bytes.count)
            out += sanitizer.process(Array(bytes[index..<end]))
            index = end
        }
        return String(decoding: out, as: UTF8.self)
    }

    static let queries = [
        "\u{1B}[c", "\u{1B}[0c", "\u{1B}[>c", "\u{1B}[>0c", "\u{1B}[=c",
        "\u{1B}[5n", "\u{1B}[6n", "\u{1B}[?6n", "\u{1B}[?15n", "\u{1B}[?996n",
        "\u{1B}[11t", "\u{1B}[14t", "\u{1B}[18t", "\u{1B}[20t", "\u{1B}[21t",
        "\u{1B}[?u", "\u{1B}[>q", "\u{1B}[>0q", "\u{1B}[?25$p", "\u{1B}[4$p",
        "\u{1B}[?1;1;4S", "\u{1B}[1;1;1;1;1;1*y", "\u{1B}[1$w", "\u{1B}[1x",
        "\u{1B}Z", "\u{05}",
        "\u{1B}P$qm\u{1B}\\", "\u{1B}P$q\"p\u{1B}\\", "\u{1B}P+q544e\u{1B}\\",
        "\u{1B}]52;c;?\u{7}", "\u{1B}]52;c;SGVsbG8=\u{7}", "\u{1B}]52;p;SGk=\u{1B}\\",
        "\u{1B}]10;?\u{7}", "\u{1B}]11;?\u{1B}\\", "\u{1B}]12;?\u{7}", "\u{1B}]4;1;?\u{7}",
        "\u{1B}]4;1;rgb:00/00/00;2;?\u{7}",
        "\u{1B}_Gi=1,a=q;\u{1B}\\", "\u{1B}^note\u{1B}\\", "\u{1B}Xnote\u{1B}\\",
        // A C1 control written in UTF-8.
        "\u{9B}c", "\u{9B}6n", "\u{9D}52;c;?\u{7}",
    ]

    @Test(arguments: ScrollbackSanitizerTests.queries)
    func aQueryIsRemoved(query: String) {
        #expect(clean("a" + query + "b") == "ab")
    }

    @Test(arguments: ScrollbackSanitizerTests.queries)
    func aQuerySplitAtEveryChunkEdgeIsRemoved(query: String) {
        for size in 1...4 {
            #expect(cleanSplit("a" + query + "b", every: size) == "ab", "chunk \(size)")
        }
    }

    @Test func textAndHarmlessSequencesPassUnchanged() {
        let text =
            "hello \u{1B}[1;31mred\u{1B}[0m \u{1B}[2J\u{1B}[H\u{1B}[?25l\u{1B}[?2004h"
            + "\u{1B}]0;title\u{7}\u{1B}]8;;https://example.com\u{1B}\\link\u{1B}]8;;\u{1B}\\"
            + "\u{1B}(B\u{1B}[3 q\u{1B}[>4;2m\u{1B}[!p \u{1B}[22;2t-nope \u{1B}c\r\n\t"
            + "caf\u{E9} \u{4E16}\u{754C} \u{1F600}\u{1B}P1;1q#0;2;0;0;0~-\u{1B}\\"
        // `22;2 t` is a window operation and is dropped with the other `t` sequences.
        let expected = text.replacingOccurrences(of: "\u{1B}[22;2t", with: "")
        #expect(clean(text) == expected)
        #expect(cleanSplit(text, every: 1) == expected)
        #expect(cleanSplit(text, every: 3) == expected)
    }

    @Test func aControlInsideASequenceDoesNotHideAQuery() {
        #expect(clean("a\u{1B}[\n6nb") == "a\nb")
        #expect(clean("a\u{1B}\n[cb") == "a\nb")
        #expect(clean("a\u{1B}[6\u{0B}nb") == "a\u{0B}b")
    }

    @Test func aNewEscapeEndsAnUnfinishedSequenceAndItsQueryIsStillSeen() {
        #expect(clean("a\u{1B}[12\u{1B}[6nb") == "ab")
        #expect(clean("a\u{1B}]0;title\u{1B}[cb") == "ab")
        // A DCS that is not a query is passed up to the escape that ends it.
        #expect(clean("a\u{1B}P1q\u{1B}[cb") == "a\u{1B}P1qb")
    }

    @Test func anOverlongSequenceIsDroppedNotPassed() {
        let long = String(repeating: "1;", count: 200)
        #expect(clean("a\u{1B}[\(long)6nb") == "ab")
        #expect(clean("a\u{1B}[\(long)mb") == "ab")
        // A query hidden behind a long junk field of an OSC.
        let junk = String(repeating: "z", count: ScrollbackSanitizer.oscLimit + 10)
        #expect(clean("a\u{1B}]4;1;\(junk);2;?\u{7}b") == "ab")
        #expect(cleanSplit("a\u{1B}]4;1;\(junk);2;?\u{7}b", every: 7) == "ab")
    }

    @Test func theStateIsBounded() {
        var sanitizer = ScrollbackSanitizer()
        var out: [UInt8] = []
        // A very long OSC with no terminator, in many chunks.
        out += sanitizer.process(Array("\u{1B}]0;".utf8))
        for _ in 0..<2000 { out += sanitizer.process([UInt8](repeating: 0x41, count: 1000)) }
        #expect(out.isEmpty)
        // The terminator ends the string and normal text follows.
        out += sanitizer.process(Array("\u{7}ok".utf8))
        #expect(String(decoding: out, as: UTF8.self) == "ok")
    }

    @Test func otherUTF8PassesUnchanged() {
        #expect(clean("\u{A9} 2024 \u{C2}\u{A0}\u{1F600}") == "\u{A9} 2024 \u{C2}\u{A0}\u{1F600}")
        #expect(cleanSplit("\u{A9} \u{C2}\u{A0}", every: 1) == "\u{A9} \u{C2}\u{A0}")
    }
}
