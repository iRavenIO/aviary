import CryptoKit
import Foundation

@testable import AviaryKit

/// Section 16.1 of the record contract: the canonical form and the hash. Every answer is written
/// by hand here; the tests hold the product against the file.
enum VectorCanonical {
    /// A text to read: the canonical bytes, or nil when a reader refuses it.
    struct Reading {
        var name: String
        var input: Data
        var canonical: String?
    }

    /// A value to write that no reader takes, as names and values in the order they are given.
    struct Writing {
        var name: String
        var members: [(String, JSONValue)]
        var canonical: String
    }

    static let writings = [
        Writing(
            name: "names-above-the-surrogates",
            members: [("\u{E000}", 1), ("\u{10000}", 2), ("a", 3)],
            canonical: "{\"a\":3,\"\u{10000}\":2,\"\u{E000}\":1}")
    ]

    private static func text(_ name: String, _ input: String, _ canonical: String?) -> Reading {
        Reading(name: name, input: Data(input.utf8), canonical: canonical)
    }

    /// `bytes` inside the string of `["..."]`.
    private static func raw(_ name: String, _ bytes: [UInt8]) -> Reading {
        Reading(name: name, input: Data("[\"".utf8) + bytes + Data("\"]".utf8), canonical: nil)
    }

    private static func nested(_ depth: Int) -> String {
        String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
    }

    static let readings: [Reading] = {
        var all: [Reading] = [
            text(
                "control-characters", "[\"" + (0..<32).map { hex($0) }.joined() + "\"]",
                #"["\u0000\u0001\u0002\u0003\u0004\u0005\u0006\u0007\b\t\n\u000b\f\r\u000e\u000f"#
                    + #"\u0010\u0011\u0012\u0013\u0014\u0015\u0016\u0017\u0018\u0019\u001a\u001b"#
                    + #"\u001c\u001d\u001e\u001f"]"#),
            text(
                "other-characters", #"["\"\\\/\u003c\u0026\u007f\u2028\uD83D\uDE00"]"#,
                "[\"\\\"\\\\/<&\u{7F}\u{2028}\u{1F600}\"]"),
            text("white-space", " { \"b\" : [ ] ,\t\"a\" : { } }\r\n", "{\"a\":{},\"b\":[]}"),
            text("byte-order-mark-in-a-string", "[\"\u{FEFF}a\"]", "[\"\u{FEFF}a\"]"),
            text("byte-order-mark-escaped", #"["\uFEFFa"]"#, "[\"\u{FEFF}a\"]"),
            text("depth-64", nested(64), nested(64)),
        ]
        for (input, canonical) in [
            ("0", "0"), ("-0", "0"), ("2.5", "2.5"), ("0.1", "0.1"), ("0.000001", "0.000001"),
            ("1e-7", "1e-7"), ("5e-324", "5e-324"), ("-1", "-1"), ("3.0", "3"), ("1.0e1", "10"),
            ("9007199254740992", "9007199254740992"), ("-9007199254740992", "-9007199254740992"),
            ("9007199254740993.0", "9007199254740992"), ("9007199254740992.5", "9007199254740992"),
        ] {
            all.append(text("number \(input)", "[\(input)]", "[\(canonical)]"))
        }
        for input in [
            "9007199254740993", "-9007199254740993", "1e16", "1e400", "01", "+1", ".5", "1.", "1e",
            "--1", "NaN",
        ] {
            all.append(text("number \(input)", "[\(input)]", nil))
        }
        all += [
            text("null-value", #"{"a":null}"#, nil), text("null-in-an-array", "[null]", nil),
            text("name-not-ascii", "{\"\u{E9}\":1}", nil),
            text("name-not-ascii-escaped", #"{"\u00e9":1}"#, nil),
            text("names-e-acute-twice", "{\"\u{E9}\":1,\"e\u{301}\":2}", nil),
            text("names-above-the-surrogates", "{\"\u{E000}\":1,\"\u{10000}\":2}", nil),
            text("name-twice", #"{"a":1,"a":1}"#, nil),
            text("name-twice-through-an-escape", #"{"a":1,"\u0061":2}"#, nil),
            text("name-twice-inside", #"{"a":{"b":1,"b":2}}"#, nil),
            text("escape-with-a-sign", #"["\u+123"]"#, nil),
            text("escape-too-short", #"["\u12"]"#, nil),
            text("escape-unknown", #"["\x41"]"#, nil),
            text("lone-high-surrogate", #"["\uD83D"]"#, nil),
            text("lone-low-surrogate", #"["\uDE00"]"#, nil),
            raw("byte-ff", [0xFF]), raw("overlong", [0xC0, 0x80]),
            raw("surrogate-as-bytes", [0xED, 0xA0, 0x80]), raw("cut-sequence", [0xE2, 0x82]),
            raw("raw-line-feed", [0x0A]),
            Reading(
                name: "byte-order-mark-in-front",
                input: Data([0xEF, 0xBB, 0xBF]) + Data("[]".utf8),
                canonical: nil),
            text("text-after-the-value", "[] x", nil), text("depth-65", nested(65), nil),
        ]
        return all
    }()

    private static func hex(_ value: Int) -> String { String(format: "\\u%04x", value) }

    static func bytesHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// The two fixtures of section 4.5 with the hashes that stand in the contract, and the plain
    /// digest that is no hash of a record.
    static func hashes() throws -> [JSONValue] {
        let folder = RecordVectors.root.appendingPathComponent(
            "shared/AviaryKit/Tests/AviaryKitTests/Fixtures")
        return try [
            (
                "canonical-event-v1-minimal",
                "sha384:7bff0ad11bdb92628828fb722efa084b4e0d90e5e64f4a1a5ee6713bec231a1c4f2cb52371ee45ae37e6ff0461d7f305"
            ),
            (
                "canonical-event-v1-full",
                "sha384:0b2f65bfec3bc6f0b1a776fe32d92ebff29494e1c137ab59c043c8ac0fcc0f1128e420372ebe4eb598c89ff641c56403"
            ),
        ].map { name, hash in
            let bytes = try Data(contentsOf: folder.appendingPathComponent(name + ".json"))
            return [
                "name": .string(name), "bytes": .string(String(decoding: bytes, as: UTF8.self)),
                "hash": .string(hash),
                "not_the_hash": .string("sha384:" + bytesHex(Data(SHA384.hash(data: bytes)))),
            ]
        }
    }

    static func file() throws -> Data {
        try VectorJSON.file([
            "read": .array(
                readings.map { reading in
                    var m: [String: JSONValue] = [
                        "name": .string(reading.name),
                        "input_hex": .string(bytesHex(reading.input)),
                        "accepted": .bool(reading.canonical != nil),
                    ]
                    // The same input for a person to read, when it is text.
                    if let text = String(validating: reading.input, as: UTF8.self) {
                        m["input"] = .string(text)
                    }
                    if let canonical = reading.canonical { m["canonical"] = .string(canonical) }
                    return .object(m)
                }),
            "write": .array(
                writings.map { writing in
                    [
                        "name": .string(writing.name), "canonical": .string(writing.canonical),
                        "members": .array(
                            writing.members.map { ["name": .string($0.0), "value": $0.1] }),
                    ]
                }),
            "hash": .array(try hashes()),
        ])
    }
}
