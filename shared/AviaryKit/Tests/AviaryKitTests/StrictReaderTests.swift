import AviaryTestSupport
import CryptoKit
import Foundation
import Testing

@testable import AviaryKit

// The reading rules of the record contract, section 2: what the strict reader refuses, and that
// it changes nothing it accepts.

extension CanonicalJSONTests {
    private func reads(_ text: String) -> Bool {
        (try? CanonicalJSON.parseStrict(Data(text.utf8))) != nil
    }

    /// A long name around many short members. Twice the size takes about twice the time;
    /// with the path made for each member it took four times as long, and 16 MiB many minutes.
    /// The text is 2 MB: it is read at once, or the test does not end in its time.
    @Test(.timeLimit(.minutes(5)))
    func aLongNameAroundManyMembersIsReadAtOnce() throws {
        let inner = (0..<100_000).map { "\"\($0)\":1" }.joined(separator: ",")
        let text = "{\"" + String(repeating: "n", count: 1_000_000) + "\":{" + inner + "}}"
        let spent = try ContinuousClock().measure {
            _ = try CanonicalJSON.parseStrict(Data(text.utf8))
        }
        // The old way copied 1 MB a hundred thousand times.
        #expect(!checksTime || spent < .seconds(120))
        #expect(throws: CanonicalJSON.StrictViolation.null(path: "$.a[1].b")) {
            try CanonicalJSON.parseStrict(Data(#"{"a":[1,{"b":null}]}"#.utf8))
        }
    }

    @Test func depthIsCountedOutsideOfStrings() {
        func deep(_ levels: Int) -> String {
            String(repeating: "[{\"a\":", count: levels / 2) + "1"
                + String(repeating: "}]", count: levels / 2)
        }
        #expect(!CanonicalJSON.isTooDeep(deep(64).utf8))
        #expect(CanonicalJSON.isTooDeep(deep(66).utf8))
        let brackets = String(repeating: "[", count: 99)
        #expect(!CanonicalJSON.isTooDeep("[\"\(brackets)\\\"\(brackets)\"]".utf8))
        #expect(CanonicalJSON.isTooDeep("[\"a\\\\\",\(brackets)".utf8))
    }

    @Test(arguments: [
        "01", "-01", "+1", ".5", "-.5", "1.", "1e", "1e+", "1.e1", "-", "--1", "1-1", "0x1",
        "1e1.5",
        "\"\\u+123\"", "\"\\u 123\"", "\"\\u12\"", "\"\\u-123\"",
    ])
    func strictRefusesWhatIsNotJSON(text: String) {
        #expect(!reads(text), "\(text) was read")
        #expect(!reads("{\"a\":[\(text)]}"), "\(text) was read inside an object")
    }

    @Test(arguments: [
        ("0", 0.0), ("-0", 0), ("10", 10), ("-7", -7), ("2.5", 2.5), ("1e2", 100), ("1E+2", 100),
        ("1.5e-3", 0.0015), ("3.0", 3), ("9007199254740992", 9_007_199_254_740_992),
        ("9007199254740993.0", 9_007_199_254_740_992),
        ("9007199254740992.5", 9_007_199_254_740_992),
    ])
    func strictReadsEveryNumberOfJSON(text: String, value: Double) throws {
        #expect(try CanonicalJSON.parseStrict(Data(text.utf8)) == .number(value))
    }

    @Test func strictJudgesDigitsByTheirDigits() {
        #expect(!reads("9007199254740993"))
        #expect(!reads("1e16"))
        #expect(!reads("99999999999999999999"))
    }

    @Test func strictRefusesANameThatIsNotASCII() {
        #expect(!reads("{\"\u{e9}\":1}"))
        #expect(!reads("{\"e\u{301}\":1}"))
        #expect(!reads("{\"\\u00e9\":1}"))
        #expect(!reads("{\"a\":{\"\u{e9}\":1}}"))
        // A value may hold any text.
        #expect(reads("{\"a\":\"\u{e9}\"}"))
    }

    // A writer writes no such name and no deeper value either, so it never makes a record that
    // a reader refuses.
    @Test func strictWritesNoNameThatIsNotASCIIAndNothingTooDeep() {
        #expect(throws: CanonicalJSON.StrictViolation.self) {
            try CanonicalJSON.encodeStrict(.object(["\u{e9}": .number(1)]))
        }
        #expect(throws: CanonicalJSON.StrictViolation.self) {
            try CanonicalJSON.encodeStrict(Self.nested(65))
        }
        #expect((try? CanonicalJSON.encodeStrict(Self.nested(64))) != nil)
    }

    static func nested(_ levels: Int) -> JSONValue {
        var value = JSONValue.array([])
        for _ in 1..<levels { value = .array([value]) }
        return value
    }

    @Test func strictStopsAtDepth64() {
        func arrays(_ levels: Int) -> String {
            String(repeating: "[", count: levels) + String(repeating: "]", count: levels)
        }
        func objects(_ levels: Int) -> String {
            String(repeating: "{\"a\":", count: levels - 1) + "{}"
                + String(repeating: "}", count: levels - 1)
        }
        #expect(reads(arrays(64)))
        #expect(!reads(arrays(65)))
        #expect(reads(objects(64)))
        #expect(!reads(objects(65)))
        // Siblings do not add up.
        #expect(reads("[" + Array(repeating: "[1]", count: 200).joined(separator: ",") + "]"))
        // A text without an end does not grow the stack either.
        #expect(!reads(String(repeating: "[", count: 200_000)))
    }

    @Test func strictKeepsALeadingFEFF() throws {
        let bytes = Data([0x22, 0xEF, 0xBB, 0xBF, 0x61, 0x22])
        guard case .string(let text) = try CanonicalJSON.parseStrict(bytes) else {
            Issue.record("no string")
            return
        }
        #expect(Array(text.utf8) == [0xEF, 0xBB, 0xBF, 0x61])
        // The same character written as an escape.
        guard case .string(let escaped) = try CanonicalJSON.parseStrict(Data("\"\\ufeffa\"".utf8))
        else {
            Issue.record("no string")
            return
        }
        #expect(Array(escaped.utf8) == [0xEF, 0xBB, 0xBF, 0x61])
        // Bytes that are not UTF-8 are still refused.
        #expect(throws: CanonicalJSON.StrictViolation.self) {
            try CanonicalJSON.parseStrict(Data([0x22, 0xEF, 0xBB, 0x22]))
        }
    }
}

extension CanonicalEventTests {
    private func event(summary: String, attrs: RecordJSON? = nil) -> Event {
        Event(
            runId: RunID(rawValue: "run_01HZ0000000000000000000000")!, id: 1,
            ts: 1_766_000_000_000_000, kind: .tool, source: .agentHook, trust: .agent,
            summary: summary, status: .ok, attrs: attrs)
    }

    private func made(
        _ event: Event, _ overflow: CanonicalEvent.Overflow = .init()
    ) throws -> Data {
        try CanonicalEvent.bytes(
            of: event, deviceId: Self.device, eventId: Self.eventId, blobDigests: [:],
            overflow: overflow)
    }

    @Test func aSummaryThatStartsWithFEFFHasNoMismatch() throws {
        let honest = event(
            summary: "\u{FEFF}a", attrs: .object(["text": .string("\u{FEFF}b")]))
        #expect(CanonicalEvent.mismatch(of: honest, in: try made(honest)) == nil)
        // A column without the character is another text.
        #expect(
            CanonicalEvent.mismatch(of: event(summary: "a"), in: try made(honest)) == "summary")
    }

    // Two texts are equal when their bytes are: the two forms of one letter are not.
    @Test func columnsAreComparedByTheirBytes() throws {
        let one = event(summary: "\u{e9}", attrs: .object(["text": .string("\u{e9}")]))
        #expect(CanonicalEvent.mismatch(of: one, in: try made(one)) == nil)
        var two = one
        two.summary = "e\u{301}"
        #expect(CanonicalEvent.mismatch(of: two, in: try made(one)) == "summary")
        two = one
        two.attrs = .object(["text": .string("e\u{301}")])
        #expect(CanonicalEvent.mismatch(of: two, in: try made(one)) == "attrs")
    }

    // An honest record whose summary is cut between a letter and its accent: the cut text ends
    // inside what Swift counts as one character.
    @Test func aCutBetweenALetterAndItsAccentHasNoMismatch() throws {
        var overflow = CanonicalEvent.Overflow()
        overflow.cut = true
        let honest = event(
            summary: String(repeating: "x", count: CanonicalEvent.cutSummaryScalars - 1)
                + "e\u{301} and more")
        #expect(CanonicalEvent.mismatch(of: honest, in: try made(honest, overflow)) == nil)
        var other = honest
        other.summary = String(repeating: "y", count: 100)
        #expect(CanonicalEvent.mismatch(of: other, in: try made(honest, overflow)) == "summary")
    }
}

extension SealTests {
    /// The two numbers of a strict DER signature, each with its content bytes.
    private static func integers(_ der: Data) throws -> (Data, Data) {
        let bytes = [UInt8](der)
        try #require(bytes[0] == 0x30 && Int(bytes[1]) == bytes.count - 2 && bytes[2] == 0x02)
        let r = Int(bytes[3])
        let second = 4 + r
        try #require(bytes[second] == 0x02)
        return (Data(bytes[4..<second]), Data(bytes[(second + 2)...]))
    }

    private static func der(_ r: Data, _ s: Data) -> Data {
        let body =
            Data([0x02, UInt8(r.count)]) + r + Data([0x02, UInt8(s.count)]) + s
        return Data([0x30, UInt8(body.count)]) + body
    }

    // The contract, section 8: an ECDSA signature is strict DER, the shortest form. CryptoKit
    // refuses every other form by itself; this holds it to that.
    @Test func looseDERIsRefused() throws {
        let key = P384.Signing.PrivateKey()
        let message = Data("m".utf8)
        let honest = try key.signature(for: message).derRepresentation
        func verifies(_ der: Data) -> Bool {
            guard let signature = try? P384.Signing.ECDSASignature(derRepresentation: der) else {
                return false
            }
            return key.publicKey.isValidSignature(signature, for: message)
        }
        #expect(verifies(honest))
        let (r, s) = try Self.integers(honest)
        #expect(Self.der(r, s) == honest)
        // A long form of a length that fits the short one.
        #expect(!verifies(Data([0x30, 0x81]) + honest.dropFirst(1)))
        // A needless zero byte in front of r, and of s.
        #expect(!verifies(Self.der(Data([0]) + r, s)))
        #expect(!verifies(Self.der(r, Data([0]) + s)))
        // r or s of 0.
        #expect(!verifies(Self.der(Data([0]), s)))
        #expect(!verifies(Self.der(r, Data([0]))))
        // A byte after the signature, outside and inside the sequence.
        #expect(!verifies(honest + Data([0])))
        #expect(
            !verifies(Data([0x30, honest[honest.startIndex + 1] + 1]) + honest.dropFirst(2) + [0]))
    }
}
