import Foundation
import Testing

@testable import AviaryKit

/// RFC 8785 (JSON Canonicalization Scheme), ruling Q8 of the M0 plan. Expected strings are the
/// RFC's own samples (section 3.2.2, the sorting sample of section 3.2.3, and the number table
/// of appendix B).
@Suite struct CanonicalJSONTests {
    /// Builds a string from Unicode scalar values, so the test source stays ASCII.
    private static func text(_ scalars: UInt32...) -> String {
        var result = ""
        for value in scalars {
            if let scalar = Unicode.Scalar(value) {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func canonical(_ value: JSONValue) throws -> String {
        try CanonicalJSON.string(value)
    }

    // MARK: RFC samples

    @Test func rfcSection322Sample() throws {
        let value: JSONValue = [
            "numbers": [
                333_333_333.333_333_29, 1e30, 4.50, 2e-3, 0.000_000_000_000_000_000_000_000_001,
            ],
            "string": .string(
                Self.text(0x20AC, 0x24, 0x0F, 0x0A, 0x41, 0x27, 0x42, 0x22, 0x5C, 0x5C, 0x22, 0x2F)
            ),
            "literals": [nil, true, false],
        ]
        let expected =
            #"{"literals":[null,true,false],"numbers":[333333333.3333333,1e+30,4.5,0.002,1e-27],"#
            + #""string":""# + Self.text(0x20AC) + #"$\u000f\nA'B\"\\\\\"/"}"#
        #expect(try Self.canonical(value) == expected)
        #expect(try CanonicalJSON.encode(value) == Data(expected.utf8))
    }

    @Test func rfcSortingSample() throws {
        let names = [
            Self.text(0x20AC), Self.text(0x0D), Self.text(0xFB33), "1",
            Self.text(0x1F600), Self.text(0x80), Self.text(0xF6),
        ]
        var members: [String: JSONValue] = [:]
        for name in names {
            members[name] = .string(name)
        }
        let sortedOrder = [
            Self.text(0x0D), "1", Self.text(0x80), Self.text(0xF6), Self.text(0x20AC),
            Self.text(0x1F600), Self.text(0xFB33),
        ]
        var expected = "{"
        for (index, name) in sortedOrder.enumerated() {
            if index > 0 { expected += "," }
            var quoted = ""
            CanonicalJSON.writeString(name, into: &quoted)
            expected += quoted + ":" + quoted
        }
        expected += "}"
        #expect(try Self.canonical(.object(members)) == expected)
        // U+1F600 sorts before U+FB33 by UTF-16 code units, the reverse of scalar order.
        #expect(expected.contains(#""\r":"\r","1":"1""#))
    }

    /// RFC 8785 appendix B: IEEE 754 bit patterns and their canonical text.
    static let appendixB: [(UInt64, String)] = [
        (0x0000_0000_0000_0000, "0"),
        (0x8000_0000_0000_0000, "0"),
        (0x0000_0000_0000_0001, "5e-324"),
        (0x8000_0000_0000_0001, "-5e-324"),
        (0x7fef_ffff_ffff_ffff, "1.7976931348623157e+308"),
        (0xffef_ffff_ffff_ffff, "-1.7976931348623157e+308"),
        (0x4340_0000_0000_0000, "9007199254740992"),
        (0xc340_0000_0000_0000, "-9007199254740992"),
        (0x4430_0000_0000_0000, "295147905179352830000"),
        (0x44b5_2d02_c7e1_4af5, "9.999999999999997e+22"),
        (0x44b5_2d02_c7e1_4af6, "1e+23"),
        (0x44b5_2d02_c7e1_4af7, "1.0000000000000001e+23"),
        (0x444b_1ae4_d6e2_ef4e, "999999999999999700000"),
        (0x444b_1ae4_d6e2_ef4f, "999999999999999900000"),
        (0x444b_1ae4_d6e2_ef50, "1e+21"),
        (0x3eb0_c6f7_a0b5_ed8c, "9.999999999999997e-7"),
        (0x3eb0_c6f7_a0b5_ed8d, "0.000001"),
        (0x41b3_de43_5555_5553, "333333333.3333332"),
        (0x41b3_de43_5555_5554, "333333333.33333325"),
        (0x41b3_de43_5555_5555, "333333333.3333333"),
        (0x41b3_de43_5555_5556, "333333333.3333334"),
        (0x41b3_de43_5555_5557, "333333333.33333343"),
        (0xbecb_f647_612f_3696, "-0.0000033333333333333333"),
        (0x4314_3ff3_c1cb_0959, "1424953923781206.2"),
    ]

    @Test(arguments: appendixB)
    func appendixBNumbers(bits: UInt64, expected: String) throws {
        let number = Double(bitPattern: bits)
        #expect(try CanonicalJSON.formatNumber(number) == expected)
        #expect(try Self.canonical(.number(number)) == expected)
    }

    @Test(arguments: [
        0x7fff_ffff_ffff_ffff as UInt64, 0x7ff0_0000_0000_0000, 0xfff0_0000_0000_0000,
    ])
    func nanAndInfinityAreRefused(bits: UInt64) {
        let error = #expect(throws: AviaryError.self) {
            try CanonicalJSON.encode(.number(Double(bitPattern: bits)))
        }
        #expect(error?.code == .internal)
    }

    // MARK: Integers

    @Test func integers() throws {
        let cases: [(JSONValue, String)] = [
            (0, "0"), (1, "1"), (-1, "-1"), (42, "42"), (-1_000_000, "-1000000"),
            (.number(-0.0), "0"), (.number(1.0), "1"), (.number(100.0), "100"),
            (.number(1e20), "100000000000000000000"), (.number(1e21), "1e+21"),
            (.number(1.234_567_890_123_456_8e20), "123456789012345680000"),
            (.number(9_007_199_254_740_992), "9007199254740992"),
        ]
        for (value, expected) in cases {
            #expect(try Self.canonical(value) == expected)
        }
    }

    @Test func integersWithoutExactDoubleAreRefused() throws {
        #expect(
            JSONValue(exactly: 9_007_199_254_740_992 as Int64) == .number(9_007_199_254_740_992))
        #expect(JSONValue(exactly: 9_007_199_254_740_993 as Int64) == nil)
        #expect(JSONValue(exactly: Int64.max) == nil)
        #expect(JSONValue(exactly: -7 as Int) == .number(-7))
        let error = #expect(throws: AviaryError.self) {
            try CanonicalJSON.encode([Int64.max])
        }
        #expect(error?.code == .internal)
    }

    @Test func smallAndFractionalNumbers() throws {
        let cases: [(Double, String)] = [
            (0.1, "0.1"), (-0.5, "-0.5"), (1e-6, "0.000001"), (1e-7, "1e-7"),
            (1.5e-7, "1.5e-7"), (123.456, "123.456"), (0.000_001_25, "0.00000125"),
        ]
        for (number, expected) in cases {
            #expect(try CanonicalJSON.formatNumber(number) == expected)
        }
    }

    // MARK: Strings and Unicode

    @Test func controlCharactersAreEscaped() throws {
        let short: [UInt32: String] = [
            0x08: "\\b", 0x09: "\\t", 0x0A: "\\n", 0x0C: "\\f", 0x0D: "\\r",
        ]
        let hex = Array("0123456789abcdef")
        for value in UInt32(0)..<0x20 {
            let expected = short[value] ?? "\\u00\(hex[Int(value >> 4)])\(hex[Int(value & 0xF)])"
            #expect(try Self.canonical(.string(Self.text(value))) == "\"" + expected + "\"")
        }
        #expect(try Self.canonical(.string("\"\\")) == #""\"\\""#)
    }

    @Test func otherCharactersAreWrittenAsUTF8() throws {
        let value = Self.text(0x2F, 0x7F, 0xE9, 0x2028, 0x2029, 0xFEFF, 0x1F600)
        let data = try CanonicalJSON.encode(.string(value))
        #expect(data == Data([0x22] + Array(value.utf8) + [0x22]))
        #expect(
            Array(data) == [
                0x22, 0x2F, 0x7F, 0xC3, 0xA9, 0xE2, 0x80, 0xA8, 0xE2, 0x80, 0xA9, 0xEF, 0xBB, 0xBF,
                0xF0, 0x9F, 0x98, 0x80, 0x22,
            ]
        )
    }

    @Test func unicodeIsNotNormalised() throws {
        let composed = Self.text(0xE9)
        let decomposed = Self.text(0x65, 0x301)
        #expect(
            try CanonicalJSON.encode(.string(composed)) != CanonicalJSON.encode(.string(decomposed))
        )
        #expect(
            Array(try CanonicalJSON.encode(.string(decomposed))) == [0x22, 0x65, 0xCC, 0x81, 0x22])
    }

    // MARK: Structure

    @Test func nestedValuesHaveNoWhitespaceAndSortedKeys() throws {
        let value: JSONValue = [
            "z": [1, [2, ["b": true, "a": nil]], "x"],
            "a": ["c": ["e": [], "d": [:]], "b": 0.5],
            "m": "",
        ]
        #expect(
            try Self.canonical(value)
                == #"{"a":{"b":0.5,"c":{"d":{},"e":[]}},"m":"","z":[1,[2,{"a":null,"b":true}],"x"]}"#
        )
    }

    @Test func emptyContainersAndScalarsAtTheTop() throws {
        #expect(try Self.canonical([:]) == "{}")
        #expect(try Self.canonical([]) == "[]")
        #expect(try Self.canonical(nil) == "null")
        #expect(try Self.canonical(false) == "false")
        #expect(try Self.canonical("a") == "\"a\"")
    }

    // MARK: Determinism and hashing

    @Test func sameValueGivesSameBytesAndHash() throws {
        var first: [String: JSONValue] = [:]
        for index in 0..<200 {
            first["key\(index)"] = .number(Double(index) / 7)
        }
        var second: [String: JSONValue] = [:]
        for index in (0..<200).reversed() {
            second["key\(index)"] = .number(Double(index) / 7)
        }
        let a = try CanonicalJSON.encode(.object(first))
        let b = try CanonicalJSON.encode(.object(second))
        #expect(a == b)
        #expect(try CanonicalJSON.hash(.object(first)) == CanonicalJSON.hash(.object(second)))
        #expect(try CanonicalJSON.hash(.object(first)) == ContentHash.sha256Hex(a))
    }

    @Test func differentValuesGiveDifferentHashes() throws {
        #expect(try CanonicalJSON.hash(["a": 1]) != CanonicalJSON.hash(["a": 2]))
        #expect(try CanonicalJSON.hash(["a": 1]) != CanonicalJSON.hash(["a": "1"]))
    }

    @Test func knownHashes() throws {
        #expect(
            ContentHash.sha256Hex("")
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        #expect(
            ContentHash.sha256Hex("abc")
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        // Computed with `shasum -a 256` over the canonical text.
        let value: JSONValue = ["c": ["d": "e"], "b": [true, nil], "a": 1]
        #expect(try Self.canonical(value) == #"{"a":1,"b":[true,null],"c":{"d":"e"}}"#)
        #expect(
            try CanonicalJSON.hash(value)
                == "c7f5ca67a0fda11469ad7f504d5cbbff48fbb88fa6e8fd2dd34b585933e6f170"
        )
        #expect(ContentHash.isSHA256Hex(try CanonicalJSON.hash(value)))
        #expect(!ContentHash.isSHA256Hex("ABC"))
    }

    // MARK: Encodable values

    private struct Sample: Encodable {
        var zeta: Int
        var alpha: String
        var flag: Bool
        var ratio: Double
        var missing: String?
        var nested: [String: [Int]]
    }

    @Test func encodableValuesAreCanonical() throws {
        let sample = Sample(
            zeta: 7,
            alpha: "x",
            flag: true,
            ratio: 0.25,
            missing: nil,
            nested: ["b": [1, 0], "a": []]
        )
        #expect(
            String(decoding: try CanonicalJSON.encode(sample), as: UTF8.self)
                == #"{"alpha":"x","flag":true,"nested":{"a":[],"b":[1,0]},"ratio":0.25,"zeta":7}"#
        )
    }

    @Test func encodableNumbersMatchTheValuePath() throws {
        let numbers = Self.appendixB.map { Double(bitPattern: $0.0) }
        let expected = "[" + Self.appendixB.map(\.1).joined(separator: ",") + "]"
        #expect(String(decoding: try CanonicalJSON.encode(numbers), as: UTF8.self) == expected)
        #expect(try CanonicalJSON.encode([true, false]) == Data("[true,false]".utf8))
        #expect(try CanonicalJSON.encode([UInt64(1) << 53]) == Data("[9007199254740992]".utf8))
    }
}
