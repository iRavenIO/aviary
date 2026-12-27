import Foundation
import Testing

@testable import AviaryKit

/// L3-A: the canonical record, its hash, the strict canonical JSON and UUIDv7.
/// The golden bytes and hashes are in `Fixtures/` (the hashes were made with an independent tool).
@Suite struct CanonicalEventTests {
    static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appending(path: "Fixtures")
    static let device = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a10"
    static let eventId = "0192f0c4-7b3a-7c1e-8a52-3f1d9e4b6a11"
    static let sha256 = String(repeating: "a", count: 64)
    static let sha384 = String(repeating: "b", count: 96)

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: Self.fixtures.appending(path: name))
    }

    private func runId() -> RunID { RunID(rawValue: "run_01HZ0000000000000000000000")! }

    private func minimal() -> Event {
        Event(
            runId: runId(), id: 1, ts: 1_766_000_000_000_000, kind: .lifecycle, source: .hostVM,
            trust: .host, summary: "Run started", status: .ok)
    }

    private func full(attrs: RecordJSON? = nil) -> Event {
        Event(
            runId: runId(), id: 4, ts: 1_766_000_000_000_001, endTs: 1_766_000_000_500_000,
            kind: .net, source: .hostGateway, trust: .agent, parentId: 3, toolUseId: "toolu_1",
            summary: "caf\u{e9} \"x\"", status: .error,
            attrs: attrs
                ?? .object([
                    "state": .string("running"),
                    "list": .array([.int(1), .double(2.5), .string("x")]),
                    "gone": .null,
                ]),
            blobs: .object(["requestBody": .string(Self.sha256)]))
    }

    private let digests = [Self.sha256: (sha256: Self.sha256, sha384: Self.sha384)]

    @Test func minimalEventGivesTheGoldenBytesAndHash() throws {
        let bytes = try CanonicalEvent.bytes(
            of: minimal(), deviceId: Self.device, eventId: Self.eventId, blobDigests: [:])
        #expect(bytes == (try fixture("canonical-event-v1-minimal.json")))
        let expected = String(
            decoding: try fixture("canonical-event-v1-minimal.hash"), as: UTF8.self)
        #expect(CanonicalEvent.hash(bytes) == expected)
    }

    @Test func fullEventGivesTheGoldenBytesAndHash() throws {
        let prev = String(decoding: try fixture("canonical-event-v1-minimal.hash"), as: UTF8.self)
        let bytes = try CanonicalEvent.bytes(
            of: full(), deviceId: Self.device, eventId: Self.eventId, prevHash: prev,
            blobDigests: digests)
        #expect(bytes == (try fixture("canonical-event-v1-full.json")))
        let expected = String(decoding: try fixture("canonical-event-v1-full.hash"), as: UTF8.self)
        #expect(CanonicalEvent.hash(bytes) == expected)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("gone"))
    }

    @Test func theBytesAreStrictCanonicalJSON() throws {
        let bytes = try CanonicalEvent.bytes(
            of: full(), deviceId: Self.device, eventId: Self.eventId, prevHash: "sha384:ab",
            blobDigests: digests)
        let value = try CanonicalJSON.parseStrict(bytes)
        #expect(try CanonicalJSON.encodeStrict(value) == bytes)
    }

    @Test func anIntegerBeyondTwoToThe53IsRefused() {
        let big = full(attrs: .object(["n": .int(9_007_199_254_740_993)]))
        #expect(throws: CanonicalEvent.Failure.number(path: "$.attrs.n")) {
            try CanonicalEvent.bytes(
                of: big, deviceId: Self.device, eventId: Self.eventId, blobDigests: digests)
        }
        var late = minimal()
        late.ts = 9_007_199_254_740_993
        #expect(throws: CanonicalEvent.Failure.number(path: "$.ts")) {
            try CanonicalEvent.bytes(
                of: late, deviceId: Self.device, eventId: Self.eventId, blobDigests: [:])
        }
        let edge = full(attrs: .object(["n": .int(9_007_199_254_740_992)]))
        #expect(throws: Never.self) {
            try CanonicalEvent.bytes(
                of: edge, deviceId: Self.device, eventId: Self.eventId, blobDigests: digests)
        }
    }

    @Test func aNullInAnArrayIsReportedAndAMissingDigestGetsAFault() throws {
        let withNull = full(attrs: .object(["a": .array([.null])]))
        #expect(throws: CanonicalEvent.Failure.nullInArray(path: "$.attrs.a[0]")) {
            try CanonicalEvent.bytes(
                of: withNull, deviceId: Self.device, eventId: Self.eventId, blobDigests: digests)
        }
        let bytes = try CanonicalEvent.bytes(
            of: full(), deviceId: Self.device, eventId: Self.eventId, blobDigests: [:],
            blobFaults: [Self.sha256: "missing"])
        #expect(
            String(decoding: bytes, as: UTF8.self).contains(
                #""requestBody":{"fault":"missing","sha256":"\#(Self.sha256)"}"#))
        // A value that is no SHA-256 is kept under `name`, never under `sha256`.
        var odd = full()
        odd.blobs = .object(["x": .string("../etc/passwd")])
        let named = try CanonicalEvent.bytes(
            of: odd, deviceId: Self.device, eventId: Self.eventId, blobDigests: [:])
        #expect(
            String(decoding: named, as: UTF8.self).contains(
                #""x":{"fault":"not-a-digest","name":"../etc/passwd"}"#))
    }

    @Test func prevHashIsPartOfTheRecordSoTheHashCoversTheLink() throws {
        let one = try CanonicalEvent.bytes(
            of: full(), deviceId: Self.device, eventId: Self.eventId, prevHash: "sha384:aa",
            blobDigests: digests)
        let two = try CanonicalEvent.bytes(
            of: full(), deviceId: Self.device, eventId: Self.eventId, prevHash: "sha384:bb",
            blobDigests: digests)
        #expect(CanonicalEvent.hash(one) != CanonicalEvent.hash(two))
        #expect(String(decoding: one, as: UTF8.self).contains(#""prev_hash":"sha384:aa""#))
        let first = try CanonicalEvent.bytes(
            of: minimal(), deviceId: Self.device, eventId: Self.eventId, blobDigests: [:])
        #expect(!String(decoding: first, as: UTF8.self).contains("prev_hash"))
    }

    @Test func mismatchNamesTheFirstColumnTheRecordDoesNotSay() throws {
        let event = full()
        let bytes = try CanonicalEvent.bytes(
            of: event, deviceId: Self.device, eventId: Self.eventId, blobDigests: digests)
        #expect(CanonicalEvent.mismatch(of: event, in: bytes) == nil)
        var changed = event
        changed.summary = "other"
        #expect(CanonicalEvent.mismatch(of: changed, in: bytes) == "summary")
        changed = event
        changed.status = .ok
        #expect(CanonicalEvent.mismatch(of: changed, in: bytes) == "outcome")
        changed = event
        changed.attrs = .object(["state": .string("stopped")])
        #expect(CanonicalEvent.mismatch(of: changed, in: bytes) == "attrs")
        changed = event
        changed.blobs = .object(["requestBody": .string(String(repeating: "d", count: 64))])
        #expect(CanonicalEvent.mismatch(of: changed, in: bytes) == "blobs")
        changed = event
        changed.toolUseId = nil
        #expect(CanonicalEvent.mismatch(of: changed, in: bytes) == "tool_use_id")
    }

    @Test func aRecordOver32KBReportsThatAttrsMustMove() throws {
        let text = String(repeating: "x", count: 40_000)
        let large = full(attrs: .object(["text": .string(text)]))
        do {
            _ = try CanonicalEvent.bytes(
                of: large, deviceId: Self.device, eventId: Self.eventId, blobDigests: digests)
            Issue.record("a record over 32 KB was accepted")
        } catch let failure as CanonicalEvent.Failure {
            guard case .tooLarge(let size) = failure else { throw failure }
            #expect(size > CanonicalEvent.maxBytes)
        }
        // With attrs moved to a blob the record carries both digests instead and fits.
        var moved = CanonicalEvent.Overflow()
        moved.attrsBlob = CanonicalEvent.BlobPair(sha256: Self.sha256, sha384: Self.sha384)
        let bytes = try CanonicalEvent.bytes(
            of: large, deviceId: Self.device, eventId: Self.eventId, blobDigests: digests,
            overflow: moved)
        let text2 = String(decoding: bytes, as: UTF8.self)
        #expect(
            text2.contains(#""attrs_blob":{"sha256":"\#(Self.sha256)","sha384":"\#(Self.sha384)"}"#)
        )
        #expect(!text2.contains(#""attrs":"#))
    }

    @Test func strictJSONRefusesNullDuplicateKeysAndBigIntegers() throws {
        func parse(_ text: String) throws -> JSONValue {
            try CanonicalJSON.parseStrict(Data(text.utf8))
        }
        #expect(throws: CanonicalJSON.StrictViolation.null(path: "$.a")) {
            try parse(#"{"a":null}"#)
        }
        #expect(throws: CanonicalJSON.StrictViolation.duplicateKey("a")) {
            try parse(#"{"a":1,"a":2}"#)
        }
        #expect(throws: CanonicalJSON.StrictViolation.duplicateKey("b")) {
            try parse(#"{"x":{"b":1,"b":1}}"#)
        }
        #expect(throws: CanonicalJSON.StrictViolation.integerTooLarge(path: "$[0]")) {
            try parse("[9007199254740993]")
        }
        #expect(
            try parse("[9007199254740992, 1.5, \"\\u00e9\\ud83d\\ude00\"]")
                == .array([
                    .number(9_007_199_254_740_992), .number(1.5), .string("\u{e9}\u{1F600}"),
                ]))
        #expect(throws: (any Error).self) { try parse(#"{"a":1} x"#) }
        #expect(throws: (any Error).self) { try parse(#"{"a":"\ud83d"}"#) }
        #expect(throws: CanonicalJSON.StrictViolation.null(path: "$.k")) {
            try CanonicalJSON.encodeStrict(.object(["k": .null]))
        }
        // The older API is unchanged: it still writes null.
        #expect(try CanonicalJSON.string(.object(["k": .null])) == #"{"k":null}"#)
    }

    @Test func uuidV7HasTheRightShapeAndSortsByTime() {
        let fixed = UUIDv7.make(
            unixMilliseconds: 0x0192_f0c4_7b3a, random: [0x0c, 0x1e, 0xca, 0x52, 1, 2, 3, 4, 5, 6])
        #expect(fixed == "0192f0c4-7b3a-7c1e-8a52-010203040506")
        #expect(UUIDv7.isValid(fixed))
        #expect(!UUIDv7.isValid(fixed.uppercased()))
        #expect(!UUIDv7.isValid("0192f0c4-7b3a-4c1e-8a52-010203040506"))
        let earlier = UUIDv7.generate(now: Date(timeIntervalSince1970: 1_000))
        let later = UUIDv7.generate(now: Date(timeIntervalSince1970: 2_000))
        #expect(UUIDv7.isValid(earlier) && UUIDv7.isValid(later))
        #expect(earlier < later)
        #expect(UUIDv7.generate() != UUIDv7.generate())
    }
}
