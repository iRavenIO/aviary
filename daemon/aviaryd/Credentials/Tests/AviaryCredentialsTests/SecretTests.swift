import AviaryKit
import Foundation
import Testing

@testable import AviaryCredentials

/// The marker every leak test looks for.
let secretMarker = "MARKER-sk-test-7f3a9c1e5b"

/// Every textual form a value can take in a log line or an error report.
func renderings(of value: Any) -> [String] {
    var dumped = ""
    dump(value, to: &dumped)
    return [
        "\(value)", String(describing: value), String(reflecting: value), dumped,
        Mirror(reflecting: value).children.map { "\($0.label ?? ""): \($0.value)" }.joined(),
    ]
}

func expectNoMarker(in value: Any, sourceLocation: SourceLocation = #_sourceLocation) {
    for text in renderings(of: value) {
        #expect(!text.contains(secretMarker), sourceLocation: sourceLocation)
    }
}

@Suite struct SecretTests {
    private struct Holder {
        let name = "slot"
        let secret: Secret
    }

    @Test func noTextualFormShowsTheValue() throws {
        let secret = try Secret(text: secretMarker)
        #expect(secret.description == Secret.redacted)
        #expect(secret.debugDescription == Secret.redacted)
        #expect(Mirror(reflecting: secret).children.isEmpty)
        expectNoMarker(in: secret)
        expectNoMarker(in: Holder(secret: secret))
        expectNoMarker(in: [secret])
        expectNoMarker(in: Optional(secret) as Any)
    }

    @Test func isNotCodableEquatableOrHashable() throws {
        let secret: Any = try Secret(text: secretMarker)
        #expect(!(secret is any Encodable))
        #expect(!(secret is any Decodable))
        #expect(!(secret is any Equatable))
        #expect(!(secret is any Hashable))
        #expect(!(secret is any LosslessStringConvertible))
    }

    @Test func comparesByValue() throws {
        let one = try Secret(text: secretMarker)
        #expect(one.constantTimeEquals(try Secret(text: secretMarker)))
        #expect(!one.constantTimeEquals(try Secret(text: secretMarker + "x")))
        #expect(!one.constantTimeEquals(try Secret(text: String(secretMarker.dropLast()))))
        #expect(!one.constantTimeEquals(try Secret(text: "x" + secretMarker.dropFirst())))
        #expect(one.count == secretMarker.utf8.count)
        #expect(one.withBytes { Array($0) } == Array(secretMarker.utf8))
    }

    static let badValues: [String] = [
        "", secretMarker + "\r\nX-Evil: 1", secretMarker + "\n", secretMarker + "\0",
        secretMarker + "\u{7F}", secretMarker + "é", "\t" + secretMarker,
        secretMarker + "\u{A0}", "\u{FEFF}" + secretMarker, secretMarker + "\u{2028}",
        secretMarker + String(repeating: "a", count: Secret.maximumBytes),
    ]

    @Test(arguments: badValues)
    func refusesBadValuesWithoutEchoingThem(text: String) {
        do {
            _ = try Secret(text: text)
            Issue.record("accepted a bad secret")
        } catch {
            expectNoMarker(in: error)
            #expect((error as? AviaryError)?.code == .invalidState)
        }
    }

    @Test func acceptsTheLongestValue() throws {
        let secret = try Secret(bytes: [UInt8](repeating: 0x61, count: Secret.maximumBytes))
        #expect(secret.count == Secret.maximumBytes)
    }
}
