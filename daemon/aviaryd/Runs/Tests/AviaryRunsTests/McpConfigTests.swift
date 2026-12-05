import AviaryKit
import Foundation
import Testing

@testable import AviaryRuns

/// Amendment C46: the bounded reader of the project's `.mcp.json`. The file is not trusted;
/// most tests here are security negative tests. Every test works in its own temporary folder.
@Suite struct McpConfigTests {
    /// A temporary project folder, removed by `remove()`.
    struct Folder {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aviary-mcp-\(UUID().uuidString)", isDirectory: true)
        init() throws {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        var path: String { url.path }
        var file: URL { url.appendingPathComponent(".mcp.json") }
        func write(_ text: String) throws { try write(Array(text.utf8)) }
        func write(_ bytes: [UInt8]) throws { try Data(bytes).write(to: file) }
        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    static let empty = Array(#"{"mcpServers":{}}"#.utf8) + [0x0A]

    private func render(_ allow: [String], _ text: String) throws -> McpConfig.Rendered {
        let folder = try Folder()
        defer { folder.remove() }
        try folder.write(text)
        return try McpConfig.render(allow: allow, projectRoot: folder.path)
    }

    private func text(_ rendered: McpConfig.Rendered) -> String {
        String(decoding: rendered.data, as: UTF8.self)
    }

    // MARK: What is kept

    @Test func keepsTheListedServersByteForByteWithSortedKeys() throws {
        let b = #"{ "command" : "npx",  "args":["-y","x"], "n": 1.0e2, "env": {"K": "é"} }"#
        let a = #"{"type":"http","url":"https://example.test/mcp"}"#
        let source = """
            {"other": 1, "mcpServers": {"b": \(b), "unlisted": {"marker": "LEAK-1"}, "a": \(a)}}
            """
        let rendered = try render(["b", "a", "zz", "a"], source)
        #expect(text(rendered) == #"{"mcpServers":{"a":"# + a + #","b":"# + b + "}}\n")
        #expect(rendered.kept == ["a", "b"])
        #expect(!text(rendered).contains("LEAK-1"))
        #expect(rendered.notes.count == 1)
        #expect(rendered.notes.first?.contains("left out: zz.") == true)
        // The result is one JSON object a standard parser reads.
        let object = try JSONSerialization.jsonObject(with: Data(rendered.data)) as? [String: Any]
        #expect((object?["mcpServers"] as? [String: Any])?.keys.sorted() == ["a", "b"])
    }

    @Test func anEmptyListGivesNoServerAndReadsNothing() throws {
        let folder = try Folder()
        defer { folder.remove() }
        // A file that would refuse the start if it were read.
        try folder.write([UInt8](repeating: 0x20, count: McpConfig.maxProjectFileBytes + 1))
        let rendered = try McpConfig.render(allow: [], projectRoot: folder.path)
        #expect(rendered.data == Self.empty && rendered.kept.isEmpty && rendered.notes.isEmpty)
    }

    @Test func noFileGivesANoteAndNoServer() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let rendered = try McpConfig.render(allow: ["github"], projectRoot: folder.path)
        #expect(rendered.data == Self.empty)
        #expect(
            rendered.notes == [
                "The project has no .mcp.json, so these MCP servers on run.agent.mcp.allow are "
                    + "left out: github."
            ])
        let gone = try McpConfig.render(allow: ["github"], projectRoot: folder.path + "/nope")
        #expect(gone.data == Self.empty && gone.notes.count == 1)
    }

    @Test func aListedServerThatIsNotAnObjectIsLeftOut() throws {
        let rendered = try render(["a", "b"], #"{"mcpServers":{"a":"x","b":{}}}"#)
        #expect(text(rendered) == "{\"mcpServers\":{\"b\":{}}}\n")
        #expect(rendered.notes.count == 1 && rendered.notes[0].contains("not objects"))
    }

    // MARK: Security negative tests: the file

    /// A link is never followed, even to a valid file inside the project.
    @Test func aLinkIsNotFollowed() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let target = folder.url.appendingPathComponent("real.json")
        try Data(#"{"mcpServers":{"a":{"marker":"LEAK-2"}}}"#.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: folder.file, withDestinationURL: target)
        let rendered = try McpConfig.render(allow: ["a"], projectRoot: folder.path)
        #expect(rendered.data == Self.empty)
        #expect(rendered.notes.count == 1 && rendered.notes[0].contains("is a link"))
        // A link to a file outside the project, and a dangling link.
        try FileManager.default.removeItem(at: folder.file)
        try FileManager.default.createSymbolicLink(
            atPath: folder.file.path, withDestinationPath: "/etc/hosts")
        #expect(try McpConfig.render(allow: ["a"], projectRoot: folder.path).data == Self.empty)
        try FileManager.default.removeItem(at: folder.file)
        try FileManager.default.createSymbolicLink(
            atPath: folder.file.path, withDestinationPath: folder.path + "/none")
        let dangling = try McpConfig.render(allow: ["a"], projectRoot: folder.path)
        #expect(dangling.data == Self.empty && dangling.notes[0].contains("is a link"))
    }

    /// A folder or a named pipe in its place is not read; the pipe does not block.
    @Test func somethingThatIsNotAPlainFileIsNotRead() throws {
        let folder = try Folder()
        defer { folder.remove() }
        try FileManager.default.createDirectory(at: folder.file, withIntermediateDirectories: false)
        let dir = try McpConfig.render(allow: ["a"], projectRoot: folder.path)
        #expect(dir.data == Self.empty && dir.notes[0].contains("not a plain file"))
        try FileManager.default.removeItem(at: folder.file)
        #expect(mkfifo(folder.file.path, 0o600) == 0)
        let fifo = try McpConfig.render(allow: ["a"], projectRoot: folder.path)
        #expect(fifo.data == Self.empty && fifo.notes[0].contains("not a plain file"))
    }

    /// A file larger than the bound refuses the start; one at the bound is read.
    @Test func aFileLargerThanTheBoundIsRefused() throws {
        let body = #"{"mcpServers":{"a":{}}}"#
        let atBound =
            body + String(repeating: " ", count: McpConfig.maxProjectFileBytes - body.utf8.count)
        let rendered = try render(["a"], atBound)
        #expect(text(rendered) == "{\"mcpServers\":{\"a\":{}}}\n")
        #expect(throws: AviaryError.self) { _ = try render(["a"], atBound + " ") }
        do {
            _ = try render(["a"], atBound + " ")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
            #expect(error.message.contains(".mcp.json is larger than 262144 bytes"))
        }
    }

    /// A kept server too large for the guest's home file limit refuses the start; the same
    /// server not on the list is fine.
    @Test func aResultLargerThanTheGuestLimitIsRefused() throws {
        let big = String(repeating: "x", count: McpConfig.maxRenderedBytes)
        let source = #"{"mcpServers":{"big":{"v":""# + big + #""},"small":{}}}"#
        do {
            _ = try render(["big", "small"], source)
            Issue.record("a result over the limit was accepted")
        } catch let error as AviaryError {
            #expect(error.code == .invalidState)
            #expect(error.message.contains("more than the \(McpConfig.maxRenderedBytes)"))
            #expect(!error.message.contains("xxxx"))
        }
        #expect(try render(["small"], source).kept == ["small"])
        #expect(McpConfig.maxRenderedBytes < GuestLimits.homeFilesBytes)
    }

    @Test func deepNestingIsRefusedWithoutACrash() throws {
        func nested(_ depth: Int) -> String {
            // The top object and `mcpServers` are two levels; the server's object a third.
            #"{"mcpServers":{"a":{"v":"# + String(repeating: "[", count: depth)
                + String(repeating: "]", count: depth) + "}}}"
        }
        let inside = McpConfig.maxDepth - 3
        #expect(try render(["a"], nested(inside)).kept == ["a"])
        #expect(try render(["a"], nested(inside + 1)).kept.isEmpty)
        // Huge depth within the size bound, arrays and objects.
        let deepArrays = try render(["a"], nested(120_000))
        #expect(deepArrays.data == Self.empty && deepArrays.notes[0].contains("is not valid"))
        let opening = String(repeating: #"{"k":"#, count: 40_000)
        let deepObjects =
            #"{"mcpServers":{"a":"# + opening
            + "1" + String(repeating: "}", count: 40_000) + "}}"
        #expect(try render(["a"], deepObjects).data == Self.empty)
    }

    @Test func duplicateKeysMakeTheFileNotValid() throws {
        let cases = [
            #"{"mcpServers":{"a":{}},"mcpServers":{"a":{"marker":"LEAK-3"}}}"#,
            #"{"mcpServers":{"a":{},"a":{"marker":"LEAK-3"}}}"#,
            #"{"mcpServers":{"a":{}, "a":{"marker":"LEAK-3"}}}"#,
            #"{"mcpServers":{"a":{"x":1,"x":2}}}"#,
            #"{"mcpServers":{"a":{"x":[{"y":1,"y":1}]}}}"#,
        ]
        for source in cases {
            let rendered = try render(["a"], source)
            #expect(rendered.data == Self.empty, "\(source)")
            #expect(rendered.notes.first?.contains("is not valid") == true)
        }
        // Keys that differ by scalar but are equal to Swift (canonical equivalence) are not
        // duplicates in JSON; neither may stand for a listed ASCII name.
        let kelvin = try render(["Key"], #"{"mcpServers":{"Key":{"marker":"LEAK-4"}}}"#)
        #expect(kelvin.data == Self.empty && kelvin.notes[0].contains("does not define"))
        let both = try render(
            ["Key"], #"{"mcpServers":{"Key":{"n":1},"Key":{"marker":"LEAK-4"}}}"#)
        #expect(text(both) == "{\"mcpServers\":{\"Key\":{\"n\":1}}}\n")
    }

    @Test func aTopLevelThatIsNotTheRightShapeIsNotValid() throws {
        let cases: [[UInt8]] = [
            [], Array("[]".utf8), Array("\"x\"".utf8), Array("1".utf8), Array("null".utf8),
            Array(#"{"mcpServers":[]}"#.utf8), Array(#"{"mcpServers":null}"#.utf8),
            Array(#"{"servers":{"a":{}}}"#.utf8), Array(#"{"mcpServers":{"a":{}}} x"#.utf8),
            Array(#"{"mcpServers":{"a":{}}}{}"#.utf8),
            [0xEF, 0xBB, 0xBF] + Array(#"{"mcpServers":{"a":{}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{"v":"#.utf8) + [0x22, 0xFF, 0x22] + Array("}}}".utf8),
            Array(#"{"mcpServers":{"a":{"v":"\ud800"}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{"v":"\udc00\ud800"}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{"v":"#.utf8) + [0x22, 0x0A, 0x22] + Array("}}}".utf8),
            Array(#"{"mcpServers":{"a":{"v":"\x"}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{"v":1,}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{'v':1}}}"#.utf8),
            Array("{\"mcpServers\":{\"a\":{}}} // c".utf8),
            Array(#"{"mcpServers":{"a":{"v":NaN}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{"v":01}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{"v":1.}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{"v":-}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{"v":tru}}}"#.utf8),
            Array(#"{"mcpServers":{"a":{"v":"open}}}"#.utf8),
            [0x7B, 0x00, 0x7D],
        ]
        for bytes in cases {
            let folder = try Folder()
            defer { folder.remove() }
            try folder.write(bytes)
            let rendered = try McpConfig.render(allow: ["a"], projectRoot: folder.path)
            #expect(rendered.data == Self.empty, "\(bytes.prefix(40))")
            #expect(rendered.notes.count == 1)
            #expect(rendered.notes.first?.contains("is not valid") == true, "\(bytes.prefix(40))")
        }
    }

    @Test func validJSONFormsAreAccepted() throws {
        let server = #"{"a":[1,-0,0.5,-1.25e+10,2E-3,true,false,null,"\"\\\/\b\f\n\r\té😀"],"b":{}}"#
        let rendered = try render(["s"], " \r\n\t{\"mcpServers\" : {\"s\" : \(server)} } \n")
        #expect(text(rendered) == "{\"mcpServers\":{\"s\":\(server)}}\n")
    }

    // MARK: Security negative tests: names

    /// A name in the file with a path, a control character or any byte outside the name rule
    /// is never copied, even when the same text is on the list (which the config refuses).
    @Test func aBadNameIsNeverCopied() throws {
        let source = #"""
            {"mcpServers":{"../x":{"m":"LEAK-5"},"a/b":{"m":"LEAK-5"},"a\u0000b":{"m":"LEAK-5"},
            "a\nb":{"m":"LEAK-5"},"gh\u0007":{"m":"LEAK-5"},"":{"m":"LEAK-5"},
            "a b":{"m":"LEAK-5"},"\"q":{"m":"LEAK-5"},"ok":{}}}
            """#
        let names = ["../x", "a/b", "a\u{0}b", "a\nb", "gh\u{7}", "", "a b", "\"q"]
        let rendered = try render(names + ["ok"], source)
        #expect(text(rendered) == "{\"mcpServers\":{\"ok\":{}}}\n")
        #expect(!text(rendered).contains("LEAK-5"))
        for note in rendered.notes {
            for name in names where !name.isEmpty { #expect(!note.contains(name)) }
        }
        // Names not on the list are never copied either.
        let unlisted = try render(["ok"], source)
        #expect(text(unlisted) == "{\"mcpServers\":{\"ok\":{}}}\n")
        // A name over 64 bytes is not on any list.
        let long = String(repeating: "a", count: 65)
        let over = try render([long], #"{"mcpServers":{""# + long + #"":{"m":"LEAK-5"}}}"#)
        #expect(over.data == Self.empty && over.notes.isEmpty)
    }
}
