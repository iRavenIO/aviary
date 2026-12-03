import Testing

@testable import aviary

/// F2 (wave 6, step 5b): the detach key in the input byte stream.
@Suite struct DetachKeyTests {
    private let esc: UInt8 = 0x1B

    @Test func theSingleByteDetachesAndKeepsWhatCameBefore() {
        var scanner = DetachKeyScanner()
        #expect(scanner.feed([0x61, 0x62, 0x1D, 0x63]) == .detach(before: [0x61, 0x62]))
        #expect(!scanner.isHolding)
        var alone = DetachKeyScanner()
        #expect(alone.feed([0x1D]) == .detach(before: []))
    }

    @Test(arguments: DetachKeyScanner.sequences)
    func everyEnhancedFormDetaches(sequence: [UInt8]) {
        var scanner = DetachKeyScanner()
        #expect(scanner.feed([0x78] + sequence + [0x79]) == .detach(before: [0x78]))
    }

    /// The key split across reads at every point is still found, and nothing of it is sent.
    @Test(arguments: DetachKeyScanner.sequences)
    func aSequenceSplitAcrossReadsIsFound(sequence: [UInt8]) {
        for cut in 1..<sequence.count {
            var scanner = DetachKeyScanner()
            let first = scanner.feed([0x41] + Array(sequence[..<cut]))
            // A lone ESC at the end of a read is never held, so the Escape key is not delayed.
            if cut == 1 {
                #expect(first == .pass([0x41, esc]))
                continue
            }
            #expect(first == .pass([0x41]), "cut \(cut)")
            #expect(scanner.isHolding)
            #expect(scanner.feed(Array(sequence[cut...]) + [0x42]) == .detach(before: []))
        }
    }

    /// Ctrl-C (0x03), Escape, arrow keys, other control bytes and UTF-8 pass unchanged.
    @Test func otherBytesPassThroughUnchanged() {
        var scanner = DetachKeyScanner()
        var all = (0...255).map { UInt8($0) }
        all.removeAll { $0 == 0x1D }
        #expect(scanner.feed(all) == .pass(all))
        #expect(scanner.feed([0x03]) == .pass([0x03]))
        #expect(scanner.feed([0x03, 0x03]) == .pass([0x03, 0x03]))
        #expect(scanner.feed([esc]) == .pass([esc]))
        let arrow = Array("\u{1B}[A".utf8)
        #expect(scanner.feed(arrow) == .pass(arrow))
        // Close to the key but not it: Ctrl-[ is ESC, Ctrl-\ and Ctrl-^ are other bytes.
        let near = Array("\u{1B}[93;6u\u{1B}[91;5u\u{1B}[27;5;92~".utf8) + [0x1C, 0x1E]
        #expect(scanner.feed(near) == .pass(near))
        let text = Array("héllo ✓".utf8)
        #expect(scanner.feed(text) == .pass(text))
        #expect(!scanner.isHolding)
    }

    /// A held start that turns out not to be the key is sent whole and in order.
    @Test func aHeldStartThatIsNotTheKeyIsSentInOrder() {
        var scanner = DetachKeyScanner()
        #expect(scanner.feed(Array("ab\u{1B}[9".utf8)) == .pass(Array("ab".utf8)))
        #expect(scanner.feed(Array("4~cd".utf8)) == .pass(Array("\u{1B}[94~cd".utf8)))
        #expect(scanner.feed(Array("\u{1B}[27;5".utf8)) == .pass([]))
        #expect(scanner.flush() == Array("\u{1B}[27;5".utf8))
        #expect(!scanner.isHolding)
    }

    /// Low 2: a bracketed paste is not scanned, with its markers split at every point.
    @Test func aPasteIsPassedWholeWhereverTheReadsSplitIt() {
        let paste = Array("x\u{1B}[200~a\u{1D}b\u{1B}[93;5uc\u{1B}[27;5;93~\u{1B}[201~".utf8)
        for cut in 1..<paste.count {
            var scanner = DetachKeyScanner()
            var sent: [UInt8] = []
            for part in [Array(paste[..<cut]), Array(paste[cut...])] {
                guard case .pass(let out) = scanner.feed(part) else {
                    Issue.record("detached in a paste, cut \(cut)")
                    break
                }
                sent += out
            }
            sent += scanner.flush()
            #expect(sent == paste, "cut \(cut)")
            #expect(!scanner.inPaste, "cut \(cut)")
            // After the paste the key works again.
            #expect(scanner.feed([0x79, 0x1D]) == .detach(before: [0x79]), "cut \(cut)")
        }
    }

    /// Low 2: a held start that is flushed still counts toward a paste marker.
    @Test func aFlushedHeldStartStillOpensAPaste() {
        var scanner = DetachKeyScanner()
        #expect(scanner.feed(Array("\u{1B}[2".utf8)) == .pass([]))
        #expect(scanner.flush() == Array("\u{1B}[2".utf8))
        #expect(scanner.feed(Array("00~\u{1D}".utf8)) == .pass(Array("00~\u{1D}".utf8)))
        #expect(scanner.inPaste)
    }

    @Test func theHintNamesTheKey() {
        #expect(RunText.detachHint.contains("Ctrl-]"))
        #expect(RunText.detachHint.contains("Ctrl-C goes to the agent"))
        let lines = RunText.detachLines(runId: "run_01X\u{1B}[2J", elapsed: "3s")
        #expect(lines.contains { $0.contains("aviary attach run_01X") })
        #expect(lines.contains { $0.contains("aviary stop run_01X") })
        #expect(!lines.joined().contains("\u{1B}"))
    }
}
