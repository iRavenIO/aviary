import AviaryKit
import AviaryTestSupport
import Foundation
import Testing

@testable import AviaryConfig

/// Pass 1 on Yams, invalid YAML included:
/// YAML 1.2 core-schema scalars only, UTF-8, at most 1 MiB,
/// no duplicate keys, no custom tags, no anchors or aliases, each refusal with a line and
/// column.
@Suite struct YAMLPassTests {
    static let url = URL(fileURLWithPath: "/nowhere/config.yaml")
    static let fixtureFolder = MeaningPassTests.repositoryRoot.appendingPathComponent(
        "tests/fixtures/config/yaml")

    static func run(_ text: String) -> YAMLPass.Outcome {
        YAMLPass.run(Data(text.utf8), fileURL: url)
    }

    static func run(bytes: [UInt8]) -> YAMLPass.Outcome {
        YAMLPass.run(Data(bytes), fileURL: url)
    }

    static func root(_ text: String) throws -> ConfigNode {
        let outcome = run(text)
        return try #require(outcome.document, "\(outcome.diagnostics.map { $0.render() })").root
    }

    /// The value of `k` in `k: <scalar>`.
    static func value(_ scalar: String) throws -> ConfigNode.Value {
        try #require(try root("k: \(scalar)\n")["k"]).value
    }

    /// `line:column` of every diagnostic.
    static func positions(_ outcome: YAMLPass.Outcome) -> [String] {
        outcome.diagnostics.map { "\($0.line):\($0.column)" }
    }

    static func fixture(_ name: String) throws -> YAMLPass.Outcome {
        let url = fixtureFolder.appendingPathComponent(name + ".yaml")
        return YAMLPass.run(try Data(contentsOf: url), fileURL: url)
    }

    // MARK: Core schema scalars and the YAML 1.1 traps

    static let scalarCases: [(String, ConfigNode.Value)] = [
        // YAML 1.1 booleans stay strings.
        ("yes", .string("yes")), ("no", .string("no")), ("on", .string("on")),
        ("off", .string("off")), ("y", .string("y")), ("n", .string("n")),
        ("Yes", .string("Yes")), ("OFF", .string("OFF")),
        // Core booleans.
        ("true", .bool(true)), ("True", .bool(true)), ("TRUE", .bool(true)),
        ("false", .bool(false)), ("False", .bool(false)), ("FALSE", .bool(false)),
        ("tRUE", .string("tRUE")),
        // Null.
        ("null", .null), ("Null", .null), ("NULL", .null), ("~", .null), ("", .null),
        ("nULL", .string("nULL")),
        // Integers: base 10 with leading zeros stays base 10; 0o and 0x only.
        ("010", .int(10)), ("0755", .int(755)), ("0o755", .int(493)), ("0x1F", .int(31)),
        ("0xff", .int(255)), ("+12", .int(12)), ("-12", .int(-12)), ("-0", .int(0)),
        ("0", .int(0)), ("9007199254740992", .int(9_007_199_254_740_992)),
        ("-9007199254740992", .int(-9_007_199_254_740_992)),
        ("9007199254740992.0", .float(9_007_199_254_740_992)),
        // YAML 1.1 integer forms stay strings.
        ("0b101", .string("0b101")), ("1_000", .string("1_000")), ("1:20", .string("1:20")),
        ("0o", .string("0o")), ("0x", .string("0x")), ("-0x1F", .string("-0x1F")),
        ("0o8", .string("0o8")), ("0xG", .string("0xG")),
        // Numbers.
        ("1e3", .float(1000)), ("1E3", .float(1000)), ("1.5", .float(1.5)), (".5", .float(0.5)),
        ("5.", .float(5)), ("-1.25e-2", .float(-0.0125)), ("+.5", .float(0.5)),
        (".inf", .float(.infinity)), ("+.Inf", .float(.infinity)),
        ("-.INF", .float(-.infinity)),
        // Not numbers.
        (".", .string(".")), ("1e", .string("1e")), ("e3", .string("e3")),
        ("inf", .string("inf")), ("nan", .string("nan")), ("1.2.3", .string("1.2.3")),
        ("0x1p3", .string("0x1p3")),
        // Sizes and other text that starts with digits.
        ("16GB", .string("16GB")), ("16 GB", .string("16 GB")), ("16", .int(16)),
        ("2026-11-14", .string("2026-11-14")), ("1.0.0", .string("1.0.0")),
        // Quoted and block scalars are always strings.
        ("\"16\"", .string("16")), ("'16GB'", .string("16GB")), ("\"true\"", .string("true")),
        ("'null'", .string("null")), ("\"\"", .string("")), ("'~'", .string("~")),
        // Explicit core tags.
        ("!!str 12", .string("12")), ("!!str true", .string("true")), ("! 12", .string("12")),
        ("!!int 12", .int(12)), ("!!int \"12\"", .int(12)), ("!!float 1", .float(1)),
        ("!!bool false", .bool(false)), ("!!null ~", .null), ("!!null", .null),
    ]

    @Test(arguments: scalarCases) func coreSchemaScalar(
        _ text: String, _ expected: ConfigNode.Value
    )
        throws
    {
        #expect(try Self.value(text) == expected, "k: \(text)")
    }

    @Test func notANumber() throws {
        for text in [".nan", ".NaN", ".NAN"] {
            let value = try Self.value(text)
            guard case .float(let d) = value else {
                Issue.record("\(text) gave \(value)")
                continue
            }
            #expect(d.isNaN)
        }
        #expect(try Self.value(".Nan") == .string(".Nan"))
    }

    @Test func blockScalarsAreStrings() throws {
        let root = try Self.root("a: |\n  true\nb: >-\n  16\n")
        #expect(root["a"]?.value == .string("true\n"))
        #expect(root["b"]?.value == .string("16"))
    }

    /// The fixture of the traps: every key read as the table of `CoreSchema` says.
    @Test func coreSchemaFixture() throws {
        let outcome = try Self.fixture("core-schema")
        let root = try #require(outcome.document?.root, "\(outcome.diagnostics)")
        let expected: [(String, ConfigNode.Value)] = [
            ("yes", .string("yes")), ("no", .string("no")), ("on", .string("on")),
            ("off", .string("off")), ("y", .string("y")), ("True", .bool(true)),
            ("FALSE", .bool(false)), ("null-lower", .null), ("null-upper", .null),
            ("tilde", .null), ("empty", .null), ("decimal", .int(10)), ("mode", .int(755)),
            ("octal", .int(493)), ("hex", .int(31)), ("binary", .string("0b101")),
            ("underscore", .string("1_000")), ("sexagesimal", .string("1:20")),
            ("exponent", .float(1000)), ("fraction", .float(0.5)),
            ("infinity", .float(-.infinity)), ("signed", .int(12)),
            ("size-text", .string("16GB")), ("size-quoted", .string("16GB")),
            ("number", .int(16)), ("number-quoted", .string("16")),
            ("date", .string("2026-11-14")),
        ]
        for (key, value) in expected {
            #expect(root[key]?.value == value, "\(key)")
        }
        #expect(root["not-a-number"]?.double?.isNaN == true)
        // Keys are read as written, so the key `yes` is the text "yes", not a boolean.
        #expect(root.keys.first == "yes")
        #expect(root.keys.count == expected.count + 1)
    }

    @Test func integerOutOfRangeIsAnError() {
        for text in ["9223372036854775808", "-9223372036854775809", "0xFFFFFFFFFFFFFFFFF"] {
            let outcome = Self.run("a: 1\nk: \(text)\n")
            #expect(Self.positions(outcome) == ["2:4"], "\(text)")
            #expect(outcome.diagnostics.first?.keyPath == "k")
            #expect(outcome.diagnostics.first?.problem.contains("out of range") == true)
        }
    }

    /// An integer beyond 2^53 has no exact JSON number, so it is refused here with a fix instead
    /// of failing later as an internal error.
    @Test func integerBeyondTwoToThe53IsAnError() throws {
        let outcome = try Self.fixture("integer-beyond-exact")
        #expect(Self.positions(outcome) == ["2:17"])
        let diagnostic = try #require(outcome.diagnostics.first)
        #expect(diagnostic.keyPath == "storage.keepRunsDays")
        #expect(diagnostic.problem == "the integer 9007199254740993 is out of range")
        #expect(
            diagnostic.hint
                == "use a whole number from -9007199254740992 to 9007199254740992 (2^53), "
                + "or quote it if it is text")
        for text in [
            "-9007199254740993", "0x20000000000001", "!!int 9007199254740993",
            "9223372036854775807",
        ] {
            let refused = Self.run("k: \(text)\n")
            #expect(Self.positions(refused) == ["1:4"], "\(text)")
            #expect(refused.diagnostics.first?.problem.hasPrefix("the integer") == true, "\(text)")
        }
        // Every finite number beyond 2^53 is whole, and the schema pass reads it as an integer.
        for text in ["1e16", "-9007199254740994.0", "!!float 9007199254740996"] {
            let refused = Self.run("k: \(text)\n")
            #expect(Self.positions(refused) == ["1:4"], "\(text)")
            #expect(refused.diagnostics.first?.problem.hasPrefix("the number") == true, "\(text)")
        }
        #expect(try Self.value("\"9007199254740993\"") == .string("9007199254740993"))
        #expect(try Self.value(".inf") == .float(.infinity))
    }

    @Test func numberOutOfRangeIsAnError() {
        let outcome = Self.run("k: 1e999\n")
        #expect(Self.positions(outcome) == ["1:4"])
        #expect(outcome.diagnostics.first?.problem.contains("out of range") == true)
    }

    @Test func explicitCoreTagWithWrongValue() {
        for text in ["!!int abc", "!!bool yes", "!!float x", "!!null 0", "!!int 1.5"] {
            let outcome = Self.run("k: \(text)\n")
            #expect(Self.positions(outcome) == ["1:4"], "\(text)")
            #expect(outcome.diagnostics.first?.problem.contains("is not a valid") == true)
        }
    }

    // MARK: Duplicate keys

    @Test func duplicateKeyNamesBothLines() {
        let outcome = Self.run("a: 1\nb: 2\na: 3\n")
        #expect(Self.positions(outcome) == ["3:1"])
        let diagnostic = outcome.diagnostics.first
        #expect(diagnostic?.relatedLine == 1)
        #expect(diagnostic?.problem.contains("duplicate key \"a\"") == true)
        #expect(
            diagnostic?.render(homeDirectory: "/home")
                == "/nowhere/config.yaml:3:1: error: a: duplicate key \"a\"; it is first "
                + "written on another line (line 1)\n  hint: keep one of the two")
    }

    /// The built-in rules file is JSON read by the same parser: a key written twice there is
    /// refused, not silently replaced.
    @Test func theParserRefusesAKeyWrittenTwiceInJSON() {
        let data = Data(#"{"a": 1, "a": 2}"#.utf8)
        #expect(throws: (any Error).self) {
            try YamsParser().parse(data, fileURL: URL(fileURLWithPath: "/nowhere/rules.json"))
        }
    }

    /// The same key written plain and quoted is the same key.
    @Test func duplicateKeyAcrossQuoting() {
        var outcome = Self.run("run:\n  mode: a\n  \"mode\": b\n")
        #expect(Self.positions(outcome) == ["3:3"])
        #expect(outcome.diagnostics.map(\.relatedLine) == [2])
        #expect(outcome.diagnostics.map(\.keyPath) == ["run.mode"])
        // Yams itself refuses two keys of the same text and style and stops there, so only
        // that pair is reported; the file is refused either way.
        outcome = Self.run("run:\n  mode: a\n  \"mode\": b\n  'mode': c\n")
        #expect(Self.positions(outcome) == ["4:3"])
        #expect(outcome.diagnostics.map(\.relatedLine) == [3])
        #expect(outcome.diagnostics.map(\.keyPath) == ["run.mode"])
    }

    /// Both kinds of duplicate carry the key path: one Yams finds (same text and
    /// style) and one the tree check finds (plain and quoted).
    @Test func duplicateKeyFixture() throws {
        let outcome = try Self.fixture("duplicate-key")
        #expect(Self.positions(outcome) == ["4:5"])
        #expect(outcome.diagnostics.first?.relatedLine == 3)
        #expect(outcome.diagnostics.map(\.keyPath) == ["run.network.mode"])
        let quoted = try Self.fixture("duplicate-key-quoted")
        #expect(Self.positions(quoted) == ["4:5"])
        #expect(quoted.diagnostics.first?.relatedLine == 3)
        #expect(quoted.diagnostics.map(\.keyPath) == ["run.network.mode"])
    }

    @Test func duplicateKeysInFlowMapping() {
        let outcome = Self.run("k: {a: 1, b: 2, a: 3}\n")
        #expect(Self.positions(outcome) == ["1:17"])
        #expect(outcome.diagnostics.first?.relatedLine == 1)
        #expect(outcome.diagnostics.map(\.keyPath) == ["k.a"])
    }

    /// Yams stops at the first mapping with duplicates; the text is read again until every
    /// such mapping is found, and each duplicate gets its own path, through sequences, quoted
    /// keys and a duplicated parent.
    @Test func duplicateKeysFoundByYamsCarryTheirPaths() {
        let outcome = Self.run(
            "x:\n  - k: 1\n    k: 2\ny:\n  \"z\": 1\n  \"z\": 2\nr:\n  a: 1\nr:\n  b: 1\n  b: 2\n"
                + "f: {\"a\":1, \"a\":2}\n")
        #expect(Self.positions(outcome) == ["3:5", "6:3", "9:1", "11:3", "12:12"])
        #expect(
            outcome.diagnostics.map(\.keyPath) == ["x[0].k", "y.z", "r", "r.b", "f.a"],
            "\(outcome.diagnostics.map { $0.render() })")
        #expect(outcome.diagnostics.map(\.relatedLine) == [2, 5, 7, 10, 12])
        // A key path that needs quoting is written as KeyPath writes it.
        let dotted = Self.run("a.b: 1\na.b: 2\n")
        #expect(dotted.diagnostics.map(\.keyPath) == [KeyPath(keys: "a.b").description])
    }

    /// The markers that make duplicates differ go before the key and never split a CRLF.
    @Test func duplicateMarkersKeepLinesAndColumns() {
        typealias P = DuplicateKeyPaths.Position
        let text = "a: 1\r\nb: \"é\"\r\nb: 2\n"
        let marked = DuplicateKeyPaths.inserting(
            markersAt: [P(line: 3, column: 1), P(line: 2, column: 4)], into: text)
        #expect(marked == "a: 1\r\nb: \u{E000}1\u{E000}\"é\"\r\n\u{E000}0\u{E000}b: 2\n")
    }

    // MARK: Tags

    @Test func customTagsAreRefused() {
        let cases: [(String, String)] = [
            ("k: !deny allowlist\n", "1:4"), ("k: !!binary aGk=\n", "1:4"),
            ("k: !!timestamp 2026-11-14\n", "1:4"), ("k: !!set {a: null}\n", "1:4"),
            ("k: !!omap [a: 1]\n", "1:4"), ("k: !<tag:example.com,2026:x> 1\n", "1:4"),
            ("!x k: 1\n", "1:1"), ("k: !!python/object:os.system x\n", "1:4"),
            ("%TAG !e! tag:example.com,2026:\n---\nk: !e!x 1\n", "3:4"),
        ]
        for (text, position) in cases {
            let outcome = Self.run(text)
            #expect(Self.positions(outcome) == [position], "\(text)")
            #expect(
                outcome.diagnostics.first?.problem.contains("is not allowed") == true, "\(text)")
        }
    }

    @Test func customTagFixture() throws {
        let outcome = try Self.fixture("custom-tag")
        #expect(Self.positions(outcome) == ["3:11", "4:7"])
        #expect(outcome.diagnostics.map(\.keyPath) == ["run.network.mode", "when"])
        #expect(outcome.diagnostics.first?.problem.contains("!deny") == true)
    }

    @Test func coreCollectionTags() throws {
        let root = try Self.root("a: !!map {x: 1}\nb: !!seq [1]\nc: ! [1]\n")
        #expect(root["a"]?["x"]?.int == 1)
        #expect(root["b"]?[index: 0]?.int == 1)
        let wrong = Self.run("a: !!seq {x: 1}\nb: !!str [1]\n")
        #expect(Self.positions(wrong) == ["1:4", "2:4"])
    }

    // MARK: Anchors and aliases

    @Test func anchorsAndAliasesAreRefused() throws {
        let outcome = try Self.fixture("anchor-alias")
        #expect(Self.positions(outcome) == ["1:7", "4:12"])
        #expect(outcome.diagnostics[0].problem.contains("\"&base\""))
        #expect(outcome.diagnostics[1].problem.contains("\"*base\""))
        let flow = Self.run("a: [&x 1, *x]\nb: {k: &y v}\n? &z k\n: v\n--- &w\n")
        #expect(Self.positions(flow) == ["1:5", "1:11", "2:8", "3:3", "5:5"])
    }

    /// A few hundred bytes of aliases used as mapping keys make Yams hash an exponentially
    /// large tree (about a minute for 10^7 leaves on the development Mac). The scan refuses it
    /// before Yams runs.
    @Test func aliasBombIsRefusedQuickly() {
        var text = "a0: &a0 [x, x, x, x, x, x, x, x, x, x]\n"
        for i in 1..<10 {
            let items = Array(repeating: "*a\(i - 1)", count: 10).joined(separator: ", ")
            text += "a\(i): &a\(i) [\(items)]\n"
        }
        text += "k: {*a9 : 1}\n? *a9\n: 2\n"
        let start = Date()
        let outcome = Self.run(text)
        #expect(!checksTime || Date().timeIntervalSince(start) < 2)
        #expect(outcome.diagnostics.count == 102)
        #expect(outcome.document == nil)
    }

    /// A comment right after `[` used to put the scan in a plain scalar for the rest of the
    /// file, so the anchors and aliases behind it reached Yams, which expands aliases used as
    /// keys. The fixture is the review's input with three levels of five, so even
    /// a scan that misses them finishes at once; the time limit is a second guard.
    @Test(.timeLimit(.minutes(5))) func anchorsBehindACommentAreRefusedByTheScan() throws {
        let start = Date()
        let outcome = try Self.fixture("anchor-behind-comment")
        #expect(!checksTime || Date().timeIntervalSince(start) < 2)
        // The scan's own words, not the tree check's: Yams never ran.
        #expect(outcome.diagnostics.count == 14, "\(outcome.diagnostics.map { $0.render() })")
        let first = outcome.diagnostics.first?.problem ?? ""
        #expect(first.hasPrefix("anchor \"&x\" is not allowed"))
        #expect(Self.positions(outcome).prefix(3) == ["2:3", "3:3", "3:7"])
        #expect(Self.positions(outcome).last == "5:4")
    }

    /// Every place libyaml starts a token reads a `#` there as a comment, blank or not.
    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            ("a: [#\n  *x]\n", "2:3"), ("a: [ #\n  *x]\n", "2:3"), ("a: [1,#\n  *x]\n", "2:3"),
            ("a: {#\n  k: *x}\n", "2:6"), ("a: {k: 1,#\n  j: *x}\n", "2:6"),
            // A `]` inside the comment must not close the collection in the scan.
            ("a: [\"q\"# ]\n  , *x]\n", "2:5"), ("a: [[1]# ]\n  , *x]\n", "2:5"),
            ("a: [{k: 1}# ]\n  , *x]\n", "2:5"), ("a: [b\n# ]\n  , *x]\n", "3:5"),
            ("a: [\"q\",#c\n  &x 1]\n", "2:3"), ("a: [b, [#\n  *x]]\n", "2:3"),
        ])
    func commentsWhereATokenStarts(_ text: String, _ position: String) {
        let findings = YAMLSafetyScan.scan(text)
        #expect(findings.map { "\($0.line):\($0.column)" } == [position], "\(text)")
    }

    /// A `#` inside a plain scalar without a blank before it is text, as libyaml reads it,
    /// and `&` or `*` inside text is never refused.
    @Test func hashAndMarksInsideTextStayText() throws {
        let root = try Self.root(
            "a: [b#c, d]\nb: x#y\nc: \"q\" # c\nd: GET /*\ne: [/**, \"/v1/**\"]\nf: a*b\n")
        #expect(root["a"]?[index: 0]?.string == "b#c")
        #expect(root["b"]?.string == "x#y")
        #expect(root["c"]?.string == "q")
        #expect(root["d"]?.string == "GET /*")
        #expect(root["e"]?[index: 0]?.string == "/**")
        #expect(root["e"]?[index: 1]?.string == "/v1/**")
        #expect(root["f"]?.string == "a*b")
    }

    @Test func textThatLooksLikeAnAnchorIsText() throws {
        let outcome = try Self.fixture("flow-and-block")
        let root = try #require(outcome.document?.root, "\(outcome.diagnostics)")
        #expect(root["literal"]?.string == "line one\n&not-an-anchor *not-an-alias\n")
        #expect(root["text-with-marks"]?.string == "make all && make test")
        #expect(root["glob"]?.string == "*.log")
        #expect(root["mid-text"]?.string == "a &b *c")
        #expect(root["flow"]?["b"]?[index: 2]?.string == "z")
        #expect(root["folded"]?.string == "folded text")
        #expect(root["tagged-string"]?.string == "12")
        #expect(root["non-specific"]?.string == "12")
        #expect(root["tagged-float"]?.value == .float(1))
        let more = try Self.root(
            "a: \"&x\" # &y\nb: 'it''s *z'\nc: x&y\nd: [a\n  &b]\ne: plain\n  *continued\n"
                + "f: \"multi\n  &line\"\ng:\n  - |\n    *in block\n  - x\n")
        #expect(more["a"]?.string == "&x")
        #expect(more["b"]?.string == "it's *z")
        #expect(more["c"]?.string == "x&y")
        #expect(more["d"]?[index: 0]?.string == "a &b")
        #expect(more["e"]?.string == "plain *continued")
        #expect(more["f"]?.string == "multi &line")
        #expect(more["g"]?[index: 0]?.string == "*in block\n")
    }

    /// An anchor the scan does not see is still refused by the tree check.
    @Test func treeCheckRefusesAnchors() {
        guard case .failure(let failure) = YamsParser.buildTree(text: "a: &x 1\n", file: "f")
        else {
            Issue.record("an anchor passed the tree check")
            return
        }
        #expect(failure.diagnostics.map { "\($0.line):\($0.column)" } == ["1:4"])
    }

    // MARK: Size, encoding, nesting

    @Test func oneMebibyteIsAcceptedAndOneByteMoreIsNot() throws {
        let head = "k: v\n"
        let limit = ConfigDocument.maximumFileBytes
        let fits = head + String(repeating: "#", count: limit - head.utf8.count - 1) + "\n"
        #expect(fits.utf8.count == limit)
        #expect(try Self.root(fits)["k"]?.string == "v")
        let outcome = Self.run(fits + "\n")
        #expect(Self.positions(outcome) == ["1:1"])
        #expect(outcome.diagnostics.first?.problem.contains("1048577 bytes") == true)
    }

    @Test func invalidUTF8() {
        // 0xFF on line 2 after "b: ".
        var outcome = Self.run(bytes: Array("a: é\nb: ".utf8) + [0xFF] + Array("\n".utf8))
        #expect(Self.positions(outcome) == ["2:4"])
        #expect(outcome.diagnostics.first?.problem.contains("0xFF") == true)
        // A truncated sequence at the end, an overlong form, a surrogate.
        outcome = Self.run(bytes: Array("k: ab".utf8) + [0xC3])
        #expect(Self.positions(outcome) == ["1:6"])
        outcome = Self.run(bytes: Array("k: ".utf8) + [0xC0, 0xAF])
        #expect(Self.positions(outcome) == ["1:4"])
        outcome = Self.run(bytes: Array("k: ".utf8) + [0xED, 0xA0, 0x80])
        #expect(Self.positions(outcome) == ["1:4"])
        // UTF-16 with a byte order mark is not UTF-8.
        outcome = Self.run(bytes: [0xFF, 0xFE] + Array("k: v".utf16).flatMap { [UInt8($0), 0] })
        #expect(Self.positions(outcome) == ["1:1"])
    }

    @Test func byteOrderMarkIsSkipped() throws {
        let bytes: [UInt8] = [0xEF, 0xBB, 0xBF] + Array("k: v\n".utf8)
        let document = try #require(Self.run(bytes: bytes).document)
        #expect(document.root.entry("k")?.keyMark.column == 1)
        #expect(document.textHash == ContentHash.sha256Hex(Data(bytes)))
    }

    @Test func controlCharacterHasAPosition() {
        let outcome = Self.run("a: 1\nb: x\u{7}y\n")
        #expect(Self.positions(outcome) == ["2:5"])
    }

    @Test func nestingLimit() throws {
        let depth = YAMLPass.maximumDepth
        let flowFits = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        #expect(Self.run(flowFits).document != nil)
        let flowDeep = String(repeating: "[", count: 100_000)
        #expect(Self.positions(Self.run(flowDeep)) == ["1:\(depth + 1)"])
        let dashes = String(repeating: "- ", count: 100_000) + "x\n"
        #expect(Self.positions(Self.run(dashes)) == ["1:\(2 * depth + 1)"])
        var keys = ""
        for i in 0..<200 {
            keys += String(repeating: " ", count: i) + "k\(i):\n"
        }
        #expect(Self.positions(Self.run(keys)) == ["\(depth + 1):\(depth + 1)"])
        // Deep nesting inside quotes, comments and block scalars is text.
        let text = "a: \"\(flowDeep)\"\n# \(flowDeep)\nb: |\n  \(flowDeep)\n"
        #expect(Self.run(text).document != nil)
    }

    // MARK: Syntax errors and documents

    @Test func syntaxErrorsHaveLineAndColumn() {
        let cases: [(String, String)] = [
            ("a: b: c\n", "1:5"),
            ("a:\n  - x\n  y: 1\n", "3:3"),
            ("a: [1, 2\nb: 3\n", "2:2"),
            ("a: \"open\n", "2:1"),
            ("a: 1\n\tb: 2\n", "2:1"),
        ]
        for (text, position) in cases {
            let outcome = Self.run(text)
            #expect(Self.positions(outcome) == [position], "\(text)")
            #expect(outcome.diagnostics.first?.problem.hasPrefix("YAML syntax error") == true)
            #expect(outcome.diagnostics.first?.hint != nil)
        }
    }

    @Test func moreThanOneDocumentIsRefused() {
        let outcome = Self.run("a: 1\n---\nb: 2\n")
        #expect(Self.positions(outcome) == ["2:1"])
        #expect(outcome.diagnostics.first?.problem == "the file holds more than one YAML document")
    }

    @Test func emptyFileIsNull() throws {
        for text in ["", "# only a comment\n", "---\n"] {
            #expect(try Self.root(text).isNull, "\(text)")
        }
    }

    @Test func keysThatAreNotTextAreRefused() {
        let outcome = Self.run("? [a, b]\n: 1\n{x: 1}: 2\n")
        #expect(Self.positions(outcome) == ["1:3", "3:1"])
    }

    // MARK: Marks

    @Test func marksPointAtKeysAndValues() throws {
        let outcome = try Self.fixture("marks")
        let document = try #require(outcome.document, "\(outcome.diagnostics)")
        func at(_ path: String) throws -> ConfigNode.Located {
            try #require(document.locate(try KeyPath(parsing: path)), "\(path)")
        }
        #expect(document.root.mark.line == 3 && document.root.mark.column == 1)
        #expect(
            try at("project.id").keyMark
                == SourceMark(file: document.fileURL.path, line: 6, column: 3))
        #expect(try at("project.id").valueMark.column == 7)
        #expect(try at("project.name").valueMark.column == 9)
        #expect(try at("project.path").valueMark.column == 9)
        #expect(try at("empty").node.isNull)
        #expect(try at("empty").valueMark.line == 9 && at("empty").valueMark.column == 7)
        #expect(
            try at("nested.list").valueMark.line == 12 && at("nested.list").valueMark.column == 7)
        #expect(try at("nested.list[2]").node.int == 42)
        #expect(try at("nested.items[1].paths").valueMark.column == 14)
        #expect(try at("nested.items[1]").valueMark.column == 7)
        #expect(try at("nested.settings").valueMark.column == 13)
        #expect(try at("last").node.bool == true)
        #expect(document.textHash == ContentHash.sha256Hex(try Data(contentsOf: document.fileURL)))
    }

    @Test func columnsCountUnicodeScalars() throws {
        let root = try Self.root("name: \"é😀\"\nnext: [é, x]\n")
        #expect(root["next"]?[index: 1]?.mark.column == 11)
        let outcome = Self.run("k: \"é😀\" x\n")
        #expect(Self.positions(outcome) == ["1:9"])
    }

    // MARK: The DocumentParser

    @Test func parserThrowsConfigInvalidWithEveryDiagnostic() throws {
        let parser: any DocumentParser = YamsParser()
        do {
            _ = try parser.parse(Data("a: !x 1\nb: !y 2\n".utf8), fileURL: Self.url)
            Issue.record("an invalid file parsed")
        } catch let error as AviaryError {
            #expect(error.code == .configInvalid)
            #expect(error.diagnostics.map { "\($0.line):\($0.column)" } == ["1:4", "2:4"])
            #expect(error.diagnostics.allSatisfy { $0.filePath == "/nowhere/config.yaml" })
        }
        let document = try parser.parse(Data("a: 1\n".utf8), fileURL: Self.url)
        #expect(document.root["a"]?.int == 1)
        #expect(document.root["a"]?.mark.file == "/nowhere/config.yaml")
    }
}
