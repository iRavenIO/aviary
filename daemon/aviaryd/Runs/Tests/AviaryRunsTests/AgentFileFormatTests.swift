import Foundation
import Testing

@testable import AviaryRuns

/// The formats of the files Aviary writes for an agent.
@Suite struct AgentFileFormatTests {
    static let entries: AgentFileFormat.Entries = [
        (key: "command", value: .text("a-program")),
        (key: "args", value: .list(["--url", "http://127.0.0.1:1/"])),
    ]
    /// A value that would leave its quotes when it is written as it is.
    static let hostile = "x\"]}\n[other]\\\u{01}\u{7F}/é"

    static func text(_ bytes: [UInt8]?) -> String? {
        bytes.map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func aServerInJSONAndInTOML() {
        #expect(
            Self.text(AgentFileFormat.json(at: ["servers", "one"], Self.entries))
                == #"{"servers":{"one":{"command":"a-program","args":["--url","http://127.0.0.1:1/"]}}}"#
                + "\n")
        #expect(
            Self.text(AgentFileFormat.toml(at: ["servers", "one"], Self.entries))
                == "[servers.one]\ncommand = \"a-program\"\nargs = [\"--url\", \"http://127.0.0.1:1/\"]\n"
        )
    }

    /// Security: a name or a value never ends its string, so it cannot add a key or a table.
    @Test func aHostileTextStaysOneValue() throws {
        let entries: AgentFileFormat.Entries = [
            (key: Self.hostile, value: .text(Self.hostile)),
            (key: "list", value: .list([Self.hostile, ""])),
        ]
        let file = AgentFileFormat.json(at: [Self.hostile], entries)
        let read = try JSONSerialization.jsonObject(with: Data(file)) as? [String: [String: Any]]
        #expect(read?.count == 1)
        #expect(read?[Self.hostile]?[Self.hostile] as? String == Self.hostile)
        #expect(read?[Self.hostile]?["list"] as? [String] == [Self.hostile, ""])

        let quoted = #""x\"]}\n[other]\\\u0001\u007F/é""#
        #expect(
            Self.text(AgentFileFormat.toml(at: ["servers", Self.hostile], entries))
                == "[servers.\(quoted)]\n\(quoted) = \(quoted)\nlist = [\(quoted), \"\"]\n")
    }

    @Test func aKeyOfTOMLIsQuotedWhenItMustBe() {
        for (key, written) in [("a-b_C1", "a-b_C1"), ("a.b", "\"a.b\""), ("", "\"\"")] {
            #expect(Self.text(AgentFileFormat.toml(at: [key], [])) == "[\(written)]\n")
        }
    }

    @Test func sortedJSONIsTheSameForTheSameObject() {
        let object: [String: Any] = ["b": ["/x": true], "a": [1, 2]]
        #expect(
            Self.text(AgentFileFormat.sortedJSON(object)) == #"{"a":[1,2],"b":{"/x":true}}"# + "\n")
        #expect(AgentFileFormat.sortedJSON(["a": Date()]) == nil)
    }

    @Test func aBlockHasItsMarks() {
        #expect(
            Self.text(AgentFileFormat.markdownBlock("tool", ["one", "two"]))
                == "<!-- tool -->\none\ntwo\n<!-- /tool -->\n")
        #expect(AgentFileFormat.markdownBlock("tool", ["a <!-- /tool --> b"]) == nil)
        #expect(AgentFileFormat.markdownBlock("tool", ["<!-- tool -->"]) == nil)
        #expect(AgentFileFormat.markdownBlock("tool", ["<!-- /other -->"]) != nil)
    }
}
