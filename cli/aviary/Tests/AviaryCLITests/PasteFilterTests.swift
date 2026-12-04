import Testing

@testable import aviary

/// Ruling I4: the pure part. The paste filter over a stream of reads, and the reader of a
/// paste's text as paths.
struct PasteFilterTests {
    let start = PasteFilter.pasteStart
    let end = PasteFilter.pasteEnd

    func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    /// What would be sent when every paste goes as it is.
    func sent(_ events: [PasteFilter.Event]) -> [UInt8] {
        events.flatMap { event -> [UInt8] in
            switch event {
            case .pass(let b): b
            case .paste(let t): t + PasteFilter.pasteEnd
            }
        }
    }

    func pastes(_ events: [PasteFilter.Event]) -> [[UInt8]] {
        events.compactMap { if case .paste(let t) = $0 { t } else { nil } }
    }

    @Test func bytesOutsideAPastePassAtOnce() {
        var f = PasteFilter()
        #expect(f.feed(bytes("ab\u{1B}")) == [.pass(bytes("ab\u{1B}"))])
        #expect(f.feed(bytes("[A")) == [.pass(bytes("[A"))])
        #expect(!f.isHolding)
    }

    @Test func theStartMarkPassesAtOnceAndTheTextIsHeld() {
        var f = PasteFilter()
        #expect(f.feed(bytes("x") + start + bytes("/a")) == [.pass(bytes("x") + start)])
        #expect(f.isHolding)
        #expect(
            f.feed(bytes("/b") + end + bytes("z")) == [.paste(bytes("/a/b")), .pass(bytes("z"))])
        #expect(!f.isHolding)
    }

    /// Negative: the marks split over three reads at every pair of places.
    @Test func marksSplitOverThreeReadsAtAnyByte() {
        let full = bytes("k") + start + bytes("/a b") + end + bytes("q")
        for i in 0...full.count {
            for j in i...full.count {
                var f = PasteFilter()
                var events: [PasteFilter.Event] = []
                events += f.feed(Array(full[0..<i]))
                events += f.feed(Array(full[i..<j]))
                events += f.feed(Array(full[j...]))
                #expect(sent(events) == full)
                #expect(pastes(events) == [bytes("/a b")])
            }
        }
    }

    /// Negative: an end mark with no start is ordinary input.
    @Test func anEndMarkWithNoStartPasses() {
        var f = PasteFilter()
        let input = bytes("a") + end + bytes("/x")
        #expect(f.feed(input) == [.pass(input)])
        #expect(!f.isHolding)
    }

    /// Negative: a start mark inside a paste is text of that paste, and the text is then not
    /// a list of paths.
    @Test func aNestedStartMarkIsTextOfThePaste() {
        var f = PasteFilter()
        let events = f.feed(start + start + bytes("/a") + end)
        #expect(pastes(events) == [start + bytes("/a")])
        #expect(PastePaths.parse(start + bytes("/a"), home: "/h") == nil)
    }

    @Test func repeatedPastesAreEachSeen() {
        var f = PasteFilter()
        let events = f.feed(start + bytes("/a") + end + start + bytes("/b") + end)
        #expect(pastes(events) == [bytes("/a"), bytes("/b")])
        #expect(sent(events) == start + bytes("/a") + end + start + bytes("/b") + end)
    }

    /// A paste over 64 KB passes as it is, the rest of it too, and the filter then sees the next.
    @Test func aLongPastePassesAsItIs() {
        var f = PasteFilter()
        let long = [UInt8](repeating: 0x61, count: PasteFilter.maxHeldBytes + 1)
        let first = f.feed(start + long)
        #expect(sent(first) == start + long)
        #expect(pastes(first).isEmpty)
        #expect(!f.isHolding)
        #expect(f.feed(bytes("more")) == [.pass(bytes("more"))])
        #expect(f.feed(end) == [.pass(end)])
        #expect(pastes(f.feed(start + bytes("/a") + end)) == [bytes("/a")])
    }

    @Test func exactly64KBIsStillHeld() {
        var f = PasteFilter()
        let text = [UInt8](repeating: 0x61, count: PasteFilter.maxHeldBytes)
        #expect(pastes(f.feed(start + text + end)) == [text])
    }

    /// A paste whose end does not come: given up, its text and the rest pass as they are.
    @Test func aGivenUpPastePassesToItsEnd() {
        var f = PasteFilter()
        _ = f.feed(start + bytes("/a\u{1B}[20"))
        #expect(f.giveUp() == bytes("/a\u{1B}[20"))
        #expect(!f.isHolding)
        #expect(f.feed(bytes("1~x")) == [.pass(bytes("1~x"))])
        #expect(pastes(f.feed(start + bytes("/b") + end)) == [bytes("/b")])
        #expect(f.giveUp() == [])
    }

    // MARK: Paths

    func parse(_ text: String) -> [String]? { PastePaths.parse(bytes(text), home: "/Users/p") }

    @Test func pathsInTheFormsTerminalsWrite() {
        #expect(parse("/a/b.txt") == ["/a/b.txt"])
        #expect(parse("  /a\\ b.txt /c\n") == ["/a b.txt", "/c"])
        #expect(parse("'/a b' \"/c d\"") == ["/a b", "/c d"])
        #expect(parse("/a\\(1\\)\\&\\$x\\'") == ["/a(1)&$x'"])
        #expect(parse("\"/a\\\"b\\\\c\"") == ["/a\"b\\c"])
        #expect(parse("/a\r\n/b\r\n") == ["/a", "/b"])
        #expect(parse("~/x y") == nil)
        #expect(parse("~/x ~/y") == ["/Users/p/x", "/Users/p/y"])
        #expect(parse("/a/'b c'/d") == ["/a/b c/d"])
        let twenty = (1...20).map { "/f\($0)" }
        #expect(parse(twenty.joined(separator: " ")) == twenty)
    }

    /// Negative: everything that is not plainly 1 to 20 absolute paths.
    @Test(arguments: [
        "", "   \n", "rel/x", "./x", "~root/x", "~", "'~/x'", "$HOME/x", "/a/$HOME",
        "/a/*.txt", "/a/?", "/a;rm", "/a|b", "/a`id`", "\"/a/$x\"", "\"/a/`id`\"",
        "'/a", "\"/a", "/a\\", "'/a\nb'", "\"/a\nb\"", "'/a\u{1B}b'", "\"/a\u{1B}\"",
        "/a\u{1B}[201~", "/a\tb", "/a\u{85}b", "/a\u{7F}", "/a\\\n/b",
        "please read /etc/hosts", "/etc/hosts please",
    ])
    func notAListOfPaths(_ text: String) {
        #expect(parse(text) == nil)
    }

    @Test func twentyOnePathsAreRefused() {
        #expect(parse((1...21).map { "/f\($0)" }.joined(separator: " ")) == nil)
    }

    @Test func textThatIsNotUTF8IsRefused() {
        #expect(PastePaths.parse([0x2F, 0x61, 0xFF], home: "/h") == nil)
    }

    @Test func insideTheProjectFolder() {
        #expect(PastePaths.isInside("/a/proj", folder: "/a/proj"))
        #expect(PastePaths.isInside("/a/proj/x/y", folder: "/a/proj/"))
        #expect(PastePaths.isInside("/a/./proj//x", folder: "/a/proj"))
        #expect(!PastePaths.isInside("/a/proj-2/x", folder: "/a/proj"))
        #expect(!PastePaths.isInside("/a/proj/../x", folder: "/a/proj"))
        #expect(!PastePaths.isInside("/a/x", folder: ""))
    }

    @Test func pathsAreQuotedOnlyWhenNeeded() {
        #expect(PastePaths.quoted("/mnt/share/inbox/1-a.txt") == "/mnt/share/inbox/1-a.txt")
        #expect(PastePaths.quoted("/a b") == "'/a b'")
        #expect(PastePaths.quoted("/a'b") == "'/a'\\''b'")
        #expect(PastePaths.quoted("/a$(x)") == "'/a$(x)'")
    }
}
